defmodule GoodBase.Support.Identity do
  @moduledoc """
  Merges anonymous support sessions and tickets into a user's account when they
  log in, by attaching to `[:goodbase_web, :user_auth, :logged_in]`.
  """
  use GenServer
  import Ecto.Query
  require Logger

  alias GoodBase.Accounts.User
  alias GoodBase.Repo
  alias GoodBase.Support.{Session, Ticket, VisitorToken}

  @handler_id "goodbase-support-login-merge"

  @doc false
  def start_link(_), do: GenServer.start_link(__MODULE__, [], name: __MODULE__)

  @impl true
  def init(_) do
    Process.flag(:trap_exit, true)
    register_debug_log()
    :ok = attach()
    {:ok, nil}
  end

  @impl true
  def terminate(_, _), do: detach()

  defp register_debug_log do
    GoodBase.DebugLog.register(
      capture: [
        [:goodbase_support, :session, :created],
        [:goodbase_support, :message, :created],
        [:goodbase_support, :ticket, :created],
        [:goodbase_support, :ticket, :updated],
        [:goodbase_support, :responder, :stop],
        [:goodbase_support, :responder, :exception],
        [:goodbase_support, :rate_limit, :rejected]
      ],
      redact_keys: ["api_key", "visitor_token", "authorization"]
    )
  end

  @doc "Attaches the login-merge telemetry handler (idempotent)."
  @spec attach() :: :ok
  def attach do
    case :telemetry.attach(
           @handler_id,
           [:goodbase_web, :user_auth, :logged_in],
           &__MODULE__.handle_event/4,
           nil
         ) do
      :ok -> :ok
      {:error, :already_exists} -> :ok
    end
  end

  @doc "Detaches the login-merge telemetry handler."
  @spec detach() :: :ok | {:error, :not_found}
  def detach, do: :telemetry.detach(@handler_id)

  @doc false
  def handle_event([:goodbase_web, :user_auth, :logged_in], _measurements, metadata, _config) do
    safely(fn -> merge_from_login_metadata(metadata) end)
  end

  defp merge_from_login_metadata(%{conn: %Plug.Conn{} = conn, user: %User{} = user}) do
    conn = Plug.Conn.fetch_cookies(conn)
    signed = conn.req_cookies[VisitorToken.cookie_name()]

    case VisitorToken.verify(signed) do
      {:ok, token} -> merge_visitor_into_user(token, user)
      :error -> merge_confirmed_email_tickets(user)
    end
  end

  defp merge_from_login_metadata(_), do: :ok

  @doc """
  Attaches anonymous sessions matching `visitor_token` and anonymous tickets
  matching those sessions (or the user's confirmed email) onto `user`.
  """
  @spec merge_visitor_into_user(String.t(), User.t()) ::
          {:ok, %{sessions: non_neg_integer(), tickets: non_neg_integer()}}
  def merge_visitor_into_user(visitor_token, %User{} = user) when is_binary(visitor_token) do
    token_hash = VisitorToken.hash(visitor_token)
    now = DateTime.utc_now()

    Repo.transaction(fn ->
      session_ids =
        Repo.all(
          from s in Session,
            where: s.visitor_token_hash == ^token_hash and is_nil(s.user_id),
            select: s.id
        )

      {sessions_count, _} =
        if session_ids == [] do
          {0, nil}
        else
          Repo.update_all(
            from(s in Session, where: s.id in ^session_ids),
            set: [user_id: user.id, updated_at: now]
          )
        end

      {session_tickets, _} =
        if session_ids == [] do
          {0, nil}
        else
          Repo.update_all(
            from(t in Ticket,
              where: t.session_id in ^session_ids and is_nil(t.requester_user_id)
            ),
            set: [requester_user_id: user.id, updated_at: now]
          )
        end

      {:ok, email_tickets} = merge_confirmed_email_tickets(user)

      %{sessions: sessions_count, tickets: session_tickets + email_tickets}
    end)
  end

  @doc """
  Links anonymous tickets whose `requester_email` matches `user.email`
  (case-insensitive) when `user.confirmed_at` is set.
  """
  @spec merge_confirmed_email_tickets(User.t()) :: {:ok, non_neg_integer()}
  def merge_confirmed_email_tickets(%User{confirmed_at: nil}), do: {:ok, 0}

  def merge_confirmed_email_tickets(%User{id: user_id, email: email}) when is_binary(email) do
    normalized = String.downcase(email)
    now = DateTime.utc_now()

    {count, _} =
      Repo.update_all(
        from(t in Ticket,
          where:
            is_nil(t.requester_user_id) and not is_nil(t.requester_email) and
              fragment("lower(?)", t.requester_email) == ^normalized
        ),
        set: [requester_user_id: user_id, updated_at: now]
      )

    {:ok, count}
  end

  defp safely(fun) do
    fun.()
  rescue
    exception ->
      Logger.warning(
        "GoodBase.Support.Identity login merge failed: #{Exception.message(exception)}"
      )

      :ok
  end
end
