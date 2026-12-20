defmodule GoodBase.Support.Sessions do
  @moduledoc """
  Context operations for live support chat sessions and messages.
  """
  import Ecto.Query

  alias GoodBase.Accounts.{Account, Scope, User}
  alias GoodBase.Audit
  alias GoodBase.Authorization
  alias GoodBase.Repo

  alias GoodBase.Support.{
    Lifecycle,
    Message,
    PubSub,
    RateLimit,
    ReportedContext,
    ResponderRunner,
    Session,
    VisitorContext,
    VisitorToken
  }

  @type anon_caller :: %{
          required(:visitor_token) => String.t(),
          optional(:ip) => String.t() | nil,
          optional(:cookies) => map(),
          optional(:start_path) => String.t() | nil
        }

  @type customer_caller :: Scope.t() | anon_caller()

  ## Customer operations

  @doc """
  Finds the caller's active (non-closed) session, or creates a new one.

  Refuses impersonating scopes (`{:error, :impersonating}`). For account-scoped
  authenticated users, checks `support:create` before creating a new session.
  For anonymous visitors, checks per-IP rate limits and optionally enriches
  `visitor_context`.
  """
  @spec get_or_create_session(customer_caller(), keyword()) ::
          {:ok, Session.t()} | {:error, atom() | Ecto.Changeset.t()}
  def get_or_create_session(caller, opts \\ [])

  def get_or_create_session(%Scope{} = scope, opts) do
    if Scope.impersonating?(scope) do
      {:error, :impersonating}
    else
      case find_active_user_session(scope) do
        %Session{} = session ->
          maybe_attach_account(session, scope.account)

        nil ->
          create_user_session(scope, opts)
      end
    end
  end

  def get_or_create_session(%{visitor_token: token} = caller, opts) when is_binary(token) do
    token_hash = VisitorToken.hash(token)

    case find_active_anon_session(token_hash) do
      %Session{} = session -> {:ok, session}
      nil -> create_anon_session(caller, token_hash, opts)
    end
  end

  def get_or_create_session(_caller, _opts), do: {:error, :unauthorized}

  @doc """
  Always creates a fresh open chat session for `caller`, even when an earlier
  open session already exists.

  Refuses impersonating scopes (`{:error, :impersonating}`), enforces
  `support:create` for account-scoped users, and checks per-IP rate limits for
  anonymous visitors.
  """
  @spec start_new_session(customer_caller(), keyword()) ::
          {:ok, Session.t()} | {:error, atom() | Ecto.Changeset.t()}
  def start_new_session(caller, opts \\ [])

  def start_new_session(%Scope{} = scope, opts) do
    if Scope.impersonating?(scope) do
      {:error, :impersonating}
    else
      create_user_session(scope, opts)
    end
  end

  def start_new_session(%{visitor_token: token} = caller, opts) when is_binary(token) do
    create_anon_session(caller, VisitorToken.hash(token), opts)
  end

  def start_new_session(_caller, _opts), do: {:error, :unauthorized}

  @doc "Returns the caller's active (non-closed) session, or `nil` without creating one."
  @spec get_active_session(customer_caller()) :: Session.t() | nil
  def get_active_session(%Scope{user: %User{}} = scope) do
    if Scope.impersonating?(scope), do: nil, else: find_active_user_session(scope)
  end

  def get_active_session(%{visitor_token: token}) when is_binary(token) do
    token |> VisitorToken.hash() |> find_active_anon_session()
  end

  def get_active_session(_caller), do: nil

  @doc "Fetches a session owned by `caller`, or returns `{:error, :not_found}`."
  @spec get_customer_session(customer_caller(), Ecto.UUID.t()) ::
          {:ok, Session.t()} | {:error, :not_found}
  def get_customer_session(%Scope{user: %User{} = user} = scope, session_id) do
    query =
      if scope.account != nil and Authorization.can?(scope, "support:manage") do
        from s in Session,
          where:
            s.id == ^session_id and
              (s.user_id == ^user.id or s.account_id == ^scope.account.id)
      else
        from s in Session, where: s.id == ^session_id and s.user_id == ^user.id
      end

    case Repo.one(query) do
      %Session{} = session -> {:ok, session}
      nil -> {:error, :not_found}
    end
  end

  def get_customer_session(%{visitor_token: token}, session_id) when is_binary(token) do
    token_hash = VisitorToken.hash(token)

    case Repo.one(
           from s in Session,
             where:
               s.id == ^session_id and s.visitor_token_hash == ^token_hash and is_nil(s.user_id)
         ) do
      %Session{} = session -> {:ok, session}
      nil -> {:error, :not_found}
    end
  end

  def get_customer_session(_caller, _session_id), do: {:error, :not_found}

  @doc "Lists sessions belonging to `caller`, newest activity first."
  @spec list_customer_sessions(customer_caller(), keyword()) :: [Session.t()]
  def list_customer_sessions(caller, opts \\ [])

  def list_customer_sessions(%Scope{user: %User{} = user} = scope, opts) do
    limit = Keyword.get(opts, :limit, 25)

    query =
      if scope.account != nil and Authorization.can?(scope, "support:manage") do
        from s in Session,
          where: s.account_id == ^scope.account.id or s.user_id == ^user.id
      else
        from s in Session, where: s.user_id == ^user.id
      end

    query
    |> order_by([s], desc_nulls_last: s.last_message_at, desc: s.inserted_at)
    |> limit(^limit)
    |> Repo.all()
  end

  def list_customer_sessions(%{visitor_token: token}, opts) when is_binary(token) do
    token_hash = VisitorToken.hash(token)
    limit = Keyword.get(opts, :limit, 10)

    from(s in Session,
      where: s.visitor_token_hash == ^token_hash and is_nil(s.user_id),
      order_by: [desc_nulls_last: s.last_message_at, desc: s.inserted_at],
      limit: ^limit
    )
    |> Repo.all()
  end

  def list_customer_sessions(_caller, _opts), do: []

  @doc "Lists only `:public` messages for a session, oldest first."
  @spec list_public_messages(Ecto.UUID.t()) :: [Message.t()]
  def list_public_messages(session_id) do
    from(m in Message,
      where: m.session_id == ^session_id and m.visibility == :public,
      order_by: [asc: m.inserted_at]
    )
    |> Repo.all()
  end

  @doc """
  Appends a customer message to `session_id`, reopening a closed session if
  needed, setting `status: :waiting_on_support`, and broadcasting on PubSub.
  """
  @spec send_customer_message(customer_caller(), Ecto.UUID.t(), map()) ::
          {:ok, Message.t(), Session.t()} | {:error, atom() | Ecto.Changeset.t()}
  def send_customer_message(%Scope{} = scope, session_id, attrs) when is_map(attrs) do
    cond do
      Scope.impersonating?(scope) -> {:error, :impersonating}
      scope.account != nil -> send_account_customer_message(scope, session_id, attrs)
      true -> send_user_customer_message(scope, session_id, attrs)
    end
  end

  def send_customer_message(%{visitor_token: token} = caller, session_id, attrs)
      when is_binary(token) and is_map(attrs) do
    token_hash = VisitorToken.hash(token)

    with :ok <- RateLimit.check(:anonymous_message, Map.get(caller, :ip), token_hash) do
      send_user_customer_message(caller, session_id, attrs)
    end
  end

  def send_customer_message(_caller, _session_id, _attrs), do: {:error, :unauthorized}

  defp send_account_customer_message(scope, session_id, attrs) do
    scope
    |> Authorization.permission_transaction("support:create", fn _resolved ->
      send_customer_message_in_tx(scope, session_id, attrs)
    end)
    |> finalize_customer_message()
  end

  defp send_user_customer_message(caller, session_id, attrs) do
    Repo.transaction(fn ->
      case send_customer_message_in_tx(caller, session_id, attrs) do
        {:ok, payload} -> payload
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
    |> finalize_customer_message()
  end

  defp send_customer_message_in_tx(caller, session_id, attrs) do
    case do_send_customer_message(caller, session_id, attrs) do
      {:ok, message, session} -> {:ok, {message, session}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp finalize_customer_message({:ok, {message, session}}) do
    after_customer_message(session, message)
    {:ok, message, session}
  end

  defp finalize_customer_message({:error, reason}), do: {:error, reason}

  @doc "Updates `visitor_email` (and optional `visitor_name`) on a customer's session."
  @spec capture_visitor_email(customer_caller(), Ecto.UUID.t(), map()) ::
          {:ok, Session.t()} | {:error, atom() | Ecto.Changeset.t()}
  def capture_visitor_email(%Scope{} = scope, session_id, attrs) when is_map(attrs) do
    if Scope.impersonating?(scope),
      do: {:error, :impersonating},
      else: do_capture_visitor_email(scope, session_id, attrs)
  end

  def capture_visitor_email(caller, session_id, attrs) when is_map(attrs) do
    do_capture_visitor_email(caller, session_id, attrs)
  end

  defp do_capture_visitor_email(caller, session_id, attrs) do
    with {:ok, session} <- get_customer_session(caller, session_id),
         {:ok, updated} <- update_visitor_contact(session, attrs) do
      PubSub.broadcast_session(updated)
      {:ok, updated}
    end
  end

  defp update_visitor_contact(session, attrs) do
    email =
      normalize_string(fetch_any(attrs, [:email, "email", :visitor_email, "visitor_email"]))

    name =
      normalize_string(fetch_any(attrs, [:name, "name", :visitor_name, "visitor_name"]))

    changes =
      %{visitor_email: email}
      |> maybe_put_field(:visitor_name, name)

    session
    |> Session.transition_changeset(changes)
    |> Ecto.Changeset.validate_required([:visitor_email])
    |> Repo.update()
  end

  defp fetch_any(map, keys), do: Enum.find_value(keys, &Map.get(map, &1))

  defp maybe_put_field(map, _key, nil), do: map
  defp maybe_put_field(map, key, value), do: Map.put(map, key, value)

  ## Admin operations

  @doc "Lists support sessions for superadmins with optional filters."
  @spec list_admin_sessions(Scope.t(), keyword()) ::
          {:ok, [Session.t()]} | {:error, :unauthorized}
  def list_admin_sessions(scope, opts \\ []) do
    if Scope.superadmin?(scope) do
      limit = Keyword.get(opts, :limit, 50)

      sessions =
        Session
        |> apply_session_filters(opts)
        |> order_by([s], desc_nulls_last: s.last_message_at, desc: s.inserted_at)
        |> limit(^limit)
        |> preload([:user, :account, :assigned_admin])
        |> Repo.all()

      {:ok, sessions}
    else
      {:error, :unauthorized}
    end
  end

  @doc "Fetches a session with preloaded associations for superadmins."
  @spec get_admin_session(Scope.t(), Ecto.UUID.t()) ::
          {:ok, Session.t()} | {:error, :unauthorized | :not_found}
  def get_admin_session(scope, session_id) do
    if Scope.superadmin?(scope) do
      case Session
           |> preload([:user, :account, :assigned_admin, :tickets])
           |> Repo.get(session_id) do
        %Session{} = session -> {:ok, session}
        nil -> {:error, :not_found}
      end
    else
      {:error, :unauthorized}
    end
  end

  @doc "Lists all messages (`:public` and `:internal`) for a session, for superadmins."
  @spec list_admin_messages(Scope.t(), Ecto.UUID.t()) ::
          {:ok, [Message.t()]} | {:error, :unauthorized}
  def list_admin_messages(scope, session_id) do
    if Scope.superadmin?(scope) do
      messages =
        from(m in Message,
          where: m.session_id == ^session_id,
          order_by: [asc: m.inserted_at],
          preload: [:sender_user]
        )
        |> Repo.all()

      {:ok, messages}
    else
      {:error, :unauthorized}
    end
  end

  @doc """
  Sends an admin reply (`visibility: :public`) or internal note
  (`visibility: :internal`) into a chat session.

  A `:public` admin reply automatically switches `responder_mode` to `:human`
  so an active bot stops replying immediately.
  """
  @spec send_admin_message(Scope.t(), Ecto.UUID.t(), map(), keyword()) ::
          {:ok, Message.t(), Session.t()} | {:error, atom() | Ecto.Changeset.t()}
  def send_admin_message(scope, session_id, attrs, opts \\ [])

  def send_admin_message(%Scope{} = scope, session_id, attrs, opts) when is_map(attrs) do
    if Scope.superadmin?(scope) do
      visibility = Keyword.get(opts, :visibility, :public)
      do_send_admin_message(scope, session_id, attrs, visibility)
    else
      {:error, :unauthorized}
    end
  end

  def send_admin_message(_scope, _session_id, _attrs, _opts), do: {:error, :unauthorized}

  defp do_send_admin_message(scope, session_id, attrs, visibility) do
    result =
      Repo.transaction(fn ->
        session = Repo.get(Session, session_id) || Repo.rollback(:not_found)
        insert_admin_message_in_tx!(scope, session, attrs, visibility)
      end)

    case result do
      {:ok, {message, session}} ->
        after_admin_message(session, message, visibility)
        {:ok, message, session}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp insert_admin_message_in_tx!(scope, session, attrs, visibility) do
    attachments =
      ReportedContext.normalize_attachments(attrs[:attachments] || attrs["attachments"])

    base_meta = extract_metadata_map(attrs)

    metadata =
      if attachments == [],
        do: base_meta,
        else: Map.put(base_meta, "attachments", attachments)

    raw_body = attrs[:body] || attrs["body"]

    body =
      case normalize_string(raw_body) do
        nil when attachments != [] -> ReportedContext.attachment_fallback_body(attachments)
        _ -> raw_body
      end

    msg_attrs = %{
      session_id: session.id,
      sender_type: :admin,
      sender_user_id: scope.user.id,
      sender_label: scope.user.email,
      visibility: visibility,
      body: body,
      metadata: metadata
    }

    case %Message{} |> Message.create_changeset(msg_attrs) |> Repo.insert() do
      {:ok, message} ->
        updated = maybe_update_session_for_admin_reply!(scope, session, message, visibility)
        {message, updated}

      {:error, changeset} ->
        Repo.rollback(changeset)
    end
  end

  defp extract_metadata_map(attrs) do
    case attrs[:metadata] || attrs["metadata"] do
      m when is_map(m) -> m
      _ -> %{}
    end
  end

  defp after_admin_message(session, message, visibility) do
    PubSub.broadcast_message(message)
    if visibility == :public, do: PubSub.broadcast_session(session)

    :telemetry.execute(
      [:goodbase_support, :message, :created],
      %{count: 1},
      %{
        session_id: session.id,
        account_id: session.account_id,
        sender_type: :admin,
        visibility: visibility
      }
    )
  end

  @doc "Switches a session from `:bot` to `:human` and assigns it to the admin."
  @spec take_over_session(Scope.t(), Ecto.UUID.t()) ::
          {:ok, Session.t()} | {:error, atom() | Ecto.Changeset.t()}
  def take_over_session(%Scope{} = scope, session_id) do
    if Scope.superadmin?(scope) do
      transition_admin_session(scope, session_id, "support_session.taken_over", fn session ->
        %{
          responder_mode: :human,
          assigned_admin_id: scope.user.id,
          status: reopen_if_closed(session)
        }
      end)
    else
      {:error, :unauthorized}
    end
  end

  def take_over_session(_scope, _session_id), do: {:error, :unauthorized}

  @doc "Hands a session back to `:bot` responder mode."
  @spec hand_back_to_bot(Scope.t(), Ecto.UUID.t()) ::
          {:ok, Session.t()} | {:error, atom() | Ecto.Changeset.t()}
  def hand_back_to_bot(%Scope{} = scope, session_id) do
    if Scope.superadmin?(scope) do
      transition_admin_session(scope, session_id, "support_session.handed_to_bot", fn _session ->
        %{responder_mode: :bot}
      end)
    else
      {:error, :unauthorized}
    end
  end

  def hand_back_to_bot(_scope, _session_id), do: {:error, :unauthorized}

  @doc "Closes a support session."
  @spec close_session(Scope.t(), Ecto.UUID.t()) ::
          {:ok, Session.t()} | {:error, atom() | Ecto.Changeset.t()}
  def close_session(%Scope{} = scope, session_id) do
    if Scope.superadmin?(scope) do
      transition_admin_session(scope, session_id, "support_session.closed", fn _session ->
        %{status: :closed}
      end)
    else
      {:error, :unauthorized}
    end
  end

  def close_session(_scope, _session_id), do: {:error, :unauthorized}

  @doc "Reopens a closed support session."
  @spec reopen_session(Scope.t(), Ecto.UUID.t()) ::
          {:ok, Session.t()} | {:error, atom() | Ecto.Changeset.t()}
  def reopen_session(%Scope{} = scope, session_id) do
    if Scope.superadmin?(scope) do
      transition_admin_session(scope, session_id, "support_session.reopened", fn _session ->
        %{status: :open}
      end)
    else
      {:error, :unauthorized}
    end
  end

  def reopen_session(_scope, _session_id), do: {:error, :unauthorized}

  @doc """
  Inserts a `:system` message into a session inside an existing transaction
  (such as a ticket creation card or bot handoff marker).
  """
  @spec insert_system_message!(Ecto.UUID.t(), String.t(), map(), Message.visibility()) ::
          Message.t()
  def insert_system_message!(session_id, body, metadata \\ %{}, visibility \\ :public) do
    %Message{}
    |> Message.create_changeset(%{
      session_id: session_id,
      sender_type: :system,
      visibility: visibility,
      body: body,
      metadata: metadata
    })
    |> Repo.insert!()
  end

  ## Private helpers

  defp find_active_user_session(%Scope{user: %User{id: user_id}, account: %Account{id: acc_id}}) do
    Repo.one(
      from s in Session,
        where:
          s.user_id == ^user_id and s.status != :closed and
            (s.account_id == ^acc_id or is_nil(s.account_id)),
        order_by: [desc_nulls_last: s.last_message_at, desc: s.inserted_at],
        limit: 1
    )
  end

  defp find_active_user_session(%Scope{user: %User{id: user_id}}) do
    Repo.one(
      from s in Session,
        where: s.user_id == ^user_id and s.status != :closed,
        order_by: [desc_nulls_last: s.last_message_at, desc: s.inserted_at],
        limit: 1
    )
  end

  defp find_active_anon_session(token_hash) do
    Repo.one(
      from s in Session,
        where: s.visitor_token_hash == ^token_hash and is_nil(s.user_id) and s.status != :closed,
        order_by: [desc_nulls_last: s.last_message_at, desc: s.inserted_at],
        limit: 1
    )
  end

  defp maybe_attach_account(
         %Session{account_id: nil, user_id: user_id} = session,
         %Account{id: account_id} = account
       ) do
    roles = ReportedContext.resolve_account_roles(user_id, account)

    updated_ctx =
      if roles == [] do
        session.visitor_context || %{}
      else
        Map.put(session.visitor_context || %{}, "account_roles", roles)
      end

    case session
         |> Session.transition_changeset(%{
           account_id: account_id,
           visitor_context: updated_ctx
         })
         |> Repo.update() do
      {:ok, updated} -> {:ok, updated}
      {:error, _} -> {:ok, session}
    end
  end

  defp maybe_attach_account(session, _account), do: {:ok, session}

  defp create_user_session(%Scope{account: %Account{}} = scope, opts) do
    case Authorization.permission_transaction(scope, "support:create", fn _resolved ->
           insert_user_session(scope, opts)
         end) do
      {:ok, session} ->
        after_session_created(session)
        {:ok, session}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp create_user_session(%Scope{} = scope, opts) do
    case insert_user_session(scope, opts) do
      {:ok, session} ->
        after_session_created(session)
        {:ok, session}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp insert_user_session(%Scope{user: user, account: account} = scope, opts) do
    {ga_id, context} =
      build_visitor_context(Keyword.get(opts, :cookies, %{}), user, account, opts)

    %Session{}
    |> Session.create_changeset(%{
      user_id: user.id,
      account_id: account && account.id,
      visitor_email: user.email,
      ga_visitor_id: ga_id,
      visitor_context: context,
      status: :open,
      responder_mode: default_responder_mode(scope),
      last_message_at: DateTime.utc_now()
    })
    |> Lifecycle.insert()
  end

  defp create_anon_session(caller, token_hash, opts) do
    with :ok <- RateLimit.check(:anonymous_session, Map.get(caller, :ip), token_hash) do
      cookies = Map.get(caller, :cookies) || Keyword.get(opts, :cookies, %{})
      opts = Keyword.put_new(opts, :start_path, Map.get(caller, :start_path))
      {ga_id, context} = build_visitor_context(cookies, nil, nil, opts)

      %Session{}
      |> Session.create_changeset(%{
        visitor_token_hash: token_hash,
        visitor_name: VisitorToken.display_label(token_hash),
        ga_visitor_id: ga_id,
        visitor_context: context,
        status: :open,
        responder_mode: default_responder_mode(:anonymous),
        last_message_at: DateTime.utc_now()
      })
      |> Repo.insert()
      |> announce_session()
    end
  end

  # A caller's transaction may still roll back, so tell others after it commits.
  defp announce_session({:ok, session}) do
    Repo.after_commit(fn -> after_session_created(session) end)
    {:ok, session}
  end

  defp announce_session({:error, changeset}), do: {:error, changeset}

  defp after_session_created(session) do
    PubSub.broadcast_session(session)

    :telemetry.execute(
      [:goodbase_support, :session, :created],
      %{count: 1},
      %{
        session_id: session.id,
        account_id: session.account_id,
        anonymous: is_nil(session.user_id),
        responder_mode: session.responder_mode
      }
    )

    Lifecycle.track(session)
  end

  defp do_send_customer_message(caller, session_id, attrs) do
    with {:ok, session} <- get_customer_session(caller, session_id) do
      external_id = normalize_string(attrs[:external_id] || attrs["external_id"])

      case existing_message_by_external_id(session.id, external_id) do
        %Message{} = existing -> {:ok, existing, session}
        nil -> insert_customer_message(caller, session, attrs, external_id)
      end
    end
  end

  defp insert_customer_message(caller, session, attrs, external_id) do
    now = DateTime.utc_now()
    {sender_user_id, sender_label} = customer_sender_fields(caller, session)
    {caller_user, caller_account} = caller_identity(caller, session)

    {updated_visitor_context, message_metadata} =
      ReportedContext.merge_message_context(
        session.visitor_context,
        attrs,
        caller_user,
        caller_account
      )

    raw_body = attrs[:body] || attrs["body"]
    attachments = Map.get(message_metadata, "attachments", [])

    body =
      case normalize_string(raw_body) do
        nil when attachments != [] -> ReportedContext.attachment_fallback_body(attachments)
        _ -> raw_body
      end

    msg_attrs = %{
      session_id: session.id,
      sender_type: :customer,
      sender_user_id: sender_user_id,
      sender_label: sender_label,
      visibility: :public,
      body: body,
      external_id: external_id,
      metadata: message_metadata
    }

    session_changes =
      %{
        status: :waiting_on_support,
        last_message_at: now,
        last_customer_message_at: now,
        visitor_context: updated_visitor_context
      }
      |> maybe_put_account_id(session, caller_account)

    with {:ok, message} <- %Message{} |> Message.create_changeset(msg_attrs) |> Repo.insert() do
      {:ok, updated_session} =
        session
        |> Session.transition_changeset(session_changes)
        |> Repo.update()

      {:ok, message, updated_session}
    end
  end

  defp caller_identity(%Scope{user: user, account: account}, session) do
    {user, account || session.account_id}
  end

  defp caller_identity(_caller, session), do: {session.user_id, session.account_id}

  defp maybe_put_account_id(changes, %Session{account_id: nil}, %Account{id: id}),
    do: Map.put(changes, :account_id, id)

  defp maybe_put_account_id(changes, _session, _account), do: changes

  defp existing_message_by_external_id(_session_id, nil), do: nil

  defp existing_message_by_external_id(session_id, external_id) do
    Repo.get_by(Message, session_id: session_id, external_id: external_id)
  end

  defp customer_sender_fields(%Scope{user: %User{id: id, email: email}}, _session),
    do: {id, email}

  defp customer_sender_fields(_caller, %Session{visitor_name: name, visitor_email: email}),
    do: {nil, name || email || "Visitor"}

  defp after_customer_message(session, message) do
    PubSub.broadcast_message(message)
    PubSub.broadcast_session(session)

    :telemetry.execute(
      [:goodbase_support, :message, :created],
      %{count: 1},
      %{
        session_id: session.id,
        account_id: session.account_id,
        sender_type: :customer,
        visibility: :public
      }
    )

    ResponderRunner.maybe_respond(session, message)
    :ok
  end

  defp maybe_update_session_for_admin_reply!(_scope, session, _message, :internal), do: session

  defp maybe_update_session_for_admin_reply!(scope, session, _message, :public) do
    now = DateTime.utc_now()
    was_bot = session.responder_mode == :bot

    {:ok, updated} =
      session
      |> Session.transition_changeset(%{
        status: :waiting_on_customer,
        responder_mode: :human,
        assigned_admin_id: session.assigned_admin_id || scope.user.id,
        last_message_at: now,
        last_support_message_at: now
      })
      |> Repo.update()

    if was_bot do
      :ok =
        Audit.log(scope, "support_session.taken_over", {"support_session", session.id},
          metadata: %{"via" => "admin_reply"}
        )
    end

    updated
  end

  defp transition_admin_session(scope, session_id, audit_action, changes_fun) do
    result =
      Repo.transaction(fn ->
        session = Repo.get(Session, session_id) || Repo.rollback(:not_found)
        apply_admin_session_transition!(scope, session, audit_action, changes_fun)
      end)

    case result do
      {:ok, updated} ->
        PubSub.broadcast_session(updated)
        {:ok, updated}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp apply_admin_session_transition!(scope, session, audit_action, changes_fun) do
    case session |> Session.transition_changeset(changes_fun.(session)) |> Repo.update() do
      {:ok, updated} ->
        :ok = Audit.log(scope, audit_action, {"support_session", updated.id})
        updated

      {:error, changeset} ->
        Repo.rollback(changeset)
    end
  end

  defp reopen_if_closed(%Session{status: :closed}), do: :open
  defp reopen_if_closed(%Session{status: status}), do: status

  defp build_visitor_context(cookies, user, account, opts) do
    base = ReportedContext.build_session_context(user, account, opts)

    case VisitorContext.fetch(%{cookies: cookies || %{}, user: user, account: account}) do
      {:ok, %{context: extra} = result} ->
        {Map.get(result, :ga_visitor_id), Map.merge(extra, base)}

      :skip ->
        {nil, base}
    end
  end

  defp default_responder_mode(:anonymous) do
    if bot_enabled?() and Application.get_env(:goodbase_support, :allow_anonymous_bot, true),
      do: :bot,
      else: :human
  end

  defp default_responder_mode(%Scope{} = scope) do
    if bot_enabled?() and feature_flag_allows_bot?(scope),
      do: :bot,
      else: :human
  end

  defp bot_enabled? do
    Application.get_env(:goodbase_support, :bot_enabled, false) == true and
      responder_configured?()
  end

  defp responder_configured? do
    case Application.get_env(:goodbase_support, :responder, []) do
      opts when is_list(opts) ->
        mod = Keyword.get(opts, :module)
        is_atom(mod) and not is_nil(mod) and Code.ensure_loaded?(mod)

      _ ->
        false
    end
  end

  defp feature_flag_allows_bot?(scope) do
    case Application.get_env(:goodbase_support, :bot_feature_flag) do
      nil -> true
      flag when is_atom(flag) -> GoodBase.FeatureFlags.enabled?(flag, scope)
    end
  end

  defp apply_session_filters(query, opts) do
    Enum.reduce(opts, query, fn
      {:status, status}, q when is_atom(status) ->
        where(q, [s], s.status == ^status)

      {:responder_mode, mode}, q when is_atom(mode) ->
        where(q, [s], s.responder_mode == ^mode)

      {:assigned_admin_id, admin_id}, q when is_binary(admin_id) ->
        where(q, [s], s.assigned_admin_id == ^admin_id)

      {:account_id, account_id}, q when is_binary(account_id) ->
        where(q, [s], s.account_id == ^account_id)

      {:search, term}, q when is_binary(term) and term != "" ->
        pattern = "%#{term}%"

        where(
          q,
          [s],
          ilike(s.short_code, ^pattern) or ilike(s.visitor_email, ^pattern) or
            ilike(s.visitor_name, ^pattern)
        )

      _, q ->
        q
    end)
  end

  defp normalize_string(nil), do: nil

  defp normalize_string(str) when is_binary(str) do
    case String.trim(str) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp normalize_string(_), do: nil
end
