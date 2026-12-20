defmodule GoodBase.Notifications.Sources.AccountProfiles do
  @moduledoc "Account-safe usage notices and separate system notices for operators."
  @behaviour GoodBase.Notifications.Source
  alias GoodBase.Notifications.Kind

  @impl true
  def key, do: "account_profiles"
  @impl true
  def name, do: "Account profiles"
  @impl true
  def kinds do
    for {suffix, label, scope} <- [
          {"usage", "Usage alerts", :account},
          {"spending", "Spending alerts", :account},
          {"changes", "Profile changes", :account},
          {"operations", "Profile administration", :system}
        ] do
      %Kind{
        name: key() <> ":" <> suffix,
        label: label,
        description: label,
        scope: scope,
        permission: if(suffix == "spending", do: "spending:view"),
        recheck_inbox?: suffix == "spending",
        defaults: %{in_app: :immediate, email: :off}
      }
    end
  end

  @impl true
  def render(%{params: params}, scope) do
    title =
      case params["event"] do
        "threshold" -> "#{params["key"]} reached #{params["threshold"]}% of its limit"
        "blocked" -> "#{params["key"]} reached its limit"
        "reminder" -> "A temporary #{params["key"]} override expires soon"
        "expired" -> "A temporary #{params["key"]} override expired"
        "orphan" -> "A profile was removed from configuration"
        _ -> "Account profile changed"
      end

    path = if scope.account, do: "/dashboard/accounts/#{scope.account.slug}/profile"
    %{title: title, body: nil, path: path}
  end
end
