defmodule GoodBase.Notifications.Links do
  @moduledoc """
  The behaviour of the module that builds the absolute links in notification
  emails, configured as `config :goodbase, GoodBase.Notifications, links: ...`
  (`GoodBaseWeb.NotificationLinks`), so `apps/goodbase` names no web module.
  """

  alias GoodBase.Accounts.Account

  @doc "Makes a path from a source's `render/2` absolute."
  @callback absolute_url(path :: String.t()) :: String.t()

  @doc "The account's Notifications settings page."
  @callback settings_url(Account.t()) :: String.t()

  @doc "The one-click unsubscribe link of one kind's email for one user in one account."
  @callback unsubscribe_url(user_id :: String.t(), account_id :: String.t(), kind :: String.t()) ::
              String.t()

  @doc "The one-click link that turns off one user's digest emails in one account."
  @callback digest_unsubscribe_url(user_id :: String.t(), account_id :: String.t()) ::
              String.t()
end
