defmodule GoodBase.Deploy.SSH.Command do
  @moduledoc false
  alias GoodBase.Deploy.{Command, Config}

  def validate(t) do
    if Config.valid?(t) and t.provider == :ssh and
         is_binary(t[:host]) and
         Regex.match?(~r/\A(?:[a-z_][a-z0-9_-]*@)?[a-zA-Z0-9][a-zA-Z0-9.-]*\z/, t.host) and
         is_binary(t[:known_hosts]) and Regex.match?(~r|\A/[a-zA-Z0-9_./-]+\z|, t.known_hosts) and
         File.regular?(t.known_hosts) and
         is_binary(t[:repository]) and
         Regex.match?(
           ~r|\A[a-z0-9][a-z0-9.-]*(?::[0-9]+)?(?:/[a-z0-9][a-z0-9._-]*)+\z|,
           t.repository
         ) and
         Map.get(t, :port, 22) in 1..65535, do: :ok, else: {:error, :unsupported}
  end

  def build(t, id) do
    dir = Path.join(System.tmp_dir!(), id)
    File.mkdir!(dir)

    try do
      path = Path.join(dir, "metadata")

      args = [
        "buildx",
        "build",
        "--push",
        "--build-arg",
        "GOODBASE_BUILD_ID=" <> id,
        "--metadata-file",
        path,
        "--tag",
        t.repository <> ":" <> id,
        "app"
      ]

      with {:ok, 0, _} <- exec(t, "docker", args, 3_600_000),
           {:ok, data} <- File.read(path),
           {:ok, %{"containerimage.digest" => "sha256:" <> hash = digest}} <- JSON.decode(data),
           true <- Config.hash?(hash) do
        {:ok,
         %{
           image: t.repository <> "@" <> digest,
           digest: digest,
           build_id: id,
           revision: t.revision
         }}
      else
        _ -> {:error, :failed}
      end
    after
      File.rm_rf!(dir)
    end
  end

  def remote(t, phase, r) do
    with :ok <- validate(t),
         true <-
           String.starts_with?(r.image, t.repository <> "@") and r.environment == t.environment,
         true <- phase == :prepare or Config.artifact?(r) do
      request = %{
        phase: phase,
        app: t.app,
        release: r,
        rollback: phase == :prepare and t[:prior] != nil,
        env:
          if(phase != :prepare, do: Map.merge(Command.env(r), GoodBase.Deploy.Evidence.env(t, r))),
        args: if(phase == :postdeploy, do: Command.args(r) ++ GoodBase.Deploy.Evidence.args(t, r))
      }

      payload = Base.url_encode64(JSON.encode!(request), padding: false)

      opts =
        ~w(BatchMode=yes StrictHostKeyChecking=yes GlobalKnownHostsFile=/dev/null UpdateHostKeys=no ConnectTimeout=10) ++
          ["UserKnownHostsFile=" <> t.known_hosts]

      args =
        ["-F", "/dev/null", "-T", "-p", to_string(Map.get(t, :port, 22))] ++
          Enum.flat_map(opts, &["-o", &1]) ++ [t.host, "goodbase-ssh " <> payload]

      with {:ok, 0, out} <- exec(t, "ssh", args, 1_800_000),
           {:ok, response} <- JSON.decode(out) do
        decode(response)
      else
        _ -> {:error, :unknown}
      end
    else
      _ -> {:error, :unsupported}
    end
  end

  defp decode(%{"ok" => data}), do: {:ok, data}

  for reason <- ~w(stale missing_image failed blocked incompatible unsupported busy)a do
    defp decode(%{"error" => unquote(to_string(reason))}), do: {:error, unquote(reason)}
  end

  defp decode(_), do: {:error, :unknown}
  defp exec(t, program, args, ms), do: Map.get(t, :exec, &Command.exec/3).(program, args, ms)
end
