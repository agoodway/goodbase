defmodule GoodBase.Support.Tickets do
  @moduledoc """
  Context operations for support tickets and append-only ticket timeline entries.
  """
  import Ecto.Query

  alias GoodBase.Accounts.{Account, Scope, User}
  alias GoodBase.Audit
  alias GoodBase.Authorization
  alias GoodBase.Repo

  alias GoodBase.Support.{
    Emails,
    Lifecycle,
    Message,
    PubSub,
    ReportedContext,
    Session,
    Sessions,
    Ticket,
    TicketEntry
  }

  ## Creation

  @doc "Creates a standalone support ticket from `/admin/support` (superadmins only)."
  @spec create_ticket_from_admin(Scope.t(), map()) ::
          {:ok, Ticket.t()} | {:error, atom() | Ecto.Changeset.t()}
  def create_ticket_from_admin(%Scope{} = scope, attrs) when is_map(attrs) do
    if Scope.superadmin?(scope) do
      do_create_ticket_from_admin(scope, attrs)
    else
      {:error, :unauthorized}
    end
  end

  def create_ticket_from_admin(_scope, _attrs), do: {:error, :unauthorized}

  defp do_create_ticket_from_admin(scope, attrs) do
    ticket_attrs = build_admin_ticket_attrs(scope, normalize_keys(attrs))

    result =
      Repo.transaction(fn ->
        insert_ticket_with_audit!(scope, ticket_attrs, "admin")
      end)

    case result do
      {:ok, ticket} ->
        after_ticket_created(ticket)
        {:ok, ticket}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp build_admin_ticket_attrs(scope, attrs) do
    requester_user = maybe_load_user(attrs[:requester_user_id])
    attachments = ReportedContext.normalize_attachments(attrs[:attachments])

    reported_context =
      if attachments == [] do
        %{}
      else
        %{"submission_source" => "admin", "attachments" => attachments}
      end

    %{
      subject: attrs[:subject],
      description: attrs[:description],
      status: attrs[:status] || :open,
      priority: attrs[:priority] || :normal,
      source: :admin,
      account_id: attrs[:account_id],
      requester_user_id: requester_user && requester_user.id,
      requester_email: attrs[:requester_email] || (requester_user && requester_user.email),
      requester_name: attrs[:requester_name],
      reported_context: reported_context,
      assigned_admin_id: attrs[:assigned_admin_id],
      created_by_user_id: scope.user.id,
      session_id: nil
    }
  end

  defp insert_ticket_with_audit!(scope, ticket_attrs, source_label) do
    case %Ticket{} |> Ticket.create_changeset(ticket_attrs) |> Lifecycle.insert() do
      {:ok, ticket} ->
        :ok =
          Audit.log(scope, "support_ticket.created", {"support_ticket", ticket.id},
            metadata: %{"number" => ticket.number, "source" => source_label}
          )

        ticket

      {:error, changeset} ->
        Repo.rollback(changeset)
    end
  end

  @doc "Creates a support ticket from an account member's dashboard page."
  @spec create_ticket_from_dashboard(Scope.t(), map()) ::
          {:ok, Ticket.t()} | {:error, atom() | Ecto.Changeset.t()}
  def create_ticket_from_dashboard(%Scope{account: %Account{}} = scope, attrs)
      when is_map(attrs) do
    if Scope.impersonating?(scope) do
      {:error, :impersonating}
    else
      do_create_ticket_from_dashboard(scope, normalize_keys(attrs))
    end
  end

  def create_ticket_from_dashboard(_scope, _attrs), do: {:error, :unauthorized}

  defp do_create_ticket_from_dashboard(scope, attrs) do
    ticket_attrs = %{
      subject: attrs[:subject],
      description: attrs[:description],
      status: :open,
      priority: attrs[:priority] || :normal,
      source: :dashboard,
      account_id: scope.account.id,
      requester_user_id: scope.user.id,
      requester_email: scope.user.email,
      reported_context: ReportedContext.build_dashboard_ticket_context(scope, attrs),
      created_by_user_id: scope.user.id,
      session_id: nil
    }

    case Authorization.permission_transaction(scope, "support:create", fn _resolved ->
           insert_dashboard_ticket(scope, ticket_attrs)
         end) do
      {:ok, ticket} ->
        after_ticket_created(ticket)
        {:ok, ticket}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp insert_dashboard_ticket(scope, ticket_attrs) do
    with {:ok, ticket} <- %Ticket{} |> Ticket.create_changeset(ticket_attrs) |> Lifecycle.insert() do
      :ok =
        Audit.log(scope, "support_ticket.created", {"support_ticket", ticket.id},
          metadata: %{"number" => ticket.number, "source" => "dashboard"}
        )

      {:ok, ticket}
    end
  end

  @doc """
  Creates a support ticket linked to `session_id` and appends a `:system`
  ticket card into the chat session.

  `actor` may be:
    * `{:customer, scope_or_anon_caller}`
    * `{:admin, superadmin_scope}`
    * `:bot`
  """
  @spec create_ticket_from_chat(
          {:customer, Sessions.customer_caller()} | {:admin, Scope.t()} | :bot,
          Ecto.UUID.t(),
          map()
        ) :: {:ok, Ticket.t(), Message.t()} | {:error, atom() | Ecto.Changeset.t()}
  def create_ticket_from_chat({:customer, %Scope{} = scope}, session_id, attrs)
      when is_map(attrs) do
    cond do
      Scope.impersonating?(scope) -> {:error, :impersonating}
      scope.account != nil -> create_account_chat_ticket(scope, session_id, attrs)
      true -> create_customer_chat_ticket(scope, session_id, attrs, scope)
    end
  end

  def create_ticket_from_chat({:customer, %{visitor_token: _} = caller}, session_id, attrs)
      when is_map(attrs) do
    create_customer_chat_ticket(caller, session_id, attrs, nil)
  end

  def create_ticket_from_chat({:admin, %Scope{} = scope}, session_id, attrs) when is_map(attrs) do
    if Scope.superadmin?(scope) do
      create_session_ticket_by_id(session_id, attrs, :chat_admin, scope)
    else
      {:error, :unauthorized}
    end
  end

  def create_ticket_from_chat(:bot, session_id, attrs) when is_map(attrs) do
    create_session_ticket_by_id(session_id, attrs, :chat_bot, nil)
  end

  def create_ticket_from_chat(_actor, _session_id, _attrs), do: {:error, :unauthorized}

  defp create_account_chat_ticket(scope, session_id, attrs) do
    case Authorization.permission_transaction(scope, "support:create", fn _resolved ->
           insert_customer_chat_ticket_tuple(scope, session_id, attrs)
         end) do
      {:ok, {ticket, msg, session}} ->
        after_chat_ticket_created(ticket, msg, session)
        {:ok, ticket, msg}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp insert_customer_chat_ticket_tuple(scope, session_id, attrs) do
    with {:ok, session} <- Sessions.get_customer_session(scope, session_id),
         {:ok, ticket, msg, session} <- insert_chat_ticket(session, attrs, :chat_customer, scope) do
      {:ok, {ticket, msg, session}}
    end
  end

  defp create_customer_chat_ticket(caller, session_id, attrs, audit_scope) do
    run_chat_ticket_tx(fn ->
      with {:ok, session} <- Sessions.get_customer_session(caller, session_id) do
        insert_chat_ticket(session, attrs, :chat_customer, audit_scope)
      end
    end)
  end

  defp create_session_ticket_by_id(session_id, attrs, source, audit_scope) do
    run_chat_ticket_tx(fn ->
      case Repo.get(Session, session_id) do
        nil -> {:error, :not_found}
        %Session{} = session -> insert_chat_ticket(session, attrs, source, audit_scope)
      end
    end)
  end

  ## Customer reads and replies

  @doc "Lists tickets for a signed-in account member (`support:view` or `support:manage`)."
  @spec list_customer_tickets(Scope.t(), keyword()) ::
          {:ok, [Ticket.t()]} | {:error, :unauthorized}
  def list_customer_tickets(scope, opts \\ [])

  def list_customer_tickets(
        %Scope{account: %Account{}, user: %User{}} = scope,
        opts
      ) do
    if Authorization.can?(scope, "support:view") do
      limit = Keyword.get(opts, :limit, 50)

      tickets =
        scope
        |> customer_tickets_query()
        |> apply_ticket_filters(opts)
        |> order_by([t], desc: t.inserted_at)
        |> limit(^limit)
        |> preload([:requester_user, :assigned_admin])
        |> Repo.all()

      {:ok, tickets}
    else
      {:error, :unauthorized}
    end
  end

  def list_customer_tickets(_scope, _opts), do: {:error, :unauthorized}

  @doc "Fetches a ticket visible to an account member, or `{:error, :not_found}`."
  @spec get_customer_ticket(Scope.t(), Ecto.UUID.t()) ::
          {:ok, Ticket.t()} | {:error, :not_found | :unauthorized}
  def get_customer_ticket(
        %Scope{account: %Account{}, user: %User{}} = scope,
        ticket_id
      ) do
    if Authorization.can?(scope, "support:view") do
      query = where(customer_tickets_query(scope), [t], t.id == ^ticket_id)

      case query |> preload([:requester_user, :assigned_admin, :account]) |> Repo.one() do
        %Ticket{} = ticket -> {:ok, ticket}
        nil -> {:error, :not_found}
      end
    else
      {:error, :unauthorized}
    end
  end

  def get_customer_ticket(_scope, _ticket_id), do: {:error, :unauthorized}

  defp customer_tickets_query(%Scope{account: %Account{} = account, user: %User{} = user} = scope) do
    if Authorization.can?(scope, "support:manage") do
      from t in Ticket,
        where:
          t.account_id == ^account.id or
            (is_nil(t.account_id) and t.requester_user_id == ^user.id)
    else
      from t in Ticket,
        where:
          (t.account_id == ^account.id or is_nil(t.account_id)) and
            t.requester_user_id == ^user.id
    end
  end

  @doc "Lists tickets linked to a chat session, newest first."
  @spec list_session_tickets(Ecto.UUID.t()) :: [Ticket.t()]
  def list_session_tickets(session_id) do
    from(t in Ticket, where: t.session_id == ^session_id, order_by: [desc: t.inserted_at])
    |> Repo.all()
  end

  @doc "Lists only `:public` timeline entries for a ticket, oldest first."
  @spec list_public_ticket_entries(Ecto.UUID.t()) :: [TicketEntry.t()]
  def list_public_ticket_entries(ticket_id) do
    from(e in TicketEntry,
      where: e.ticket_id == ^ticket_id and e.visibility == :public,
      order_by: [asc: e.inserted_at],
      preload: [:author_user]
    )
    |> Repo.all()
  end

  @doc "Posts a customer reply to an open/non-closed ticket."
  @spec reply_to_ticket_as_customer(Scope.t(), Ecto.UUID.t(), map()) ::
          {:ok, TicketEntry.t(), Ticket.t()} | {:error, atom() | Ecto.Changeset.t()}
  def reply_to_ticket_as_customer(%Scope{account: %Account{}} = scope, ticket_id, attrs)
      when is_map(attrs) do
    if Scope.impersonating?(scope) do
      {:error, :impersonating}
    else
      attrs = normalize_keys(attrs)
      do_reply_to_ticket_as_customer(scope, ticket_id, attrs)
    end
  end

  def reply_to_ticket_as_customer(_scope, _ticket_id, _attrs), do: {:error, :unauthorized}

  defp do_reply_to_ticket_as_customer(scope, ticket_id, attrs) do
    case Authorization.permission_transaction(scope, "support:create", fn _resolved ->
           insert_customer_reply_in_tx(scope, ticket_id, attrs)
         end) do
      {:ok, {entry, ticket}} ->
        PubSub.broadcast_ticket_entry(entry)
        PubSub.broadcast_ticket(ticket)
        {:ok, entry, ticket}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp insert_customer_reply_in_tx(scope, ticket_id, attrs) do
    with {:ok, ticket} <- get_customer_ticket(scope, ticket_id),
         :ok <- ensure_ticket_open(ticket),
         {:ok, entry} <- insert_customer_comment_entry(scope, ticket, attrs) do
      updated_ticket = maybe_reopen_on_customer_reply!(ticket)
      {:ok, {Repo.preload(entry, :author_user), updated_ticket}}
    end
  end

  defp ensure_ticket_open(%Ticket{status: :closed}), do: {:error, :ticket_closed}
  defp ensure_ticket_open(_ticket), do: :ok

  defp insert_customer_comment_entry(scope, ticket, attrs) do
    {body, metadata} = resolve_reply_body_and_metadata(attrs)

    %TicketEntry{}
    |> TicketEntry.create_changeset(%{
      ticket_id: ticket.id,
      kind: :comment,
      visibility: :public,
      author_type: :customer,
      author_user_id: scope.user.id,
      body: body,
      metadata: metadata
    })
    |> Repo.insert()
  end

  ## Admin reads, replies, updates, and stats

  @doc "Lists support tickets for superadmins with optional filters."
  @spec list_admin_tickets(Scope.t(), keyword()) :: {:ok, [Ticket.t()]} | {:error, :unauthorized}
  def list_admin_tickets(scope, opts \\ []) do
    if Scope.superadmin?(scope) do
      limit = Keyword.get(opts, :limit, 50)

      tickets =
        Ticket
        |> apply_ticket_filters(opts)
        |> order_by([t], desc: t.inserted_at)
        |> limit(^limit)
        |> preload([:account, :requester_user, :assigned_admin])
        |> Repo.all()

      {:ok, tickets}
    else
      {:error, :unauthorized}
    end
  end

  @doc "Fetches a ticket with preloaded associations for superadmins."
  @spec get_admin_ticket(Scope.t(), Ecto.UUID.t()) ::
          {:ok, Ticket.t()} | {:error, :unauthorized | :not_found}
  def get_admin_ticket(scope, ticket_id) do
    if Scope.superadmin?(scope) do
      case Ticket
           |> preload([:account, :requester_user, :assigned_admin, :created_by_user, :session])
           |> Repo.get(ticket_id) do
        %Ticket{} = ticket -> {:ok, ticket}
        nil -> {:error, :not_found}
      end
    else
      {:error, :unauthorized}
    end
  end

  @doc "Lists all entries (`:public` and `:internal`) for a ticket, for superadmins."
  @spec list_admin_ticket_entries(Scope.t(), Ecto.UUID.t()) ::
          {:ok, [TicketEntry.t()]} | {:error, :unauthorized}
  def list_admin_ticket_entries(scope, ticket_id) do
    if Scope.superadmin?(scope) do
      entries =
        from(e in TicketEntry,
          where: e.ticket_id == ^ticket_id,
          order_by: [asc: e.inserted_at],
          preload: [:author_user]
        )
        |> Repo.all()

      {:ok, entries}
    else
      {:error, :unauthorized}
    end
  end

  @doc "Posts a public reply or internal note on a ticket as a superadmin."
  @spec reply_to_ticket_as_admin(Scope.t(), Ecto.UUID.t(), map(), keyword()) ::
          {:ok, TicketEntry.t(), Ticket.t()} | {:error, atom() | Ecto.Changeset.t()}
  def reply_to_ticket_as_admin(scope, ticket_id, attrs, opts \\ [])

  def reply_to_ticket_as_admin(%Scope{} = scope, ticket_id, attrs, opts) when is_map(attrs) do
    if Scope.superadmin?(scope) do
      do_reply_to_ticket_as_admin(scope, ticket_id, normalize_keys(attrs), opts)
    else
      {:error, :unauthorized}
    end
  end

  def reply_to_ticket_as_admin(_scope, _ticket_id, _attrs, _opts), do: {:error, :unauthorized}

  defp do_reply_to_ticket_as_admin(scope, ticket_id, attrs, opts) do
    visibility = Keyword.get(opts, :visibility, :public)

    result =
      Repo.transaction(fn ->
        ticket = Repo.get(Ticket, ticket_id) || Repo.rollback(:not_found)
        insert_admin_reply_in_tx!(scope, ticket, attrs, visibility)
      end)

    case result do
      {:ok, {entry, ticket}} ->
        PubSub.broadcast_ticket_entry(entry)
        {:ok, entry, ticket}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp insert_admin_reply_in_tx!(scope, ticket, attrs, visibility) do
    {body, metadata} = resolve_reply_body_and_metadata(attrs)

    entry_attrs = %{
      ticket_id: ticket.id,
      kind: :comment,
      visibility: visibility,
      author_type: :admin,
      author_user_id: scope.user.id,
      body: body,
      metadata: metadata
    }

    case %TicketEntry{} |> TicketEntry.create_changeset(entry_attrs) |> Repo.insert() do
      {:ok, entry} ->
        entry = Repo.preload(entry, :author_user)
        if visibility == :public, do: notify_ticket_reply(ticket, entry, scope)
        {entry, ticket}

      {:error, changeset} ->
        Repo.rollback(changeset)
    end
  end

  defp resolve_reply_body_and_metadata(attrs) do
    attachments = ReportedContext.normalize_attachments(attrs[:attachments])
    raw_body = attrs[:body]

    body =
      if (is_nil(raw_body) or String.trim(to_string(raw_body)) == "") and attachments != [] do
        ReportedContext.attachment_fallback_body(attachments)
      else
        raw_body
      end

    metadata = if attachments == [], do: %{}, else: %{"attachments" => attachments}
    {body, metadata}
  end

  @doc """
  Updates ticket status, priority, assignee, or subject, recording append-only
  timeline entries and audit events.
  """
  @spec update_ticket(Scope.t(), Ecto.UUID.t(), map()) ::
          {:ok, Ticket.t(), [TicketEntry.t()]} | {:error, atom() | Ecto.Changeset.t()}
  def update_ticket(%Scope{} = scope, ticket_id, attrs) when is_map(attrs) do
    if Scope.superadmin?(scope) do
      do_update_ticket(scope, ticket_id, normalize_keys(attrs))
    else
      {:error, :unauthorized}
    end
  end

  def update_ticket(_scope, _ticket_id, _attrs), do: {:error, :unauthorized}

  defp do_update_ticket(scope, ticket_id, attrs) do
    result =
      Repo.transaction(fn ->
        ticket = Repo.get(Ticket, ticket_id) || Repo.rollback(:not_found)
        update_ticket_in_tx!(scope, ticket, attrs)
      end)

    case result do
      {:ok, {updated, entries}} ->
        after_ticket_updated(updated, entries)
        {:ok, updated, entries}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp update_ticket_in_tx!(scope, ticket, attrs) do
    case ticket |> Ticket.transition_changeset(attrs) |> Repo.update() do
      {:ok, updated} ->
        entries = insert_change_entries!(scope, ticket, updated)
        log_ticket_update_audit(scope, ticket, updated)
        maybe_notify_ticket_status_change(ticket, updated, scope)
        {Repo.preload(updated, [:account, :requester_user, :assigned_admin, :session]), entries}

      {:error, changeset} ->
        Repo.rollback(changeset)
    end
  end

  defp after_ticket_updated(updated, entries) do
    Enum.each(entries, &PubSub.broadcast_ticket_entry/1)
    PubSub.broadcast_ticket(updated)

    :telemetry.execute(
      [:goodbase_support, :ticket, :updated],
      %{count: 1},
      %{ticket_id: updated.id, account_id: updated.account_id, status: updated.status}
    )
  end

  @doc "Summary counts for the `/admin/support` stats strip."
  @spec admin_stats(Scope.t()) ::
          {:ok,
           %{
             open_tickets: non_neg_integer(),
             in_progress_tickets: non_neg_integer(),
             urgent_tickets: non_neg_integer(),
             human_chats_waiting: non_neg_integer()
           }}
          | {:error, :unauthorized}
  def admin_stats(scope) do
    if Scope.superadmin?(scope) do
      open_tickets = Repo.aggregate(from(t in Ticket, where: t.status == :open), :count)

      in_progress_tickets =
        Repo.aggregate(from(t in Ticket, where: t.status == :in_progress), :count)

      urgent_tickets =
        Repo.aggregate(
          from(t in Ticket,
            where: t.priority == :urgent and t.status not in [:resolved, :closed]
          ),
          :count
        )

      human_chats_waiting =
        Repo.aggregate(
          from(s in Session,
            where: s.responder_mode == :human and s.status == :waiting_on_support
          ),
          :count
        )

      {:ok,
       %{
         open_tickets: open_tickets,
         in_progress_tickets: in_progress_tickets,
         urgent_tickets: urgent_tickets,
         human_chats_waiting: human_chats_waiting
       }}
    else
      {:error, :unauthorized}
    end
  end

  ## Private helpers

  defp run_chat_ticket_tx(fun) do
    case Repo.transaction(fun) do
      {:ok, {:ok, ticket, msg, session}} ->
        Repo.after_commit(fn -> after_chat_ticket_created(ticket, msg, session) end)
        {:ok, ticket, msg}

      {:ok, {:error, reason}} ->
        {:error, reason}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp insert_chat_ticket(%Session{} = session, attrs, source, audit_scope) do
    attrs = normalize_keys(attrs)
    requester_email = resolve_chat_requester_email(session, attrs)

    if is_nil(session.user_id) and is_nil(requester_email) do
      {:error, :email_required}
    else
      do_insert_chat_ticket(session, attrs, source, requester_email, audit_scope)
    end
  end

  defp resolve_chat_requester_email(session, attrs) do
    normalize_string(attrs[:requester_email]) ||
      session.visitor_email ||
      user_email(session.user_id)
  end

  defp user_email(user_id) do
    case maybe_load_user(user_id) do
      %User{email: email} -> email
      nil -> nil
    end
  end

  defp do_insert_chat_ticket(session, attrs, source, requester_email, audit_scope) do
    effective_account_id =
      (audit_scope && audit_scope.account && audit_scope.account.id) || session.account_id

    context_session = %{session | account_id: effective_account_id}

    ticket_attrs = %{
      subject: attrs[:subject],
      description: attrs[:description],
      status: :open,
      priority: attrs[:priority] || :normal,
      source: source,
      account_id: effective_account_id,
      requester_user_id: session.user_id,
      requester_email: requester_email,
      requester_name: session.visitor_name,
      reported_context: ReportedContext.build_chat_ticket_context(context_session, attrs, source),
      assigned_admin_id: attrs[:assigned_admin_id] || session.assigned_admin_id,
      created_by_user_id: audit_scope && audit_scope.user.id,
      session_id: session.id
    }

    with {:ok, ticket} <- %Ticket{} |> Ticket.create_changeset(ticket_attrs) |> Lifecycle.insert() do
      msg = insert_chat_ticket_card!(session, ticket)
      maybe_audit_chat_ticket(audit_scope, ticket, source, session.id)
      {:ok, ticket, msg, session}
    end
  end

  defp insert_chat_ticket_card!(session, ticket) do
    formatted = Ticket.formatted_number(ticket)

    Sessions.insert_system_message!(
      session.id,
      "Created ticket #{formatted}: #{ticket.subject}",
      %{
        "event" => "ticket_created",
        "ticket_id" => ticket.id,
        "ticket_number" => ticket.number,
        "formatted_number" => formatted,
        "subject" => ticket.subject
      }
    )
  end

  defp maybe_audit_chat_ticket(nil, _ticket, _source, _session_id), do: :ok

  defp maybe_audit_chat_ticket(audit_scope, ticket, source, session_id) do
    :ok =
      Audit.log(audit_scope, "support_ticket.created", {"support_ticket", ticket.id},
        metadata: %{
          "number" => ticket.number,
          "source" => Atom.to_string(source),
          "session_id" => session_id
        }
      )
  end

  defp after_chat_ticket_created(ticket, msg, session) do
    PubSub.broadcast_message(msg)
    PubSub.broadcast_session(session)
    after_ticket_created(ticket)
  end

  defp after_ticket_created(ticket) do
    PubSub.broadcast_ticket(ticket)

    :telemetry.execute(
      [:goodbase_support, :ticket, :created],
      %{count: 1},
      %{
        ticket_id: ticket.id,
        account_id: ticket.account_id,
        source: ticket.source,
        priority: ticket.priority
      }
    )

    Lifecycle.track(ticket)
    Emails.on_ticket_created(ticket)
    :ok
  end

  defp maybe_reopen_on_customer_reply!(%Ticket{status: status} = ticket)
       when status in [:waiting_on_customer, :resolved] do
    {:ok, updated} =
      ticket
      |> Ticket.transition_changeset(%{status: :open})
      |> Repo.update()

    updated
  end

  defp maybe_reopen_on_customer_reply!(ticket), do: ticket

  defp insert_change_entries!(scope, before_ticket, after_ticket) do
    entries = []

    entries =
      if before_ticket.status != after_ticket.status do
        [
          insert_entry!(%{
            ticket_id: after_ticket.id,
            kind: :status_change,
            visibility: :public,
            author_type: :admin,
            author_user_id: scope.user.id,
            metadata: %{
              "from" => Atom.to_string(before_ticket.status),
              "to" => Atom.to_string(after_ticket.status)
            }
          })
          | entries
        ]
      else
        entries
      end

    entries =
      if before_ticket.priority != after_ticket.priority do
        [
          insert_entry!(%{
            ticket_id: after_ticket.id,
            kind: :priority_change,
            visibility: :internal,
            author_type: :admin,
            author_user_id: scope.user.id,
            metadata: %{
              "from" => Atom.to_string(before_ticket.priority),
              "to" => Atom.to_string(after_ticket.priority)
            }
          })
          | entries
        ]
      else
        entries
      end

    entries =
      if before_ticket.assigned_admin_id != after_ticket.assigned_admin_id do
        [
          insert_entry!(%{
            ticket_id: after_ticket.id,
            kind: :assignment_change,
            visibility: :internal,
            author_type: :admin,
            author_user_id: scope.user.id,
            metadata: %{
              "from" => before_ticket.assigned_admin_id,
              "to" => after_ticket.assigned_admin_id
            }
          })
          | entries
        ]
      else
        entries
      end

    Enum.reverse(entries)
  end

  defp insert_entry!(attrs) do
    %TicketEntry{}
    |> TicketEntry.create_changeset(attrs)
    |> Repo.insert!()
    |> Repo.preload(:author_user)
  end

  defp log_ticket_update_audit(scope, before_ticket, after_ticket) do
    if before_ticket.status != after_ticket.status do
      :ok =
        Audit.log(scope, "support_ticket.status_changed", {"support_ticket", after_ticket.id},
          metadata: %{
            "from" => Atom.to_string(before_ticket.status),
            "to" => Atom.to_string(after_ticket.status)
          }
        )
    end

    if before_ticket.assigned_admin_id != after_ticket.assigned_admin_id do
      :ok =
        Audit.log(scope, "support_ticket.assigned", {"support_ticket", after_ticket.id},
          metadata: %{"assigned_admin_id" => after_ticket.assigned_admin_id}
        )
    end

    if before_ticket.priority != after_ticket.priority or
         before_ticket.subject != after_ticket.subject do
      :ok =
        Audit.log(scope, "support_ticket.updated", {"support_ticket", after_ticket.id},
          metadata: %{"priority" => Atom.to_string(after_ticket.priority)}
        )
    end

    :ok
  end

  defp notify_ticket_reply(ticket, entry, scope) do
    Emails.on_ticket_reply(ticket, entry, scope)
    :ok
  end

  defp maybe_notify_ticket_status_change(before_ticket, after_ticket, scope) do
    if before_ticket.status != after_ticket.status and
         after_ticket.status in [:resolved, :closed] do
      Emails.on_ticket_status_changed(before_ticket, after_ticket, scope)
    end

    :ok
  end

  defp apply_ticket_filters(query, opts) do
    Enum.reduce(opts, query, fn
      {:status, status}, q when is_atom(status) ->
        where(q, [t], t.status == ^status)

      {:priority, priority}, q when is_atom(priority) ->
        where(q, [t], t.priority == ^priority)

      {:source, source}, q when is_atom(source) ->
        where(q, [t], t.source == ^source)

      {:assigned_admin_id, admin_id}, q when is_binary(admin_id) ->
        where(q, [t], t.assigned_admin_id == ^admin_id)

      {:account_id, account_id}, q when is_binary(account_id) ->
        where(q, [t], t.account_id == ^account_id)

      {:search, term}, q when is_binary(term) and term != "" ->
        pattern = "%#{term}%"

        case parse_ticket_number(term) do
          {:ok, num} ->
            where(
              q,
              [t],
              t.number == ^num or ilike(t.subject, ^pattern) or ilike(t.requester_email, ^pattern)
            )

          :error ->
            where(q, [t], ilike(t.subject, ^pattern) or ilike(t.requester_email, ^pattern))
        end

      _, q ->
        q
    end)
  end

  defp parse_ticket_number(term) do
    cleaned =
      term
      |> String.trim()
      |> String.replace_prefix("SUP-", "")
      |> String.replace_prefix("sup-", "")
      |> String.replace_prefix("#", "")

    case Integer.parse(cleaned) do
      {num, ""} when num > 0 -> {:ok, num}
      _ -> :error
    end
  end

  defp maybe_load_user(nil), do: nil
  defp maybe_load_user(""), do: nil
  defp maybe_load_user(id), do: Repo.get(User, id)

  defp normalize_keys(attrs) when is_map(attrs) do
    %{
      subject: fetch_attr(attrs, :subject),
      description: fetch_attr(attrs, :description),
      status: cast_atom(fetch_attr(attrs, :status), Ticket.statuses()),
      priority: cast_atom(fetch_attr(attrs, :priority), Ticket.priorities()),
      account_id: normalize_string(fetch_attr(attrs, :account_id)),
      requester_user_id: normalize_string(fetch_attr(attrs, :requester_user_id)),
      requester_email: normalize_string(fetch_attr(attrs, :requester_email)),
      requester_name: normalize_string(fetch_attr(attrs, :requester_name)),
      assigned_admin_id: normalize_string(fetch_attr(attrs, :assigned_admin_id)),
      reported_location: normalize_string(fetch_attr(attrs, :reported_location)),
      page_path: normalize_string(fetch_attr(attrs, :page_path)),
      page_query: normalize_string(fetch_attr(attrs, :page_query)),
      page_title: normalize_string(fetch_attr(attrs, :page_title)),
      user_agent: normalize_string(fetch_attr(attrs, :user_agent)),
      diagnostic_id: normalize_string(fetch_attr(attrs, :diagnostic_id)),
      attachments: fetch_attr(attrs, :attachments),
      body: fetch_attr(attrs, :body)
    }
    |> Enum.reject(fn {_k, v} -> is_nil(v) end)
    |> Map.new()
  end

  defp fetch_attr(attrs, key), do: Map.get(attrs, key) || Map.get(attrs, Atom.to_string(key))

  defp cast_atom(nil, _allowed), do: nil
  defp cast_atom(val, allowed) when is_atom(val), do: if(val in allowed, do: val, else: nil)

  defp cast_atom(val, allowed) when is_binary(val) do
    Enum.find(allowed, &(Atom.to_string(&1) == val))
  end

  defp cast_atom(_, _), do: nil

  defp normalize_string(nil), do: nil

  defp normalize_string(str) when is_binary(str) do
    case String.trim(str) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp normalize_string(_), do: nil
end
