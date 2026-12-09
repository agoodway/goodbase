defmodule GoodBase.Routines.Example.Actions.Greet do
  @moduledoc """
  EXAMPLE, safe to delete. A minimal Jido action.

  Copy it into your app, under a namespace the registry is configured for,
  as a starting point.
  """

  use Jido.Action,
    name: "greet",
    description: "Build a greeting for a person",
    schema: [
      name: [type: :string, required: true, doc: "Who to greet"],
      greeting: [type: :string, default: "Hello", doc: "Word to greet with"]
    ]

  @impl true
  def run(params, _context) do
    {:ok, %{message: "#{params.greeting}, #{params.name}!"}}
  end
end
