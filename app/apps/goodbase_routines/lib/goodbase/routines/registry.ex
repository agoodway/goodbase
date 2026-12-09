defmodule GoodBase.Routines.Registry do
  @moduledoc """
  Decides which flows, actions and agents the routines MCP tools expose.

  Modules are discovered by namespace: any module of the configured OTP apps
  named `<Namespace>.Flows.*`, `<Namespace>.Actions.*` or `<Namespace>.Agents.*`
  is registered when it is a pgflow flow, a Jido action or a Jido agent.
  Nothing is discovered until both lists are set:

      config :goodbase_routines, GoodBase.Routines.Registry,
        apps: [:my_app],
        namespaces: [MyApp.Routines]

  Each kind can instead be an explicit list, which replaces discovery:

      config :goodbase_routines, GoodBase.Routines.Registry,
        flows: [MyApp.Routines.Flows.Import],
        actions: :discover,
        agents: :discover
  """

  @kinds %{
    flows: {"Flows", :__pgflow_definition__},
    actions: {"Actions", :__action_metadata__},
    agents: {"Agents", :__agent_metadata__}
  }

  @doc "Registered pgflow flow modules (multi-step flows, not jobs)."
  @spec flows() :: [module()]
  def flows, do: pgflow_modules(:flow)

  @doc "Registered pgflow job modules. Not exposed over MCP; workers still need them."
  @spec jobs() :: [module()]
  def jobs, do: pgflow_modules(:job)

  @doc "Registered Jido action modules."
  @spec actions() :: [module()]
  def actions, do: modules(:actions)

  @doc "Registered Jido agent modules."
  @spec agents() :: [module()]
  def agents, do: modules(:agents)

  @doc "Finds a registered flow by its slug."
  @spec fetch_flow(String.t()) :: {:ok, module()} | :error
  def fetch_flow(slug), do: find(flows(), slug, &flow_slug/1)

  @doc "Finds a registered action by its name."
  @spec fetch_action(String.t()) :: {:ok, module()} | :error
  def fetch_action(name), do: find(actions(), name, & &1.name())

  @doc "Finds a registered agent by its name."
  @spec fetch_agent(String.t()) :: {:ok, module()} | :error
  def fetch_agent(name), do: find(agents(), name, & &1.name())

  @doc "Returns the slug pgflow stores a flow module under."
  @spec flow_slug(module()) :: String.t()
  def flow_slug(flow), do: Atom.to_string(flow.__pgflow_slug__())

  defp find(modules, name, name_fun) do
    case Enum.find(modules, &(name_fun.(&1) == name)) do
      nil -> :error
      module -> {:ok, module}
    end
  end

  defp pgflow_modules(type) do
    Enum.filter(modules(:flows), &(&1.__pgflow_definition__().flow_type == type))
  end

  defp modules(kind) do
    {segment, marker} = Map.fetch!(@kinds, kind)

    candidates =
      case Keyword.get(config(), kind, :discover) do
        :discover -> discover(segment)
        list when is_list(list) -> list
      end

    Enum.filter(candidates, &(Code.ensure_loaded?(&1) and function_exported?(&1, marker, 0)))
  end

  defp discover(segment) do
    prefixes =
      for namespace <- Keyword.get(config(), :namespaces, []) do
        "#{inspect(namespace)}.#{segment}."
      end

    for app <- Keyword.get(config(), :apps, []),
        module <- List.wrap(Application.spec(app, :modules)),
        String.starts_with?(inspect(module), prefixes) do
      module
    end
    |> Enum.sort()
  end

  defp config, do: Application.get_env(:goodbase_routines, __MODULE__, [])
end
