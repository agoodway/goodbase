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

  Options: `:url`, the page the event happened on.
  """
  @spec track(Scope.t(), String.t(), map(), keyword()) :: :ok
  def track(%Scope{} = scope, name, properties \\ %{}, opts \\ []) when is_binary(name) do
    record(scope, [app_workspace_id() | account_workspace_ids(scope)], "custom", %{
      event_name: name,
      properties: properties,
      url: opts[:url]
    })
  end

  @doc """
  Records an event in the account's workspace only: the account's copy of an
  event the browser client already recorded in the app workspace, such as a
  page view. `attrs` takes GoodAnalytics' event attributes: `:url`,
  `:event_name`, `:properties`, `:user_agent` and `:ip_address`.
  """
  @spec track_account_copy(Scope.t(), String.t(), map()) :: :ok
  def track_account_copy(%Scope{} = scope, event_type, attrs),
    do: record(scope, account_workspace_ids(scope), event_type, attrs)

  @max_name_bytes 100
  @max_properties 50

  @doc """
  Checks a custom event's name and properties that came from a browser, with
  the limits GoodAnalytics' beacon applies: a name of 1 to 100 bytes after
  trimming, and at most 50 properties with string keys and string, number,
  boolean or nil values. Others are dropped. Returns `{:ok, name, properties}`,
  or `:error` without a valid name.
  """
  @spec browser_event(term(), term()) :: {:ok, String.t(), map()} | :error
  def browser_event(name, properties) when is_binary(name) do
    case String.trim(name) do
      name when name != "" and byte_size(name) <= @max_name_bytes ->
        {:ok, name, browser_properties(properties)}

      _invalid ->
        :error
    end
  end

  def browser_event(_name, _properties), do: :error

  defp browser_properties(properties) when is_map(properties) do
    properties
    |> Enum.filter(fn {key, value} ->
      is_binary(key) and
        (is_binary(value) or is_number(value) or is_boolean(value) or is_nil(value))
    end)
    |> Enum.take(@max_properties)
    |> Map.new()
  end

  defp browser_properties(_properties), do: %{}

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
