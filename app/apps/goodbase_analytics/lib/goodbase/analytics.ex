defmodule GoodBase.Analytics do
  @moduledoc """
  Analytics for the whole app and for each account, on
  [GoodAnalytics](https://github.com/agoodway/goodanalytics).

  GoodAnalytics keeps every visitor, event and session in a workspace, a
  UUID. All traffic on the app's own pages goes into the app workspace,
  `app_workspace_id/0`. An account's workspace ID is the account's ID, and it
  holds a second copy of what the account's members do on its pages, so an
  account sees its own activity and the app workspace still sees everything.

  Nothing is recorded for a session that impersonates a user: support work is
  not the user's activity.
  """

  alias GoodBase.Accounts.Scope

  require Logger

  @doc "The workspace that holds all traffic on the app's pages."
  @spec app_workspace_id() :: Ecto.UUID.t()
  def app_workspace_id, do: GoodAnalytics.default_workspace_id()

  @doc """
  Records a custom event named `name` for the scope's user, with `properties`,
  in the app workspace and, when the scope has an account, in the account's
  workspace. Call it from server code, such as a context function after a
  write:

      GoodBase.Analytics.track(scope, "report_exported", %{"format" => "csv"})
  """
  @spec track(Scope.t(), String.t(), map()) :: :ok
  def track(%Scope{} = scope, name, properties \\ %{}) when is_binary(name) do
    record(scope, [app_workspace_id() | account_workspace_ids(scope)], "custom", %{
      event_name: name,
      properties: properties
    })
  end

  @doc """
  Records a page view on an account page in the account's workspace. The
  browser client records the same view in the app workspace, so this writes
  only the account's copy. `attrs` takes `:url`, `:user_agent` and
  `:ip_address`.
  """
  @spec track_account_page_view(Scope.t(), map()) :: :ok
  def track_account_page_view(%Scope{} = scope, attrs),
    do: record(scope, account_workspace_ids(scope), "pageview", attrs)

  defp account_workspace_ids(%Scope{account: %{id: id}}), do: [id]
  defp account_workspace_ids(_scope), do: []

  # A failure is logged and never fails the caller: analytics must not break
  # a page or a write.
  defp record(%Scope{user: user} = scope, workspace_ids, event_type, attrs) do
    if user && !Scope.impersonating?(scope) do
      Enum.each(workspace_ids, &record_one(&1, user, event_type, attrs))
    end

    :ok
  end

  # The visitor is the user's own record in the workspace, found and created
  # by the user's ID.
  defp record_one(workspace_id, user, event_type, attrs) do
    person = %{person_external_id: user.id}

    with {:ok, visitor} <- GoodAnalytics.resolve_visitor(person, workspace_id: workspace_id),
         {:ok, visitor} <- identified(visitor, person),
         {:ok, _event} <- GoodAnalytics.track(visitor, event_type, attrs) do
      :ok
    else
      error -> Logger.warning("Analytics could not record #{event_type}: #{inspect(error)}")
    end
  rescue
    error ->
      Logger.warning("Analytics could not record #{event_type}: #{Exception.message(error)}")
  end

  defp identified(%{person_external_id: nil} = visitor, person),
    do: GoodAnalytics.identify(visitor, person)

  defp identified(visitor, _person), do: {:ok, visitor}
end
