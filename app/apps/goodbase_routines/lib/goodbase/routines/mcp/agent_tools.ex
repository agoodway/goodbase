defmodule GoodBase.Routines.MCP.AgentTools do
  @moduledoc """
  Generic MCP tools for the Jido agents in `GoodBase.Routines.Registry`.

  An agent is asked by sending it one of the signals it routes. The agent runs
  the routed action and the reply is the agent's state afterwards. Nothing here
  names a specific agent.

  Each account talks to its own agent instances, so agent state is never shared
  between accounts. The signal's subject names the caller's account and user,
  which `GoodBase.Routines.Runs.start_flow/3` reads from an action's context.

  The signal data is validated against the routed action's schema before it is
  sent. An action that fails while running is logged by Jido and leaves the
  agent state unchanged; Jido does not report that failure to the caller.
  """

  use GoodBase.MCP.Tools

  alias GoodBase.MCP.{Context, Result}
  alias GoodBase.Routines.Jido, as: Instance
  alias GoodBase.Routines.{Registry, Runs}
  alias Jido.Action.Tool

  access "list_agents", scope: :read, permission: "routines:view"

  tool "list_agents", "List the agents and the signals each one accepts" do
    annotations(readOnlyHint: true)

    run(fn _args, state ->
      agents =
        for agent <- Registry.agents() do
          %{name: agent.name(), description: agent.description(), signals: signals(agent)}
        end

      {:ok, Result.ok(%{agents: agents}), state}
    end)
  end

  access "ask_agent", scope: :write, permission: "routines:run"

  tool "ask_agent", "Send a signal to an agent and return its state after handling it" do
    param(:agent, :string, required: true, description: "Agent name from list_agents")
    param(:signal, :string, required: true, description: "One of the agent's signals")
    param(:data, :object, default: %{}, description: "Payload for the signal")

    param(:agent_id, :string,
      description: "Instance to talk to. State is kept per id. Defaults to the agent name."
    )

    run(fn %{agent: name, signal: type, data: data} = args, state ->
      result =
        with {:ok, agent} <- fetch_agent(name),
             {:ok, target} <- fetch_target(agent, type),
             {:ok, data} <- prepare(target, data),
             instance = Runs.agent_instance_id(Context.current().scope, args[:agent_id] || name),
             {:ok, pid} <- ensure_started(agent, instance),
             {:ok, signal} <- new_signal(type, data),
             {:ok, replied} <- Jido.AgentServer.call(pid, signal) do
          Result.ok(%{agent: name, signal: type, state: replied.state})
        else
          {:error, message} when is_binary(message) -> Result.error(message)
          {:error, reason} -> Result.error("#{name} failed: #{inspect(reason)}")
        end

      {:ok, result, state}
    end)
  end

  # The subject carries the caller's account to actions that start flows.
  defp new_signal(type, data) do
    case Runs.signal_subject(Context.current().scope) do
      nil -> Jido.Signal.new(type, data, source: "/mcp")
      subject -> Jido.Signal.new(type, data, source: "/mcp", subject: subject)
    end
  end

  defp fetch_agent(name) do
    case Registry.fetch_agent(name) do
      {:ok, agent} -> {:ok, agent}
      :error -> {:error, "Unknown agent #{name}. Call list_agents."}
    end
  end

  defp fetch_target(agent, type) do
    case Enum.find(agent.signal_routes(), &(elem(&1, 0) == type)) do
      nil -> {:error, "#{agent.name()} accepts: #{Enum.join(signals(agent), ", ")}"}
      route -> {:ok, elem(route, 1)}
    end
  end

  # JSON keys arrive as strings. Actions expect the atom keys of their schema.
  defp prepare(target, data) do
    # function_exported?/3 does not load a module, and an agent's actions may
    # not be loaded yet: without this the data would skip validation.
    if is_atom(target) and Code.ensure_loaded?(target) and
         function_exported?(target, :validate_params, 1) do
      params = Tool.convert_params_using_schema(data, target.schema())

      case target.validate_params(params) do
        {:ok, _validated} -> {:ok, params}
        {:error, error} when is_exception(error) -> {:error, Exception.message(error)}
        {:error, reason} -> {:error, to_string(reason)}
      end
    else
      {:ok, data}
    end
  end

  defp signals(agent), do: Enum.map(agent.signal_routes(), &elem(&1, 0))

  defp ensure_started(agent, id) do
    case Instance.whereis(id) do
      nil -> start(agent, id)
      pid -> {:ok, pid}
    end
  end

  defp start(agent, id) do
    case Instance.start_agent(agent, id: id) do
      {:ok, pid} -> {:ok, pid}
      {:error, {:already_started, pid}} -> {:ok, pid}
      {:error, reason} -> {:error, reason}
    end
  end
end
