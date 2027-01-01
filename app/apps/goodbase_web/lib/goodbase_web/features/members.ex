defmodule GoodBaseWeb.Features.Members do
  @moduledoc "Declares the account membership units."

  @behaviour GoodBase.Features.Source

  @impl true
  def feature do
    %{
      id: "members",
      units: [
        %{
          id: "members.add",
          name: "Add a member",
          operations: ["members.invite"],
          routes: ["/dashboard/accounts/:account_slug/users/new"],
          entrypoints: [{GoodBaseWeb.AccountUserFormComponent, "save"}],
          outcomes: %{
            success: "the person is a member of the account with the chosen roles",
            invalid: "the account's members and their roles are unchanged",
            rejected: "the account's members and their roles are unchanged"
          }
        },
        %{
          id: "members.remove",
          name: "Remove a member",
          operations: ["members.remove"],
          routes: ["/dashboard/accounts/:account_slug/users"],
          outcomes: %{
            success: "the person is no longer a member of the account",
            invalid: "the account's members are unchanged",
            rejected: "the account's members are unchanged"
          }
        }
      ]
    }
  end
end
