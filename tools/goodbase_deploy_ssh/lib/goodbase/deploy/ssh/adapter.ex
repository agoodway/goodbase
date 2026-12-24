defmodule GoodBase.Deploy.SSH.Adapter do
  @moduledoc "Two-slot Docker deployment through a pinned OpenSSH connection."
  @behaviour GoodBase.Deploy.Adapter
  alias GoodBase.Deploy.{Command, Config}
  alias GoodBase.Deploy.SSH.Command, as: SSH

  @impl true
  def migration_mode, do: :explicit

  @impl true
  def prepare(t) do
    with :ok <- SSH.validate(t),
         {:ok, artifact} <- artifact(t),
         {:ok, plan} <- SSH.remote(t, :prepare, Map.merge(artifact, t.intent)) do
      pinned =
        Map.merge(artifact, %{
          plugin_fingerprint: plan["plugin_fingerprint"],
          migration_plan_digest: plan["migration_plan_digest"]
        })

      cond do
        !Config.artifact?(pinned) or plan["build_id"] != artifact.build_id ->
          {:error, :failed}

        t.prior == nil ->
          {:ok, pinned}

        pinned == t.prior and plan["compatible"] == true ->
          {:ok, Map.put(pinned, :compatible, true)}

        true ->
          {:error, :incompatible}
      end
    end
  end

  defp artifact(%{prior: nil} = t),
    do: SSH.build(t, Base.encode16(:crypto.strong_rand_bytes(24), case: :lower))

  defp artifact(%{prior: prior}), do: {:ok, prior}

  @impl true
  def preflight(t, r), do: perform(t, r, :preflight)

  @impl true
  def run(t, r, :postdeploy) do
    case SSH.remote(t, :postdeploy, r) do
      {:ok, %{"code" => code, "stdout" => out}} -> Command.result(r, code, out)
      {:ok, _} -> {:error, :unknown}
      error -> error
    end
  end

  def run(t, r, :migrate), do: perform(t, r, :migrate)

  # Read-only. A host controller without this phase answers unsupported.
  @impl true
  def setup_check(t, r) do
    case SSH.remote(t, :setup_check, r) do
      {:ok, %{"code" => code, "stdout" => out}} when is_integer(code) and is_binary(out) ->
        {:ok, code, out}

      {:ok, _} ->
        {:error, :unknown}

      error ->
        error
    end
  end

  @impl true
  def rollout(t, r), do: perform(t, r, :rollout)
  @impl true
  def await_ready(t, r), do: perform(t, r, :await_ready)

  defp perform(t, r, phase) do
    case SSH.remote(t, phase, r) do
      {:ok, true} -> :ok
      {:ok, _} -> {:error, :unknown}
      error -> error
    end
  end

  @impl true
  def status(%{release: r} = t) do
    case SSH.remote(t, :status, r) do
      {:ok, %{"migrate_started" => false, "ready" => false}} ->
        {:ok,
         %{
           release: r,
           machines: [],
           migrate: :not_started,
           rollout: :unknown,
           postdeploy: :unknown
         }}

      {:ok, %{"status" => status, "ready" => ready} = host} when is_boolean(ready) ->
        if verified_status?(status, r) do
          machines =
            for group <- [:web, :worker], ready do
              %{
                group: group,
                state: :running,
                digest: r.digest,
                revision: r.revision,
                checks: :passed
              }
            end

          {:ok,
           %{
             release: r,
             machines: machines,
             migrate: migrate_receipt(status["migrate"]),
             rollout:
               if((ready or host["switched"] == true) and status["migrate"] == "ok",
                 do: :ok,
                 else: :unknown
               ),
             postdeploy: post_receipt(status)
           }}
        else
          {:error, :unknown}
        end

      {:error, _} = error ->
        error

      _ ->
        {:error, :unknown}
    end
  end

  defp verified_status?(status, r) when is_map(status) do
    required = Config.identity() ++ [:build_id, :migration_plan_digest]

    Enum.all?(required, fn key -> status[to_string(key)] === r[key] end) and
      Map.get(status, "image", r.image) == r.image and
      Map.get(status, "revision", r.revision) == r.revision and
      (status["postdeploy"] != "ok" or status["migrate"] == "ok")
  end

  defp verified_status?(_, _), do: false

  defp migrate_receipt("ok"), do: :ok
  defp migrate_receipt("pending"), do: :not_started
  defp migrate_receipt(_), do: :unknown

  defp post_receipt(%{
         "postdeploy" => "pending",
         "postdeploy_started" => false,
         "migrate" => "ok"
       }),
       do: :not_started

  defp post_receipt(%{
         "postdeploy" => "pending",
         "postdeploy_started" => true,
         "migrate" => "ok"
       }),
       do: :pending

  defp post_receipt(status), do: receipt(status["postdeploy"])

  defp receipt("ok"), do: :ok
  defp receipt(_), do: :unknown
end
