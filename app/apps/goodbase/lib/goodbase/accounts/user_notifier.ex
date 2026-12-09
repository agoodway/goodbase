defmodule GoodBase.Accounts.UserNotifier do
  @moduledoc """
  Delivers the account emails: login links, email-change confirmations and
  being added to an account. Their wording is in the `accounts:` email
  templates (`GoodBase.EmailTemplates.Sources.Accounts`).
  """
  alias GoodBase.Accounts.User
  alias GoodBase.EmailTemplates

  @doc """
  Deliver instructions to update a user email.
  """
  def deliver_update_email_instructions(user, url) do
    EmailTemplates.deliver("accounts:update_email", user.email, %{
      "user" => user_variables(user),
      "url" => url
    })
  end

  @doc """
  Tells a user they were added to an account, with the account's address.
  """
  def deliver_account_user_added_notification(user, account, dashboard_url) do
    EmailTemplates.deliver("accounts:added_to_account", user.email, %{
      "user" => user_variables(user),
      "account" => %{"name" => account.name},
      "dashboard_url" => dashboard_url
    })
  end

  @doc """
  Deliver instructions to log in with a magic link.
  """
  def deliver_login_instructions(user, url) do
    key =
      case user do
        %User{confirmed_at: nil} -> "accounts:confirmation"
        _ -> "accounts:login_link"
      end

    EmailTemplates.deliver(key, user.email, %{"user" => user_variables(user), "url" => url})
  end

  defp user_variables(user), do: %{"email" => user.email}
end
