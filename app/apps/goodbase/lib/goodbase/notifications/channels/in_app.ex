defmodule GoodBase.Notifications.Channels.InApp do
  @moduledoc "Announces unread notifications to the recipient's inbox."
  @behaviour GoodBase.Notifications.Channel
  @impl true
  def key, do: :in_app
  @impl true
  def label, do: "In app"
  @impl true
  def allowed_deliveries, do: [:immediate, :off]
  @impl true
  def deliver(n, _, _, _) do
    Phoenix.PubSub.broadcast(
      GoodBase.PubSub,
      GoodBase.Notifications.topic(n.account_id, n.user_id),
      {:notification, n.id}
    )
  end
end
