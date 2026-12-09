defmodule GoodBase.Routines.Example.Actions.StartGreetingFlow do
  @moduledoc """
  EXAMPLE, safe to delete. A Jido action that wraps a whole pgflow.

  An agent that can run this action can start a durable workflow as one tool call.
  """

  use Jido.Action,
    name: "start_greeting_flow",
    description: "Start the durable greeting workflow and return its run_id",
    schema: [
      name: [type: :string, required: true, doc: "Who to greet"]
    ]

  alias GoodBase.Routines.Example.Flows.GreetingFlow
  alias GoodBase.Routines.Runs

  @impl true
  def run(params, context) do
    # Passing the context records the run under the caller's account.
    with {:ok, run_id} <- Runs.start_flow(GreetingFlow, %{"name" => params.name}, context) do
      {:ok, %{run_id: run_id, flow: "example_greeting", status: "started"}}
    end
  end
end
