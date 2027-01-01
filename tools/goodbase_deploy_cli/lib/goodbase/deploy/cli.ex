defmodule GoodBase.Deploy.CLI do
  @moduledoc "Runs one deployment command against a named environment from one trusted machine."
  alias GoodBase.Deploy.{Runner, Settings, UnitResults}

  @reporting ["deploy", "resume", "rollback"]

  def main([command | args]) do
    env = take_env()
    root = Path.expand("../../../../../", __DIR__)

    result = File.cd!(root, fn -> run(command, args, Settings.load(root, env)) end)

    if output(result) != 0, do: System.halt(1)
  end

  @doc "Reads the environment, then removes the secrets that fly, ssh and docker must not inherit."
  def take_env do
    env = System.get_env()
    System.delete_env("GOODBASE_DEPLOY_SIGNING_KEY")
    System.delete_env("GOODFLOWS_API_KEY")
    env
  end

  @doc "Prints a result: the report as JSON on stdout, the setup line and errors on stderr."
  def output({:ok, message}) when is_binary(message) do
    IO.puts(message)
    0
  end

  def output({:ok, report}) do
    with %{"summary" => line} <- report[:setup], do: IO.puts(:stderr, line)
    IO.puts(JSON.encode!(report))
    0
  end

  def output({:error, :setup}) do
    IO.puts(
      :stderr,
      "Deployment finished, but the strict setup check failed (setup). The release is live " <>
        "and postdeploy succeeded, so this is not a migration blocker. Complete the pending " <>
        "steps at /admin/setup, then resume this deployment ID to recheck."
    )

    1
  end

  def output({:error, message}) when is_binary(message) do
    IO.puts(:stderr, "Deployment stopped: #{message}.")
    1
  end

  def output({:error, code}) do
    IO.puts(
      :stderr,
      "Deployment stopped (#{code}). Check target configuration and deploy-status."
    )

    1
  end

  def execute(["deploy"], a, t), do: ship(t, fn -> Runner.deploy(a, reporting("deploy", t)) end)

  def execute(["resume", id], a, t),
    do: ship(t, fn -> Runner.resume(a, reporting("resume", t), id) end)

  def execute(["rollback", id], a, t),
    do: Runner.deploy(a, reporting("rollback", Map.put(t, :rollback, id)))

  def execute(["status"], a, t), do: Runner.current_status(a, t, false)
  def execute(["verify"], a, t), do: Runner.current_status(a, t, true)
  def execute(_, _, _), do: {:error, :config}

  @doc "Adds the report callbacks for commands that change the release. Status and verify get none."
  def reporting(command, t) when command in @reporting do
    t = Map.put(t, :report_setup, &IO.puts(:stderr, &1["summary"]))

    case t[:goodflows] do
      %{report: report} -> Map.put(t, :report, report)
      _ -> t
    end
  end

  def reporting(_, t), do: t

  # A build ships the commit's test results; a rollback reuses an image that
  # already carries its own.
  defp ship(%{results: results} = t, deploy) do
    {result, shipped} = UnitResults.with_staged(results, t.revision, deploy)

    IO.puts(
      :stderr,
      if(shipped.included,
        do: "Unit results: the release carries #{shipped.file}.",
        else:
          "Unit results: none shipped, because #{shipped.reason}. The release says it has none."
      )
    )

    with {:ok, report} <- result, do: {:ok, Map.put(report, :unit_results, shipped)}
  end

  @doc """
  Where the deploy finds the commit's test results: `GOODBASE_TEST_RESULTS`,
  relative to `app/`, else `app/_build/test/unit_results`, as `mix test` writes them.
  """
  def results(env, changes) do
    app = Path.expand("app")

    source =
      case env["GOODBASE_TEST_RESULTS"] do
        blank when blank in [nil, ""] -> Path.join(app, "_build/test/unit_results")
        dir -> Path.expand(dir, app)
      end

    %{app: app, source: source, dirty: String.trim(changes) != ""}
  end

  defp run("init", args, sources) do
    name = List.first(args)
    with {:ok, result} <- Settings.init(name, sources), do: {:ok, init_message(name, result)}
  end

  defp run(command, args, sources) do
    name = List.first(args)

    with {:ok, adapter, target} <- Settings.target(name, sources, revision()),
         :ok <- require_clean_build(command, target) do
      announce(command, target, Settings.overrides(sources))
      {changes, 0} = System.cmd("git", ["status", "--porcelain", "--", "app"])
      target = Map.put(target, :results, results(sources.env, changes))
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

  @doc "Prints what the command will do, and whether GoodFlows records it, on stderr."
  def announce(command, t, overrides) do
    subject =
      if command == "deploy", do: "deploy #{String.slice(t.revision, 0, 7)}", else: command

    IO.puts(:stderr, "#{subject}: #{t.app} (#{t.environment}) on #{t.provider}")
    if overrides != [], do: IO.puts(:stderr, "Overridden by #{Enum.join(overrides, ", ")}")

    case t[:goodflows] do
      _ when command not in @reporting -> :ok
      %{report: _, project: project} -> IO.puts(:stderr, "GoodFlows reporting on (#{project})")
      %{warning: warning} -> IO.puts(:stderr, warning)
      nil -> :ok
    end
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
