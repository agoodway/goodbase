defmodule GoodBase.Notifications.Channels.Email do
  @moduledoc "Immediate notifications use the durable email delivery lease."
  alias GoodBase.Notifications.Emails
  @behaviour GoodBase.Notifications.Channel
  @impl true
  def key, do: :email
  @impl true
  def label, do: "Email"
  @impl true
  def allowed_deliveries, do: [:immediate, :digest, :off]
  @impl true
  def deliver(n, _, _, _) do
    with {:ok, _} <- Emails.deliver(n.id), do: :ok
  end
end
