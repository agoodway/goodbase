defmodule GoodBase.Notifications.Channel do
  @moduledoc "An immediate delivery adapter. Use the notification ID for provider idempotency."
  alias GoodBase.Accounts.User
  alias GoodBase.Notifications.Notification
  @callback key() :: atom()
  @callback label() :: String.t()
  @callback allowed_deliveries() :: [atom()]
  @callback deliver(Notification.t(), User.t(), map(), keyword()) :: :ok | {:error, term()}
end
