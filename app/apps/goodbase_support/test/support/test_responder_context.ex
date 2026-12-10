defmodule GoodBase.Support.TestResponderContext do
  @moduledoc "Test `GoodBase.Support.ResponderContext` providing an addendum and extra tool."
  @behaviour GoodBase.Support.ResponderContext

  @impl true
  def system_prompt_addendum(_session, _user, _account) do
    "Product name is AcmeCloud."
  end

  @impl true
  def extra_tools(_session, _user, _account) do
    [
      %{
        name: "lookup_status",
        description: "Look up system status.",
        parameters: %{"type" => "object", "properties" => %{}},
        execute: fn _args -> {:ok, %{status: "operational"}} end
      }
    ]
  end
end
