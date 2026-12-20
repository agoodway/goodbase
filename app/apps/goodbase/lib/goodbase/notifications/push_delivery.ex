defmodule GoodBase.Notifications.PushDelivery do
  @moduledoc "Per-installation delivery lease. A nil deadline records a terminal outcome."
  use Ecto.Schema

  @primary_key false
  schema "notification_push_deliveries" do
    field :notification_id, :binary_id, primary_key: true
    field :installation_id, :binary_id, primary_key: true
    field :lease_until, :utc_datetime_usec
  end
end
