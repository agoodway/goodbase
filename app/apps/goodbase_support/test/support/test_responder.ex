defmodule GoodBase.Support.TestResponder do
  @moduledoc "Programmable `GoodBase.Support.Responder` for deterministic tests."
  @behaviour GoodBase.Support.Responder

  @impl true
  def respond(message, context) do
    case Keyword.get(context.opts, :handler) do
      fun when is_function(fun, 2) -> fun.(message, context)
      _ -> {:ok, {:reply, "Test reply", %{}}}
    end
  end
end
