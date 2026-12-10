defmodule GoodBase.Webhooks.Inbound.Example do
  @moduledoc """
  Example inbound webhook handler listed in dev and test so a fresh clone can
  create an endpoint in `/admin/inbound-webhooks`, POST a Standard Webhooks
  signed payload to it, and watch it process end to end.
  """
  use GoodBase.Webhooks.Inbound.Handler,
    key: "example",
    name: "Example",
    description: "Accepts example:ping events and ignores all other event types.",
    verifier: :standard_webhooks

  @impl true
  def handle_event(%{event_type: "example:ping"}), do: :ok
  def handle_event(_event), do: :ignore
end
