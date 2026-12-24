defmodule GoodBase.Deploy.Fly.Adapter do
  @moduledoc "Fly remote build, provider-managed migration and verified Machine execution."
  @behaviour GoodBase.Deploy.Adapter
  alias GoodBase.Deploy.{Command, Config}
  alias GoodBase.Deploy.Fly.{CLI, Machines}

  @impl true
  def migration_mode, do: :provider

  @impl true
  def prepare(t) do
    with :ok <- target(t),
         :ok <- CLI.validate(t),
         {:ok, artifact} <- image(t, t.prior),
         {:ok, %{"build_id" => id, "plugin_fingerprint" => fp, "migration_plan_digest" => plan}}
         when id == artifact.build_id <- CLI.plan(t, artifact.image) do
      candidate = Map.merge(artifact, %{plugin_fingerprint: fp, migration_plan_digest: plan})

      cond do
        not Config.artifact?(candidate) -> {:error, :failed}
        is_nil(t.prior) -> {:ok, candidate}
        candidate == t.prior -> {:ok, Map.put(candidate, :compatible, true)}
        true -> {:error, :incompatible}
      end
    else
      {:error, _} = err -> err
      _ -> {:error, :incompatible}
    end
  end

  defp image(t, nil) do
    id = Base.encode16(:crypto.strong_rand_bytes(24), case: :lower)

    with {:ok, digest} <- CLI.publish(t, id) do
      {:ok, %{image: pin(t, digest), digest: digest, revision: t.revision, build_id: id}}
    end
  end

  defp image(t, prior) do
    if Config.artifact?(prior) and prior.image == pin(t, prior.digest) and
         t[:compatible_digest] == prior.digest do
      with :ok <- CLI.available(t, prior), do: {:ok, prior}
    else
      {:error, :incompatible}
    end
  end

  defp pin(t, digest), do: "registry.fly.io/#{t.app}@#{digest}"

  @impl true
  def preflight(t, r) do
    with :ok <- check(t, r),
         {:ok, limit} <- CLI.budget(t, r.image),
         {:ok, fleet} <- CLI.list(t),
         true <- Enum.all?(fleet, &fits?(t, &1, limit)) do
      :ok
    else
      {:error, :missing_image} = error -> error
      _ -> {:error, :incompatible}
    end
  end

  # Stopped machines have no live owners. Transitions are not evidence of a drain.
  defp fits?(_t, %{"state" => "stopped", "id" => id}, _limit) when is_binary(id), do: id != ""

  defp fits?(t, %{"state" => "started", "id" => id}, limit) when is_binary(id) do
    with true <- Regex.match?(~r/\A[a-z0-9]+\z/, id),
         {:ok, 0, output} <- CLI.remote(t, id, ["/app/bin/data-migrations", "shutdown"]),
         {:ok, %{"shutdown_ms" => ms}} when is_integer(ms) and ms >= 0 <- CLI.last_json(output) do
      ms <= limit
    else
      _ -> false
    end
  end

  defp fits?(_, _, _), do: false

  @impl true
  def rollout(t, r) do
    with :ok <- check(t, r), :ok <- CLI.validate(t), do: CLI.rollout(t, r)
  end

  @impl true
  def await_ready(t, r) do
    with :ok <- check(t, r), do: Machines.await(t, r)
  end

  @impl true
  def run(t, r, :postdeploy) do
    with :ok <- check(t, r),
         {:ok, id, _} <- Machines.observe(t, r),
         {:ok, code, out} <-
           CLI.remote(t, id, [
             "/app/bin/postdeploy" | Command.args(r) ++ GoodBase.Deploy.Evidence.args(t, r)
           ]) do
      Command.result(r, code, out)
    end
  end

  def run(_, _, :migrate), do: {:error, :failed}

  # Read-only. The runner classifies the exit code and report.
  @impl true
  def setup_check(t, r) do
    t = Map.update(t, :exec_timeout_seconds, 120, &min(&1, 120))

    with :ok <- check(t, r),
         {:ok, id, _} <- Machines.observe(t, r) do
      CLI.remote(t, id, ["/app/bin/setup-check", "--json"])
    end
  end

  @impl true
  def status(%{release: r} = t) do
    with :ok <- check(t, r),
         {:ok, id, machines} <- Machines.observe(t, r),
         {:ok, 0, out} <- CLI.remote(t, id, ["/app/bin/data-migrations", "status"]),
         {:ok, %{"migrate" => "ok", "postdeploy" => post} = report} <- CLI.last_json(out),
         true <-
           Enum.all?(Config.identity() ++ [:build_id, :migration_plan_digest], fn key ->
             report[to_string(key)] === r[key]
           end) do
      {:ok,
       %{
         release: r,
         machines: machines,
         rollout: :ok,
         postdeploy: receipt(post, report["postdeploy_started"])
       }}
    else
      {:error, :missing_image} = error -> error
      _ -> {:error, :unknown}
    end
  end

  defp receipt("ok", _), do: :ok
  defp receipt("pending", false), do: :not_started
  defp receipt("pending", true), do: :pending
  defp receipt(_, _), do: :unknown

  defp target(%{provider: :fly, dir: dir, groups: groups} = t)
       when is_binary(dir) and dir != "" and is_map(groups) do
    if Config.valid?(t) and Regex.match?(~r/\A[a-z0-9][a-z0-9-]*\z/, t.app) and
         Enum.any?(groups, &match?({_, {:web, _}}, &1)) and
         Enum.all?(groups, fn
           {name, {role, [_ | _] = regions}} when role in [:web, :worker] ->
             Config.name?(name) and Enum.all?(regions, &Config.name?/1)

           _ ->
             false
         end), do: :ok, else: {:error, :failed}
  end

  defp target(_), do: {:error, :failed}

  defp check(t, r) do
    with :ok <- target(t),
         true <-
           Config.artifact?(r) and r.image == pin(t, r.digest) and
             r[:environment] == t.environment and
             Config.name?(r[:deployment_id]) and is_integer(r[:generation]) and r.generation > 0 do
      CLI.available(t, r)
    else
      _ -> {:error, :failed}
    end
  end
end
