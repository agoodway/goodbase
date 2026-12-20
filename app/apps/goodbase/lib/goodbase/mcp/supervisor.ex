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

  alias GoodBase.MCP.{
    ClientCapabilities,
    CompositeServer,
    Declarations,
    Discovery,
    PluginTool,
    Policy
  }

  @doc "Starts the supervisor."
  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts), do: Supervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    Enum.each(MCP.middleware(), fn mod ->
      unless Code.ensure_loaded?(mod) and function_exported?(mod, :call, 3),
        do: raise(ArgumentError, "invalid MCP middleware")
    end)

    account = children_for(MCP.Runtime, MCP.server(), MCP.components(), :account)

    admin =
      if server = MCP.admin_server() do
        children_for(MCP.AdminRuntime, server, MCP.admin_components(), :admin)
      else
        Policy.clear(:admin)
        []
      end

    Supervisor.init(account ++ admin, strategy: :rest_for_one)
  end

  defp children_for(name, server, components, audience) do
    key = if audience == :admin, do: :admin_server, else: :server

    case Policy.build(server, audience, components) do
      {:ok, rules} -> Policy.store(rules, audience)
      {:error, reason} -> raise ArgumentError, invalid_server_message(key, server, reason)
    end

    extras = components -- server.__goodbase_mcp_components__()
    info = server.__mcp_dsl_component__()
    extensions = bind_extensions(MCP.extensions(audience), audience, server, extras)

    {handler, args} =
      if composite?(extras, info),
        do: {composite_handler(audience), {server, extras}},
        else: {server, []}

    runtime = runtime_child(name, handler, args, extensions)
    skills = Enum.flat_map(MCP.skills_dirs(audience), &load_skills/1)
    GoodBase.Extensions.unique!(Enum.map(skills, & &1.uri), :skill)

    if skills == [],
      do: [runtime],
      else: [runtime, %{id: {:skills, name}, start: {__MODULE__, :add_skills, [name, skills]}}]
  end

  defp composite?(extras, info) do
    extras != [] or Enum.any?(info.tools, &PluginTool.bridge/1) or MCP.middleware() != [] or
      info.prompts != [] or info.resource_templates != [] or
      Enum.any?(info.resources, &(not Policy.ui_resource?(&1.id)))
  end

  defp composite_handler(:account), do: CompositeServer
  defp composite_handler(:admin), do: CompositeServer.Admin

  defp bind_extensions([], _, _, _), do: %{middleware: [], cache_hints: %{}}

  defp bind_extensions(modules, audience, server, extras) do
    catalog = MCP.Server.catalog(server, extras)
    existing = Map.get(server.__server_capabilities__(), "extensions", %{})
    compiled = Declarations.compile!(audience, modules, Map.put(catalog, :extensions, existing))

    discovery = %{
      audience: audience,
      select: &MCP.Server.select(catalog, &1, &2, &3),
      extensions: &Declarations.extensions(compiled, &1)
    }

    cache_hints =
      if Enum.any?(compiled.server_extensions, fn {_, entry} -> entry.requires != [] end),
        do: %{"server/discover" => [cache_scope: :private, ttl_ms: 0]},
        else: %{}

    %{
      middleware: [{Discovery, discovery}, {MCP.Server.Annotations, compiled}],
      cache_hints: cache_hints
    }
  end

  @doc "Installs skills on the account runtime."
  @spec add_skills([Skills.Skill.t()]) :: :ignore | {:error, term()}
  def add_skills(skills), do: add_skills(MCP.Runtime, skills)

  @doc "Installs skills whenever the named MCP runtime restarts."
  @spec add_skills(module(), [Skills.Skill.t()]) :: :ignore | {:error, term()}
  def add_skills(name, skills) do
    case Server.add_skills(name, skills) do
      :ok -> :ignore
      {:error, reason} -> {:error, reason}
    end
  end

  defp load_skills(dir) do
    case Skills.load_all(dir) do
      {:ok, skills} ->
        skills

      {:error, {path, reason}} ->
        raise ArgumentError, "invalid MCP skill #{path} (skills:): #{inspect(reason)}"
    end
  end

  defp runtime_child(name, handler, handler_args, extensions) do
    config = Application.get_env(:goodbase, MCP, [])
    timeout = Keyword.get(config, :request_timeout_ms, 30_000)

    unless is_integer(timeout) and timeout > 0,
      do: raise(ArgumentError, "invalid MCP request_timeout_ms")

    Supervisor.child_spec(
      {Server.Runtime,
       name: name,
       transport: :mounted_http,
       handler: handler,
       handler_args: handler_args,
       middleware: [
         ClientCapabilities.middleware(),
         {GoodBase.AccountProfiles.MCPOperations, name} | extensions.middleware
       ],
       cache_hints: extensions.cache_hints,
       request_timeout_ms: timeout,
       services: Keyword.merge([replay_cache: []], Keyword.get(config, :extra_services, []))},
      id: name
    )
  end

  defp invalid_server_message(key, server, reason) do
    "invalid MCP server #{inspect(server)} (set by `config :goodbase, GoodBase.MCP, #{key}:`): " <>
      reason
  end
end
