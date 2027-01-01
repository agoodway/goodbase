defmodule GoodBaseWeb.Features.Account do
  @moduledoc "Declares the account settings unit."

  @behaviour GoodBase.Features.Source

  @impl true
  def feature do
    %{
      id: "account",
      units: [
        %{
          id: "account.update_settings",
          name: "Update account settings",
          operations: ["account.update_settings"],
          routes: ["/dashboard/accounts/:account_slug/settings"],
          outcomes: %{
            success: "the account has the chosen time zone",
            invalid: "the account's settings are unchanged",
            rejected: "the account's settings are unchanged"
          }
        }
      ]
    }
  end
end
