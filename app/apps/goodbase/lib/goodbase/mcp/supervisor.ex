defmodule GoodBase.MCP.Supervisor do
  @moduledoc """
  Supervises what the MCP endpoint needs: the Arbor runtime behind the mounted
  HTTP transport.

  On start it builds the configured server's access rules with
  `GoodBase.MCP.Policy.build/1` and stores them for `GoodBase.MCP.Policy.rules/0`.
  An invalid server stops the app from booting.

  When `GoodBase.MCP.skills_dir/0` names a directory, it loads every Agent
  Skill under it with `Arbor.MCP.Skills.load_all/2` and adds them to the
  runtime. An invalid skill also stops the app from booting.
  """

  use Supervisor

  alias Arbor.MCP.{Server, Skills}
  alias GoodBase.MCP
  alias GoodBase.MCP.{CompositeServer, Policy}

  @doc "Starts the supervisor."
  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts), do: Supervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    server = MCP.server()
    extra_components = MCP.components()

    case Policy.build(server, :account, extra_components) do
      {:ok, rules} -> Policy.store(rules, :account)
      {:error, reason} -> raise ArgumentError, invalid_server_message(:server, server, reason)
    end

    extras = extra_components -- server.__goodbase_mcp_components__()

    {handler, handler_args} =
      case extras do
        [] -> {server, []}
        components -> {CompositeServer, {server, components}}
      end

    runtime = runtime_child(MCP.Runtime, handler, handler_args)

    # The skills live in the runtime's registry, so they are added again
    # whenever the runtime restarts (rest_for_one).
    account_children =
      case load_skills(MCP.skills_dir()) do
        [] -> [runtime]
        skills -> [runtime, %{id: :skills, start: {__MODULE__, :add_skills, [skills]}}]
      end

    children = account_children ++ admin_children()

    Supervisor.init(children, strategy: :rest_for_one)
  end

  @doc false
  @spec add_skills([Skills.Skill.t()]) :: :ignore | {:error, term()}
  def add_skills(skills) do
    case Server.add_skills(MCP.Runtime, skills) do
      :ok -> :ignore
      {:error, reason} -> {:error, reason}
    end
  end

  # An invalid skill stops the app from booting, as an invalid server does.
  defp load_skills(nil), do: []

  defp load_skills(dir) do
    case Skills.load_all(dir) do
      {:ok, skills} ->
        skills

      {:error, {path, reason}} ->
        raise ArgumentError,
              "invalid MCP skill #{path} (set by `config :goodbase, GoodBase.MCP, skills:`): " <>
                inspect(reason)
    end
  end

  defp admin_children do
    case MCP.admin_server() do
      nil ->
        Policy.clear(:admin)
        []

      admin_server ->
        case Policy.build(admin_server, :admin) do
          {:ok, rules} ->
            Policy.store(rules, :admin)
            [runtime_child(MCP.AdminRuntime, admin_server)]

          {:error, reason} ->
            raise ArgumentError, invalid_server_message(:admin_server, admin_server, reason)
        end
    end
  end

  defp runtime_child(name, handler, handler_args \\ []) do
    Supervisor.child_spec(
      {Server.Runtime,
       name: name,
       transport: :mounted_http,
       handler: handler,
       handler_args: handler_args,
       request_timeout_ms: 30_000,
       services: [replay_cache: []]},
      id: name
    )
  end

  defp invalid_server_message(key, server, reason) do
    "invalid MCP server #{inspect(server)} (set by `config :goodbase, GoodBase.MCP, #{key}:`): " <>
      reason
  end
end
