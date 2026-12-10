defmodule GoodBase.Webhooks.Example do
  @moduledoc """
  An example source, listed in dev and test config only, so a fresh clone can
  send a test event and watch it arrive. A product lists its own sources in
  place of this one.
  """

  @behaviour GoodBase.Webhooks.Source

  alias GoodBase.Webhooks.EventType

  @impl true
  @doc "Returns `\"example\"`."
  @spec key() :: String.t()
  def key, do: "example"

  @impl true
  @doc "Returns the group heading."
  @spec name() :: String.t()
  def name, do: "Example"

  @impl true
  @doc "Returns the example types."
  @spec types() :: [EventType.t()]
  def types do
    [
      %EventType{
        name: "example:ping",
        label: "Ping",
        description: "A test event with no business meaning.",
        sample: %{"message" => "Hello from the webhooks example"}
      },
      %EventType{
        name: "example:order_paid",
        label: "Order paid",
        description: "An example of a business event: an order's payment succeeded.",
        sample: %{"order_id" => "ord_123", "total_cents" => 4200, "currency" => "usd"}
      }
    ]
  end
end
