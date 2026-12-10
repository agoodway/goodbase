defmodule GoodBase.Analytics do
  @moduledoc """
  Analytics for the whole app and for each account, on
  [GoodAnalytics](https://github.com/agoodway/goodanalytics).

  GoodAnalytics keeps every visitor, event and session in a workspace, a
  UUID. All traffic on the app's own pages goes into the app workspace,
  `app_workspace_id/0`. An account's workspace ID is the account's ID.
  """

  @doc "The workspace that holds all traffic on the app's pages."
  @spec app_workspace_id() :: Ecto.UUID.t()
  def app_workspace_id, do: GoodAnalytics.default_workspace_id()
end
