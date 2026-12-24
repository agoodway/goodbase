defmodule GoodBase.Deploy.CLI do
  @moduledoc "Composition root for the protected workflow and single-host development."
  alias GoodBase.Deploy.{Config, Fly, Runner, SSH}

  def main(args) do
    env = System.get_env()
    System.delete_env("GOODBASE_DEPLOY_SIGNING_KEY")
    root = Path.expand("../../../../../", __DIR__)

    result =
      File.cd!(root, fn ->
        with {sha, 0} <- System.cmd("git", ["rev-parse", "HEAD"]),
             {:ok, adapter, target} <- target(env, fly_configs(), String.trim(sha)) do
          execute(args, adapter, target)
        else
          _ -> {:error, :config}
        end
      end)

    if output(result) != 0, do: System.halt(1)
  end

  @doc "Prints a result: the report as JSON on stdout, the setup line and errors on stderr."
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

  def output({:error, code}) do
    IO.puts(
      :stderr,
      "Deployment stopped (#{code}). Check target configuration and deploy-status."
    )

    1
  end

  def execute(["deploy"], a, t), do: Runner.deploy(a, report_setup(t))
  def execute(["resume", id], a, t), do: Runner.resume(a, report_setup(t), id)

  def execute(["rollback", id], a, t),
    do: Runner.deploy(a, t |> Map.put(:rollback, id) |> report_setup())

  def execute(["status"], a, t), do: Runner.current_status(a, t, false)
  def execute(["verify"], a, t), do: Runner.current_status(a, t, true)
  def execute(_, _, _), do: {:error, :config}

  defp report_setup(t), do: Map.put(t, :report_setup, &IO.puts(:stderr, &1["summary"]))

  def target(env, toml, revision) do
    name = required(env, "GOODBASE_DEPLOY_ENVIRONMENT")
    <<seed::binary-size(32)>> = Base.decode64!(required(env, "GOODBASE_DEPLOY_SIGNING_KEY"))
    {module, opts} = provider(env, toml)

    t =
      Map.merge(opts, %{
        environment: name,
        revision: revision,
        coordinator: coordinator(env, name),
        signer: fn msg -> :crypto.sign(:eddsa, :none, msg, [seed, :ed25519]) end
      })

    if Config.valid?(t), do: {:ok, module, t}, else: {:error, :config}
  rescue
    _ -> {:error, :config}
  end

  defp required(env, key) do
    case Map.fetch!(env, key) do
      "" -> raise ArgumentError
      v -> v
    end
  end

  defp coordinator(env, "development") do
    dir = required(env, "GOODBASE_DEPLOY_STATE")
    :absolute = Path.type(dir)
    {:local, dir}
  end

  defp coordinator(env, _) do
    "true" = required(env, "GITHUB_ACTIONS")
    ref = required(env, "GOODBASE_DEPLOY_WORKFLOW")
    ^ref = required(env, "GITHUB_WORKFLOW_REF")
    {:github, ref, required(env, "GOODBASE_DEPLOY_BUCKET")}
  end

  defp fly_configs do
    for {name, file} <- [{"production", "fly.toml"}, {"staging", "fly.staging.toml"}],
        {:ok, config} <- [File.read(Path.join("app", file))],
        into: %{},
        do: {name, config}
  end

  defp fly_app(toml) do
    [_, app] = Regex.run(~r/^app\s*=\s*"([^"]+)"/m, toml)
    app
  end

  defp fly_target("development", toml) when is_binary(toml), do: {toml, "fly.toml"}
  defp fly_target("development", configs), do: {Map.fetch!(configs, "production"), "fly.toml"}

  defp fly_target(name, configs) when name in ["production", "staging"] do
    primary = fly_app(Map.fetch!(configs, "production"))
    if configs["staging"] && fly_app(configs["staging"]) == primary, do: raise(ArgumentError)
    {Map.fetch!(configs, name), if(name == "staging", do: "fly.staging.toml", else: "fly.toml")}
  end

  defp provider(%{"GOODBASE_DEPLOY_PROVIDER" => "fly"} = env, configs) do
    name = env["GOODBASE_DEPLOY_ENVIRONMENT"]
    {toml, file} = fly_target(name, configs)
    app = fly_app(toml)

    if name != "development" and app != required(env, "GOODBASE_FLY_APP"),
      do: raise(ArgumentError)

    [_, region] = Regex.run(~r/^primary_region\s*=\s*"([^"]+)"/m, toml)

    groups =
      case env["GOODBASE_FLY_GROUPS"] do
        v when v in [nil, ""] ->
          %{"app" => {:web, [region]}}

        v ->
          %{} = decoded = JSON.decode!(v)
          if map_size(decoded) == 0, do: raise(ArgumentError)

          Map.new(decoded, fn {name, [kind | [_ | _] = regions]} ->
            {name, {Map.fetch!(%{"web" => :web, "worker" => :worker}, kind), regions}}
          end)
      end

    {Fly.Adapter,
     %{
       provider: :fly,
       app: app,
       dir: Path.expand("app"),
       fly_config: file,
       groups: groups,
       compatible_digest: env["GOODBASE_COMPATIBLE_DIGEST"]
     }}
  end

  defp provider(%{"GOODBASE_DEPLOY_PROVIDER" => "ssh"} = env, _) do
    path = required(env, "GOODBASE_SSH_KNOWN_HOSTS")
    true = File.regular?(path)

    {SSH.Adapter,
     %{
       provider: :ssh,
       app: required(env, "GOODBASE_SSH_APP"),
       host: required(env, "GOODBASE_SSH_HOST"),
       repository: required(env, "GOODBASE_SSH_REPOSITORY"),
       known_hosts: path,
       port: String.to_integer(Map.get(env, "GOODBASE_SSH_PORT", "22"))
     }}
  end
end
