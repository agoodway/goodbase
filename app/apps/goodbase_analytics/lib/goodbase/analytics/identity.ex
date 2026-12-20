defmodule GoodBase.Analytics.Identity do
  @moduledoc """
  Connects the app workspace's visitors to users.

  It handles two telemetry events. On `[:goodbase, :accounts, :user_registered]`
  it records a `lead` for the new user's visitor: the sign-up. On
  `[:goodbase_web, :user_auth, :logged_in]` it finds the visitor the
  browser's tracking cookies name and identifies it as the user. GoodAnalytics
  merges that visitor with the user's earlier one, so the page views before
  sign-up, and the source that brought the visitor, join the user's record.

  A sign-up runs in a LiveView, without the browser's cookies, so its visitor
  joins the browsing history at the user's first log-in. A failure is logged
  and never fails the sign-up or the log-in.
  """

  require Logger

  @registered [:goodbase, :accounts, :user_registered]
  @logged_in [:goodbase_web, :user_auth, :logged_in]

  @doc "Whether visitor identification is enabled on this node."
  @spec enabled?() :: boolean()
  def enabled?, do: Application.get_env(:goodbase_analytics, __MODULE__, [])[:enabled] != false

  @doc "Attaches the handlers. Called when the app starts."
  @spec attach() :: :ok | {:error, :already_exists}
  def attach do
    :telemetry.attach_many(__MODULE__, [@registered, @logged_in], &__MODULE__.handle_event/4, nil)
  end

  @doc false
  def handle_event(@registered, _measurements, %{user: user}, _config),
    do: safely(fn -> signed_up(user) end)

  def handle_event(@logged_in, _measurements, %{conn: conn, user: user}, _config),
    do: safely(fn -> logged_in(conn, user) end)

  defp signed_up(user) do
    with {:ok, visitor} <- identify(%{}, user) do
      GoodAnalytics.track(visitor, "lead", %{event_name: "sign_up"})
    end
  end

  defp logged_in(conn, user) do
    %{cookies: cookies} = Plug.Conn.fetch_cookies(conn)
    identify(%{ga_id: cookies["_ga_good"], anonymous_id: cookies["_ga_anon"]}, user)
  end

  defp identify(signals, user) do
    person = %{person_external_id: user.id, person_email: user.email}

    with {:ok, visitor} <-
           GoodAnalytics.resolve_visitor(Map.merge(signals, person),
             workspace_id: GoodBase.Analytics.app_workspace_id()
           ) do
      GoodAnalytics.identify(visitor, person)
    end
  end

  defp safely(fun) do
    case fun.() do
      {:error, reason} ->
        Logger.warning("Analytics could not identify a user: #{inspect(reason)}")

      _ok ->
        :ok
    end
  rescue
    error -> Logger.warning("Analytics could not identify a user: #{Exception.message(error)}")
  end
end
