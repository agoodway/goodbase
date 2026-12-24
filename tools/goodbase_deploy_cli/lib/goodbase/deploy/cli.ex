defmodule GoodBase.Deploy.CLI do
  @moduledoc "Runs one deployment command against a named environment from one trusted machine."
  alias GoodBase.Deploy.{Runner, Settings}

  def main([command | args]) do
    env = System.get_env()
    System.delete_env("GOODBASE_DEPLOY_SIGNING_KEY")
    root = Path.expand("../../../../../", __DIR__)

    case File.cd!(root, fn -> run(command, args, Settings.load(root, env)) end) do
      {:ok, output} when is_binary(output) ->
        IO.puts(output)

      {:ok, report} ->
        IO.puts(JSON.encode!(report))

      {:error, message} when is_binary(message) ->
        IO.puts(:stderr, "Deployment stopped: #{message}.")
        System.halt(1)

      {:error, code} ->
        IO.puts(
          :stderr,
          "Deployment stopped (#{code}). Check target configuration and deploy-status."
        )

        System.halt(1)
    end
  end

  def execute(["deploy"], a, t), do: Runner.deploy(a, t)
  def execute(["resume", id], a, t), do: Runner.resume(a, t, id)
  def execute(["rollback", id], a, t), do: Runner.deploy(a, Map.put(t, :rollback, id))
  def execute(["status"], a, t), do: Runner.current_status(a, t, false)
  def execute(["verify"], a, t), do: Runner.current_status(a, t, true)
  def execute(_, _, _), do: {:error, :config}

  defp run("init", args, sources) do
    name = List.first(args)
    with {:ok, result} <- Settings.init(name, sources), do: {:ok, init_message(name, result)}
  end

  defp run(command, args, sources) do
    name = List.first(args)

    with {:ok, adapter, target} <- Settings.target(name, sources, revision()),
         :ok <- require_clean_build(command, target) do
      announce(command, target, Settings.overrides(sources))
      execute([command | Enum.drop(args, 1)], adapter, target)
    end
  end

  defp revision do
    {sha, 0} = System.cmd("git", ["rev-parse", "HEAD"])
    String.trim(sha)
  end

  defp require_clean_build("deploy", %{environment: name}) when name != "development" do
    case System.cmd("git", ["status", "--porcelain"]) do
      {"", 0} -> :ok
      _ -> {:error, "commit or remove local changes before deploying to #{name}"}
    end
  end

  defp require_clean_build(_, _), do: :ok

  defp announce(command, t, overrides) do
    subject =
      if command == "deploy", do: "deploy #{String.slice(t.revision, 0, 7)}", else: command

    IO.puts(:stderr, "#{subject}: #{t.app} (#{t.environment}) on #{t.provider}")
    if overrides != [], do: IO.puts(:stderr, "Overridden by #{Enum.join(overrides, ", ")}")
  end

  defp init_message(name, result) do
    variables =
      "GOODBASE_DEPLOY_PUBLIC_KEY=#{result.public_key} GOODBASE_COORDINATED_ENVIRONMENT=#{name}"

    next =
      case result.provider do
        :fly -> "fly secrets set --stage --app #{result.app} #{variables}"
        :ssh -> "Add to release.env on the host:\n" <> String.replace(variables, " ", "\n")
      end

    """
    Signing key: #{result.key}
    Back it up. To deploy from another machine, copy it there instead of creating a new one.

    Give the app the public key:

    #{next}\
    """
  end
end
