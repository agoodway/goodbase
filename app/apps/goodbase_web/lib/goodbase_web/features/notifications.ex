defmodule GoodBaseWeb.Features.Notifications do
  @moduledoc "Declares the notification inbox unit."

  @behaviour GoodBase.Features.Source

  @impl true
  def feature do
    %{
      id: "notifications",
      units: [
        %{
          id: "notifications.mark_read",
          name: "Mark notifications read",
          operations: ["notifications.mark_read"],
          routes: ["/dashboard/accounts/:account_slug/notifications"],
          outcomes: %{
            success: "the chosen notifications in the person's inbox are read, and no others",
            invalid: "the person's notifications are unchanged"
          }
        }
      ]
    }
  end
end
