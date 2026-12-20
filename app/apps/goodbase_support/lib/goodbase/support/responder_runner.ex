defmodule GoodBase.Support.ResponderRunner do
  @moduledoc """
  Coordinates asynchronous execution of a `GoodBase.Support.Responder` for a
  live chat session: enforces feature flags and anonymous turn caps, serializes
  runs per session via `GoodBase.Support.ResponderRegistry`, broadcasts live
  streaming chunks over PubSub, and commits results atomically under a
  `FOR UPDATE` lock so human takeover never collides with an in-flight bot reply.
  """
  import Ecto.Query
  require Logger

  alias GoodBase.Accounts.{Account, Scope, User}
  alias GoodBase.Repo
  alias GoodBase.Spending.Coverage
  alias GoodBase.Support.{Emails, Lifecycle, Message, PubSub, Session, Sessions, Ticket, Tickets}
  alias GoodBase.Support.Paid.Turn
  alias GoodBase.Support.Responders.Grok

  @default_max_anonymous_turns 10

  @doc """
  Spawns a supervised responder task for `session` and `message` if bot
  handling is enabled and eligible. Always returns `:ok` immediately.
  """
  @spec maybe_respond(Session.t(), Message.t()) :: :ok
  def maybe_respond(%Session{responder_mode: :bot} = session, %Message{} = message) do
    if eligible?(session) do
      _ =
        Task.Supervisor.start_child(
          GoodBase.Support.ResponderTaskSupervisor,
          fn -> run_sync(session.id, message.id) end
        )
    end

    :ok
  end

  def maybe_respond(_session, _message), do: :ok

  @doc """
  Runs one responder turn synchronously for `session_id` and
  `trigger_message_id`. Used both by the supervised task and by tests.

  If another responder turn is already running for `session_id`, queues one
  follow-up pass on the active task and returns `:queued_follow_up`.
  """
  @spec run_sync(Ecto.UUID.t(), Ecto.UUID.t()) ::
          {:ok, atom()} | :skipped | :queued_follow_up | :discarded_takeover | {:error, term()}
  def run_sync(session_id, trigger_message_id) do
    case Registry.register(GoodBase.Support.ResponderRegistry, {:session, session_id}, :running) do
      {:ok, _owner} ->
        {result, pending_follow_up} = run_registered(session_id, trigger_message_id)

        case pending_follow_up do
          nil -> result
          next_message_id -> run_sync(session_id, next_message_id)
        end

      {:error, {:already_registered, pid}} ->
        send(pid, {:responder_follow_up, session_id, trigger_message_id})
        :queued_follow_up
    end
  end

  defp run_registered(session_id, trigger_message_id) do
    result =
      try do
        first_result = do_run(session_id, trigger_message_id)
        maybe_run_follow_up(session_id, first_result)
      after
        Registry.unregister(GoodBase.Support.ResponderRegistry, {:session, session_id})
      end

    pending_follow_up =
      if result in [:discarded_takeover, {:ok, :handoff}] do
        _ = drain_follow_up(session_id, nil)
        nil
      else
        drain_follow_up(session_id, nil)
      end

    {result, pending_follow_up}
  end

  defp maybe_run_follow_up(session_id, result)
       when result in [:discarded_takeover, {:ok, :handoff}] do
    _ = drain_follow_up(session_id, nil)
    result
  end

  defp maybe_run_follow_up(session_id, result) do
    case drain_follow_up(session_id, nil) do
      nil -> result
      next_message_id -> do_run(session_id, next_message_id)
    end
  end

  defp drain_follow_up(session_id, latest) do
    receive do
      {:responder_follow_up, ^session_id, next_message_id} ->
        drain_follow_up(session_id, next_message_id)
    after
      0 -> latest
    end
  end

  defp do_run(session_id, trigger_message_id) do
    with %Session{} = session <- Repo.get(Session, session_id),
         %Message{session_id: ^session_id, sender_type: :customer, visibility: :public} = trigger <-
           Repo.get(Message, trigger_message_id),
         true <- session.responder_mode == :bot,
         true <- eligible?(session) do
      if anonymous_turn_cap_reached?(session) do
        commit_action(
          session_id,
          trigger,
          {:handoff, "Anonymous bot turn limit reached",
           "I've connected this chat to our support team so a person can take it from here.",
           %{"reason" => "max_anonymous_bot_turns"}}
        )
      else
        invoke_responder(session, trigger)
      end
    else
      _ -> :skipped
    end
  end

  defp invoke_responder(session, trigger) do
    opts = Application.get_env(:goodbase_support, :responder, [])
    mod = Keyword.fetch!(opts, :module)
    stream_id = Ecto.UUID.generate()
    started_at = System.monotonic_time()

    :telemetry.execute(
      [:goodbase_support, :responder, :start],
      %{system_time: System.system_time()},
      %{session_id: session.id, account_id: session.account_id, responder: mod}
    )

    PubSub.broadcast_bot_stream(session.id, {:bot_stream_start, stream_id})

    context = %{
      session: session,
      messages: Sessions.list_public_messages(session.id),
      tickets: Tickets.list_session_tickets(session.id),
      account: session.account_id && Repo.get(Account, session.account_id),
      user: session.user_id && Repo.get(User, session.user_id),
      on_chunk: fn delta ->
        if is_binary(delta) and delta != "" do
          PubSub.broadcast_bot_stream(session.id, {:bot_stream_chunk, stream_id, delta})
        end

        :ok
      end,
      opts: opts
    }

    result =
      try do
        respond(mod, trigger, context)
      rescue
        exception -> {:error, exception.__struct__}
      end

    PubSub.broadcast_bot_stream(session.id, {:bot_stream_end, stream_id})
    duration = System.monotonic_time() - started_at

    case result do
      {:ok, :noop} ->
        emit_stop(duration, session, mod, :noop)
        {:ok, :noop}

      {:ok, action} ->
        outcome = commit_action(session.id, trigger, action)
        emit_stop(duration, session, mod, elem_or_atom(outcome))
        outcome

      {:error, _reason} ->
        :telemetry.execute(
          [:goodbase_support, :responder, :exception],
          %{duration: duration},
          %{
            session_id: session.id,
            account_id: session.account_id,
            responder: mod,
            reason: :unavailable
          }
        )

        Logger.warning("GoodBase.Support responder failed for #{session.id}")
        handle_responder_error(session.id, trigger, :unavailable)
    end
  end

  defp respond(Grok, trigger, context), do: Grok.respond(trigger, context)

  defp respond(mod, trigger, %{session: session, opts: opts} = context) do
    payer = session.account_id || get_in(opts, [:sponsors, :accountless, :account_id])

    if Coverage.required?(payer) and opts[:billing] != :free,
      do: {:error, :unclassified},
      else: mod.respond(trigger, context)
  end

  defp commit_action(session_id, trigger, action) do
    session_id
    |> run_commit_transaction(trigger, action)
    |> finalize_commit_result()
  end

  defp run_commit_transaction(session_id, trigger, action) do
    Repo.transaction(fn ->
      locked = Repo.one(from s in Session, where: s.id == ^session_id, lock: "FOR UPDATE")
      validate_and_apply_action!(locked, trigger, action)
    end)
  end

  defp validate_and_apply_action!(nil, _trigger, _action), do: Repo.rollback(:not_found)

  defp validate_and_apply_action!(%Session{responder_mode: mode}, _trigger, _action)
       when mode != :bot,
       do: Repo.rollback(:discarded_takeover)

  defp validate_and_apply_action!(%Session{} = locked, trigger, action) do
    if admin_replied_after?(locked.id, trigger.inserted_at) do
      Repo.rollback(:discarded_takeover)
    else
      Turn.complete!(trigger.id)
      apply_action!(locked, action)
    end
  end

  defp finalize_commit_result({:ok, %{kind: kind} = result}) do
    Enum.each(result.messages, &PubSub.broadcast_message/1)
    PubSub.broadcast_session(result.session)
    maybe_broadcast_ticket(result.ticket)
    maybe_email_handoff(result.session, result.handoff_reason)
    {:ok, kind}
  end

  defp finalize_commit_result({:error, :discarded_takeover}), do: :discarded_takeover
  defp finalize_commit_result({:error, reason}), do: {:error, reason}

  defp maybe_broadcast_ticket(nil), do: :ok

  defp maybe_broadcast_ticket(ticket) do
    PubSub.broadcast_ticket(ticket)
    Lifecycle.track(ticket)
    Emails.on_ticket_created(ticket)
  end

  defp maybe_email_handoff(_session, nil), do: :ok
  defp maybe_email_handoff(session, reason), do: Emails.on_bot_handoff(session, reason)

  defp apply_action!(session, {:reply, body, meta}) do
    now = DateTime.utc_now()
    bot_msg = insert_bot_message!(session.id, body, meta)

    {:ok, updated} =
      session
      |> Session.transition_changeset(%{
        status: :waiting_on_customer,
        bot_turn_count: session.bot_turn_count + 1,
        last_message_at: now,
        last_support_message_at: now
      })
      |> Repo.update()

    %{kind: :reply, messages: [bot_msg], session: updated, ticket: nil, handoff_reason: nil}
  end

  defp apply_action!(session, {:create_ticket, ticket_attrs, reply_body, meta}) do
    ticket_params = build_bot_ticket_params(session, ticket_attrs)

    case %Ticket{} |> Ticket.create_changeset(ticket_params) |> Lifecycle.insert() do
      {:ok, ticket} -> complete_bot_ticket_action!(session, ticket, reply_body, meta)
      {:error, changeset} -> Repo.rollback(changeset)
    end
  end

  defp apply_action!(session, {:handoff, reason, reply_body, meta}) do
    now = DateTime.utc_now()

    sys_msg =
      Sessions.insert_system_message!(
        session.id,
        "Transferred chat to human support.",
        %{"event" => "handoff", "reason" => reason}
      )

    messages =
      if is_binary(reply_body) and String.trim(reply_body) != "" do
        [insert_bot_message!(session.id, reply_body, meta), sys_msg]
      else
        [sys_msg]
      end

    {:ok, updated} =
      session
      |> Session.transition_changeset(%{
        responder_mode: :human,
        status: :waiting_on_support,
        bot_turn_count: session.bot_turn_count + 1,
        last_message_at: now
      })
      |> Repo.update()

    %{kind: :handoff, messages: messages, session: updated, ticket: nil, handoff_reason: reason}
  end

  defp build_bot_ticket_params(session, ticket_attrs) do
    %{
      subject: fetch_attr(ticket_attrs, :subject),
      description: fetch_attr(ticket_attrs, :description),
      priority: cast_priority(fetch_attr(ticket_attrs, :priority)),
      status: :open,
      source: :chat_bot,
      account_id: session.account_id,
      requester_user_id: session.user_id,
      requester_email: resolve_bot_requester_email(session, ticket_attrs),
      requester_name: session.visitor_name,
      session_id: session.id
    }
  end

  defp resolve_bot_requester_email(session, ticket_attrs) do
    fetch_attr(ticket_attrs, :requester_email) ||
      session.visitor_email ||
      user_email(session.user_id)
  end

  defp user_email(nil), do: nil
  defp user_email(user_id), do: Repo.get(User, user_id) |> then(&(&1 && &1.email))

  defp fetch_attr(attrs, key), do: Map.get(attrs, key) || Map.get(attrs, Atom.to_string(key))

  defp complete_bot_ticket_action!(session, ticket, reply_body, meta) do
    now = DateTime.utc_now()
    formatted = Ticket.formatted_number(ticket)

    sys_msg =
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

    bot_msg =
      insert_bot_message!(session.id, reply_body, Map.put(meta, "ticket_id", ticket.id))

    {:ok, updated} =
      session
      |> Session.transition_changeset(%{
        status: :waiting_on_customer,
        bot_turn_count: session.bot_turn_count + 1,
        last_message_at: now,
        last_support_message_at: now
      })
      |> Repo.update()

    %{
      kind: :create_ticket,
      messages: [sys_msg, bot_msg],
      session: updated,
      ticket: ticket,
      handoff_reason: nil
    }
  end

  defp insert_bot_message!(session_id, body, meta) do
    label =
      :goodbase_support
      |> Application.get_env(:responder, [])
      |> Keyword.get(:label, "AI assistant")

    %Message{}
    |> Message.create_changeset(%{
      session_id: session_id,
      sender_type: :bot,
      sender_label: label,
      visibility: :public,
      body: body,
      metadata: meta || %{}
    })
    |> Repo.insert!()
  end

  defp handle_responder_error(session_id, trigger, reason) do
    case Application.get_env(:goodbase_support, :on_responder_error, :handoff) do
      :handoff ->
        commit_action(
          session_id,
          trigger,
          {:handoff, "Responder unavailable",
           "Our assistant ran into an issue, so I've routed your chat to human support.",
           %{"error" => "unavailable"}}
        )

      _ ->
        {:error, reason}
    end
  end

  defp admin_replied_after?(session_id, since) do
    Repo.exists?(
      from m in Message,
        where:
          m.session_id == ^session_id and m.sender_type == :admin and m.visibility == :public and
            m.inserted_at >= ^since
    )
  end

  @doc "Rechecks bot eligibility and takeover before a paid action."
  def paid_eligible?(%Session{responder_mode: :bot, status: status} = session, trigger)
      when status != :closed do
    eligible?(session) and not anonymous_turn_cap_reached?(session) and
      not admin_replied_after?(session.id, trigger.inserted_at)
  end

  def paid_eligible?(_, _), do: false

  defp eligible?(%Session{} = session) do
    bot_enabled?() and
      responder_module_loaded?() and
      anonymous_allowed?(session) and
      feature_flag_allowed?(session)
  end

  defp bot_enabled?, do: Application.get_env(:goodbase_support, :bot_enabled, false) == true

  defp responder_module_loaded? do
    case Application.get_env(:goodbase_support, :responder, []) do
      opts when is_list(opts) ->
        mod = Keyword.get(opts, :module)
        is_atom(mod) and not is_nil(mod) and Code.ensure_loaded?(mod)

      _ ->
        false
    end
  end

  defp anonymous_allowed?(%Session{user_id: nil}) do
    Application.get_env(:goodbase_support, :allow_anonymous_bot, true) == true
  end

  defp anonymous_allowed?(_session), do: true

  defp feature_flag_allowed?(%Session{account_id: account_id, user_id: user_id}) do
    case Application.get_env(:goodbase_support, :bot_feature_flag) do
      nil ->
        true

      flag when is_atom(flag) ->
        account = account_id && Repo.get(Account, account_id)
        user = user_id && Repo.get(User, user_id)
        scope = if user, do: %{Scope.for_user(user) | account: account}, else: nil
        GoodBase.FeatureFlags.enabled?(flag, scope || account)
    end
  end

  defp anonymous_turn_cap_reached?(%Session{user_id: nil, bot_turn_count: count}) do
    cap =
      Application.get_env(
        :goodbase_support,
        :max_anonymous_bot_turns,
        @default_max_anonymous_turns
      )

    is_integer(cap) and cap > 0 and count >= cap
  end

  defp anonymous_turn_cap_reached?(_session), do: false

  defp cast_priority(p) when p in [:low, :normal, :high, :urgent], do: p
  defp cast_priority("low"), do: :low
  defp cast_priority("normal"), do: :normal
  defp cast_priority("high"), do: :high
  defp cast_priority("urgent"), do: :urgent
  defp cast_priority(_), do: :normal

  defp emit_stop(duration, session, mod, outcome) do
    :telemetry.execute(
      [:goodbase_support, :responder, :stop],
      %{duration: duration},
      %{session_id: session.id, account_id: session.account_id, responder: mod, outcome: outcome}
    )
  end

  defp elem_or_atom({:ok, kind}), do: kind
  defp elem_or_atom(other) when is_atom(other), do: other
  defp elem_or_atom(_), do: :error
end
