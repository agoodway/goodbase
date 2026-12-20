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

  ## Options

    * `:set_password_url` - optional password-setup URL for invited passwordless
      users when magic-link login is disabled.
    * `:magic_link_enabled` - whether magic-link login is currently enabled
      (defaults to `GoodBase.Auth.magic_link_enabled?/0`).
  """
  def deliver_account_user_added_notification(user, account, dashboard_url, opts \\ []) do
    EmailTemplates.deliver("accounts:added_to_account", user.email, %{
      "user" => user_variables(user),
      "account" => %{"name" => account.name},
      "dashboard_url" => dashboard_url,
      "set_password_url" => Keyword.get(opts, :set_password_url),
      "magic_link_enabled" =>
        Keyword.get_lazy(opts, :magic_link_enabled, &GoodBase.Auth.magic_link_enabled?/0)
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

  @doc """
  Deliver instructions to confirm an email address without logging in.
  """
  @spec deliver_email_confirmation_instructions(User.t(), String.t()) ::
          {:ok, term()} | {:error, term()}
  def deliver_email_confirmation_instructions(user, url) do
    EmailTemplates.deliver("accounts:confirm_email", user.email, %{
      "user" => user_variables(user),
      "url" => url
    })
  end

  @doc """
  Deliver instructions to reset a user's password.
  """
  @spec deliver_reset_password_instructions(User.t(), String.t()) ::
          {:ok, term()} | {:error, term()}
  def deliver_reset_password_instructions(user, url) do
    EmailTemplates.deliver("accounts:reset_password", user.email, %{
      "user" => user_variables(user),
      "url" => url
    })
  end

  defp user_variables(user), do: %{"email" => user.email}
end
