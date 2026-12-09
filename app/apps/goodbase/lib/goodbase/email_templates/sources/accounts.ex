defmodule GoodBase.EmailTemplates.Sources.Accounts do
  @moduledoc """
  The account emails `GoodBase.Accounts.UserNotifier` sends: log-in links,
  confirmations, email changes and being added to an account.
  """
  @behaviour GoodBase.EmailTemplates.Source

  alias GoodBase.EmailTemplates.Template

  @dir Path.expand("../../../../priv/email_templates/accounts", __DIR__)
  @names ~w(login_link confirmation update_email added_to_account)

  for name <- @names, ext <- ~w(subject text html) do
    @external_resource Path.join(@dir, "#{name}.#{ext}.liquid")
  end

  @defaults Map.new(@names, &{&1, Template.read_defaults(@dir, &1)})

  @user %{"email" => "ada@example.com"}

  @impl true
  def key, do: "accounts"

  @impl true
  def name, do: "Accounts"

  @impl true
  def templates do
    [
      %Template{
        key: "accounts:login_link",
        label: "Log-in link",
        description: "A magic link to log in, for a user whose address is confirmed.",
        defaults: @defaults["login_link"],
        sample: %{"user" => @user, "url" => "https://example.com/users/log-in/SAMPLE-TOKEN"}
      },
      %Template{
        key: "accounts:confirmation",
        label: "Confirmation",
        description: "The first log-in link, which also confirms the address.",
        defaults: @defaults["confirmation"],
        sample: %{"user" => @user, "url" => "https://example.com/users/log-in/SAMPLE-TOKEN"}
      },
      %Template{
        key: "accounts:update_email",
        label: "Email change",
        description: "A link to confirm a new address, sent to that address.",
        defaults: @defaults["update_email"],
        sample: %{
          "user" => @user,
          "url" => "https://example.com/users/settings/confirm-email/SAMPLE-TOKEN"
        }
      },
      %Template{
        key: "accounts:added_to_account",
        label: "Added to an account",
        description: "Tells a user a member added them to an account.",
        defaults: @defaults["added_to_account"],
        sample: %{
          "user" => @user,
          "account" => %{"name" => "Acme Corp"},
          "dashboard_url" => "https://example.com/dashboard/accounts/acme-corp"
        }
      }
    ]
  end
end
