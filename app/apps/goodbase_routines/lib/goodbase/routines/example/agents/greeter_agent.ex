defmodule GoodBase.Routines.Example.Agents.GreeterAgent do
  @moduledoc """
  EXAMPLE, safe to delete. A Jido agent with a fine-grained action and a flow wrapper.

  The `greet` signal runs one action in-process. The `start_greeting_flow` signal
  starts the durable workflow. Each action's result is merged into the agent state.
  """

  use Jido.Agent,
    name: "greeter",
    description: "Greets people directly or through the durable greeting workflow",
    schema: [
      message: [type: :string, default: ""],
      run_id: [type: :string, default: ""]
    ],
    signal_routes: [
      {"greet", GoodBase.Routines.Example.Actions.Greet},
      {"start_greeting_flow", GoodBase.Routines.Example.Actions.StartGreetingFlow}
    ]
end
