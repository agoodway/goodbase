defmodule GoodBase.Webhooks.Inbound.Example do
  @moduledoc """
  Example inbound webhook handler listed in dev and test so a fresh clone can
  create an endpoint in `/admin/inbound-webhooks` or
  `/dashboard/accounts/:account_slug/webhooks/inbound`, POST a Standard
  Webhooks signed payload to it, and watch it process end to end.

  Declares `scope: :both` so it is available for both installation-wide and
  account-scoped endpoints; omitting `scope:` defaults to `:installation`.
  """
  use GoodBase.Webhooks.Inbound.Handler,
    key: "example",
    name: "Example",
    description: "Accepts example:ping events and ignores all other event types.",
    scope: :both,
    verifier: :standard_webhooks

  @impl true
  def handle_event(%{event_type: "example:ping"}), do: :ok
  def handle_event(_event), do: :ignore
end
