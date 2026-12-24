defmodule GoodBase.Deploy.Fly.CLI do
  @moduledoc "Bounded provider commands. Never return provider diagnostics to the coordinator."
  alias GoodBase.Deploy.{Command, Config}

  @accept Enum.join(
            ~w(application/vnd.oci.image.manifest.v1+json application/vnd.docker.distribution.manifest.v2+json application/vnd.oci.image.index.v1+json application/vnd.docker.distribution.manifest.list.v2+json),
            ", "
          )

  defp exec(t, p, args, ms) do
    executor = Map.get(t, :exec, &Command.exec/3)

    case executor.(p, args, ms) do
      {:ok, 0, output} when is_binary(output) -> {:ok, output}
      _ -> {:error, :unknown}
    end
  end

  defp config(t), do: Path.join(Path.expand(t.dir), Map.get(t, :fly_config, "fly.toml"))

  def validate(t) do
    with {:ok, out} <- exec(t, "fly", ["config", "show", "--local", "--config", config(t)], 15000),
         {:ok, %{"app" => app, "deploy" => %{"release_command" => "/app/bin/migrate"}}}
         when app == t.app <- JSON.decode(out) do
      :ok
    else
      _ -> {:error, :failed}
    end
  end

  def publish(t, id) do
    tag = "gb-" <> id

    with :ok <-
           deploy(t, [
             "--build-only",
             "--remote-only",
             "--push",
             "--image-label",
             tag,
             "--build-arg",
             "GOODBASE_BUILD_ID=" <> id
           ]) do
      manifest(t, tag)
    end
  end

  def env(r) do
    Map.merge(Command.env(r), %{
      "GOODBASE_DEPLOY_REVISION" => r.revision,
      "GOODBASE_DEPLOY_BUILD_ID" => r.build_id,
      "GOODBASE_DEPLOY_MIGRATION_PLAN_DIGEST" => r.migration_plan_digest
    })
  end

  def rollout(t, r) do
    vars =
      Enum.flat_map(Map.merge(env(r), GoodBase.Deploy.Evidence.env(t, r)), fn {k, v} ->
        ["--env", k <> "=" <> v]
      end)

    before = latest(t)

    case deploy(t, ["--image", r.image | vars]) do
      :ok -> :ok
      _ -> failed_release(t, r, before)
    end
  end

  defp latest(t) do
    with {:ok, out} <- exec(t, "fly", ["releases", "--app", t.app, "--image", "--json"], 30_000),
         {:ok, rows} <- JSON.decode(out) do
      case rows do
        [] -> 0
        [%{"Version" => n} = row | _] when is_integer(n) and n > 0 -> {n, row}
        _ -> :unknown
      end
    else
      _ -> :unknown
    end
  end

  defp failed_release(t, r, {n, _}), do: failed_release(t, r, n)

  defp failed_release(t, r, n) when is_integer(n) do
    with {v, %{"Status" => "failed", "ImageRef" => image}} when v == n + 1 and image == r.image <-
           latest(t),
         {:ok, machines} <- list(t),
         true <- Enum.all?(machines, &untouched?(&1, r)) do
      {:error, :failed}
    else
      _ -> {:error, :unknown}
    end
  end

  defp failed_release(_, _, _), do: {:error, :unknown}

  defp untouched?(
         %{"config" => %{"image" => image, "env" => env}, "image_ref" => %{"digest" => digest}},
         r
       )
       when is_binary(image) and is_binary(digest) and is_map(env) do
    image != r.image and digest != r.digest and
      env["GOODBASE_DEPLOY_DEPLOYMENT_ID"] != r.deployment_id
  end

  defp untouched?(_, _), do: false

  defp deploy(t, args) do
    argv = ["deploy", Path.expand(t.dir), "--config", config(t), "--app", t.app, "--yes" | args]
    with {:ok, _} <- exec(t, "fly", argv, 1_800_000), do: :ok
  end

  def available(t, r) do
    with {:ok, digest} when digest == r.digest <- manifest(t, r.digest) do
      :ok
    else
      {:error, :missing_image} = error -> error
      _ -> {:error, :unknown}
    end
  end

  defp manifest(t, ref) do
    args = [
      "-q",
      "--silent",
      "--max-time",
      "25",
      "--variable",
      "%FLY_API_TOKEN",
      "--expand-user",
      "x:{{FLY_API_TOKEN}}",
      "--header",
      "Accept: " <> @accept,
      "--write-out",
      "\n%{http_code}\n%header{docker-content-digest}",
      "https://registry.fly.io/v2/#{t.app}/manifests/#{ref}"
    ]

    with {:ok, raw} <- exec(t, "curl", args, 30000) do
      case Enum.reverse(:binary.split(raw, "\n", [:global])) do
        [_, "404" | _] ->
          {:error, :missing_image}

        ["sha256:" <> hash = digest, "200" | lines] ->
          body = lines |> Enum.reverse() |> Enum.join("\n")
          actual = Base.encode16(:crypto.hash(:sha256, body), case: :lower)
          if Config.hash?(hash) and actual == hash, do: {:ok, digest}, else: {:error, :unknown}

        _ ->
          {:error, :unknown}
      end
    end
  end

  def budget(t, image) do
    with {:ok, out} <- exec(t, "fly", ["config", "show", "--local", "--config", config(t)], 15000),
         {:ok, %{"app" => app, "kill_timeout" => timeout} = conf} when app == t.app <-
           JSON.decode(out),
         {:ok, seconds} when seconds in 1..300 <- kill_timeout_seconds(timeout),
         env = Map.get(conf, "env", %{}),
         flags =
           for(
             key <- ~w(GOODBASE_PROVIDER_DEADLINE_MS GOODBASE_HOST_SHUTDOWN_MS),
             value = env[key],
             do: ["--env", key <> "=" <> value]
           ),
         args =
           [
             "run",
             "--rm",
             "--network=none",
             "--entrypoint",
             "/app/bin/data-migrations",
             "--env",
             "GOODBASE_PROVIDER_CEILING_MS=#{seconds * 1000}"
           ] ++ List.flatten(flags) ++ [image, "budget"],
         {:ok, output} <- exec(t, "docker", args, 120_000),
         {:ok, %{"shutdown_ms" => ms}} when is_integer(ms) and ms >= 0 and ms <= seconds * 1000 <-
           last_json(output) do
      {:ok, seconds * 1000}
    else
      _ -> {:error, :incompatible}
    end
  end

  @doc """
  Reads `kill_timeout` from `fly config show`: integer seconds, or the Go
  duration flyctl renders, such as `"5m0s"`. Fractional or unknown units fail.
  """
  def kill_timeout_seconds(seconds) when is_integer(seconds), do: {:ok, seconds}

  def kill_timeout_seconds(duration) when is_binary(duration) do
    case Regex.run(~r/\A(?:(\d+)h)?(?:(\d+)m)?(?:(\d+)s)?\z/, duration) do
      [match | parts] when match != "" ->
        [h, m, s] = Enum.map(parts ++ List.duplicate("", 3 - length(parts)), &to_int/1)
        {:ok, h * 3600 + m * 60 + s}

      _ ->
        :error
    end
  end

  def kill_timeout_seconds(_), do: :error

  defp to_int(""), do: 0
  defp to_int(digits), do: String.to_integer(digits)

  def plan(t, image) do
    args = [
      "run",
      "--rm",
      "--pull=always",
      "--network=none",
      "--entrypoint",
      "/app/bin/data-migrations",
      image,
      "plan"
    ]

    with {:ok, out} <- exec(t, "docker", args, 600_000), do: last_json(out)
  end

  def last_json(out) do
    case out |> String.trim_trailing() |> String.split("\n") |> List.last() |> JSON.decode() do
      {:ok, map} when is_map(map) -> {:ok, map}
      _ -> {:error, :unknown}
    end
  end

  def list(t) do
    with {:ok, out} <- exec(t, "fly", ["machine", "list", "--app", t.app, "--json"], 30000),
         {:ok, list} when is_list(list) <- JSON.decode(out) do
      {:ok, list}
    else
      _ -> {:error, :unknown}
    end
  end

  def remote(t, id, args) do
    timeout_s = Map.get(t, :exec_timeout_seconds, 300)

    if is_integer(timeout_s) and timeout_s in 1..1800 do
      argv = [
        "machine",
        "exec",
        id,
        Enum.join(args, " "),
        "--app",
        t.app,
        "--json",
        "--timeout",
        Integer.to_string(timeout_s)
      ]

      with {:ok, out} <- exec(t, "fly", argv, (timeout_s + 15) * 1000),
           {:ok, %{} = map} <- JSON.decode(out),
           true <- Map.keys(map) -- ["exit_code", "stdout", "stderr"] == [],
           code = Map.get(map, "exit_code", 0),
           stdout = Map.get(map, "stdout", ""),
           stderr = Map.get(map, "stderr", ""),
           true <- is_integer(code) and is_binary(stdout) and is_binary(stderr) do
        {:ok, code, stdout}
      else
        _ -> {:error, :unknown}
      end
    else
      {:error, :failed}
    end
  end
end
