defmodule GoodBase.Routines.Example.Flows.GreetingFlow do
  @moduledoc """
  EXAMPLE, safe to delete. A two-step pgflow whose first step runs a Jido action.

  Start it with `%{"name" => "Ada"}`.
  """

  use PgFlow.Flow

  alias GoodBase.Routines.Example.Actions.Greet

  @flow queue: :example_greeting, max_attempts: 3, base_delay: 1, timeout: 30

  @doc "Shown by the list_flows and describe_flow MCP tools."
  @spec description() :: String.t()
  def description, do: "Greets the person in input.name, then shouts the greeting"

  step :greet do
    fn input, _ctx ->
      {:ok, result} = Jido.Exec.run(Greet, %{name: input["name"]})
      result
    end
  end

  step :shout, depends_on: [:greet] do
    fn deps, _ctx ->
      %{message: String.upcase(deps["greet"]["message"])}
    end
  end
end
