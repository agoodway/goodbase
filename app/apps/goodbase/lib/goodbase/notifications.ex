defmodule GoodBase.Notifications do
  @moduledoc """
  Notifications and per-account delivery preferences.

  Kinds come from the catalog (`GoodBase.Notifications.Catalog`). Each kind
  has a default per channel. `in_app` and optional channels such as `push`
  take `:immediate` or `:off`. `email` also supports `:digest`. A missing
  override means the kind's default.
  """

  import Ecto.Query

  require Logger

  alias GoodBase.Accounts.{Account, Scope, User}
  alias GoodBase.Authorization
  alias GoodBase.TimeZone

  alias GoodBase.Notifications.{
    Catalog,
    DeliverJob,
    DigestSchedule,
    Kind,
    Notification,
    Preference,
    Schedule,
    Source
  }

  alias GoodBase.Repo

  @type entry :: %{delivery: Kind.delivery(), source: :default | :override}
  @type preference :: %{
          optional(:push) => entry(),
          kind: Kind.t(),
          allowed: boolean(),
          in_app: entry(),
          email: entry()
        }
  @type invalid :: {:invalid, [%{index: non_neg_integer(), field: atom(), message: String.t()}]}

  ## Sending

  @notify_opts [:subject, :params, :actor_user_id, :dedupe_key]

  @doc """
  Notifies `user_ids` in `account_id` of `kind_name`. Call it inside the
  transaction of the change it reports: the rows and their delivery job
  commit or roll back with it.

  Options: `subject: {type, id}`, `params:` (a JSON-encodable map with
  string keys, read by the kind's source to render it), `actor_user_id:`
  (never notified) and `dedupe_key:` (a second call with the same account,
  user, kind and key creates nothing).

  Skips the actor, users who are not members of the account, users without
  the kind's permission, and users whose deliveries are all `:off`. Each
  row records the user's preferences now. Push also checks for opt-outs
  at send time. Returns `{:ok, count}` of rows created. Raises
  `ArgumentError` for an unknown kind or option.
  """
  @spec notify(String.t() | nil, String.t(), [String.t()], keyword()) :: {:ok, non_neg_integer()}
  def notify(account_id, kind_name, user_ids, opts \\ []) when is_list(user_ids) do
    kind = Catalog.fetch!(kind_name)

    unless kind.scope == :system == is_nil(account_id),
      do: raise(ArgumentError, "notification scope mismatch")

    case Keyword.keys(opts) -- @notify_opts do
      [] -> :ok
      bad -> raise ArgumentError, "unknown notify options #{inspect(bad)}"
    end

    {subject_type, subject_id} =
      case Keyword.get(opts, :subject) do
        nil -> {nil, nil}
        {type, id} when is_binary(type) -> {type, to_string(id)}
      end

    actor = Keyword.get(opts, :actor_user_id)

    candidates =
      user_ids
      |> Enum.uniq()
      |> Enum.filter(&match?({:ok, _}, Ecto.UUID.cast(&1)))
      |> Enum.reject(&(&1 == actor))

    row = %{
      account_id: account_id,
      kind: kind.name,
      subject_type: subject_type,
      subject_id: subject_id,
      params: Keyword.get(opts, :params, %{}),
      actor_user_id: actor,
      dedupe_key: Keyword.get(opts, :dedupe_key)
    }

    {:ok, count} = Repo.transaction(fn -> insert_and_enqueue(kind, candidates, row) end)

    :telemetry.execute(
      [:goodbase, :notifications, :notify, :stop],
      %{count: count},
      %{account_id: account_id, kind: kind.name}
    )

    {:ok, count}
  end

  defp recipients(nil, candidates, nil),
    do: Repo.all(from u in User, where: u.id in ^candidates, select: u.id)

  defp recipients(account_id, candidates, permission),
    do: Authorization.member_user_ids(account_id, candidates, permission) |> MapSet.to_list()

  defp insert_and_enqueue(kind, candidates, %{account_id: account_id} = row) do
    recipients = recipients(account_id, candidates, kind.permission)
    deliveries = effective_deliveries(account_id, recipients, kind)

    rows =
      for user_id <- recipients,
          %{in_app: in_app, email: email} = Map.fetch!(deliveries, user_id),
          channels =
            Map.drop(deliveries[user_id], [:email, :in_app])
            |> Map.reject(fn {_, value} -> value == :off end),
          in_app != :off or email != :off or map_size(channels) > 0,
          do:
            Map.merge(row, %{user_id: user_id, in_app: in_app, email: email, channels: channels})

    {_n, inserted} =
      Repo.insert_all(Notification, rows,
        on_conflict: :nothing,
        conflict_target:
          if(is_nil(account_id),
            do:
              {:unsafe_fragment,
               "(user_id, kind, dedupe_key) WHERE account_id IS NULL AND dedupe_key IS NOT NULL"},
            else:
              {:unsafe_fragment,
               "(account_id, user_id, kind, dedupe_key) WHERE dedupe_key IS NOT NULL"}
          ),
        returning: [:id, :user_id, :email]
      )

    ids = Enum.map(inserted, & &1.id)

    activate_digests(
      account_id,
      for(%{email: :digest} = n <- inserted, uniq: true, do: n.user_id)
    )

    DeliverJob.enqueue(ids)
    length(ids)
  end

  ## Inbox

  @list_limit_default 100
  @list_limit_max 500
  @mark_ids_max 500

  @type item :: %{notification: Notification.t(), kind: Kind.t(), rendered: Source.rendered()}

  @doc "Days a notification is kept (config `retention_days`, default 90)."
  @spec retention_days() :: pos_integer()
  def retention_days, do: config(:retention_days, 90)

  @doc "The oldest `inserted_at` still listed or emailed."
  @spec live_since(DateTime.t()) :: DateTime.t()
  def live_since(now \\ DateTime.utc_now()), do: DateTime.add(now, -retention_days(), :day)

  @doc false
  def config(key, default),
    do: :goodbase |> Application.get_env(__MODULE__, []) |> Keyword.get(key, default)

  @doc "The PubSub topic of a user's notifications in an account."
  @spec topic(String.t() | nil, String.t()) :: String.t()
  def topic(account_id, user_id), do: "notifications:#{account_id}:#{user_id}"

  @doc """
  Subscribes the calling process to the scope's user's notifications in the
  scope's account: `{:notification, id}` when one arrives, and
  `{:notifications_marked, selection}` when some are marked read.
  """
  @spec subscribe(Scope.t()) :: :ok
  def subscribe(%Scope{account: %Account{id: account_id}, user: %User{id: user_id}}) do
    Phoenix.PubSub.subscribe(GoodBase.PubSub, topic(nil, user_id))
    Phoenix.PubSub.subscribe(GoodBase.PubSub, topic(account_id, user_id))
  end

  defp inbox_query(%Scope{account: %Account{id: account_id}, user: %User{id: user_id}} = scope) do
    names =
      for kind <- Catalog.all(),
          not kind.recheck_inbox? or
            (is_nil(scope.impersonator) and
               match?({:ok, _}, Authorization.authorize(scope, kind.permission))),
          do: kind.name

    since = live_since()

    from n in Notification,
      where:
        (n.account_id == ^account_id or is_nil(n.account_id)) and n.user_id == ^user_id and
          n.in_app == :immediate and
          n.inserted_at >= ^since and n.kind in ^names
  end

  @doc """
  The scope's user's in-app notifications in the scope's account, newest
  first (ties by id), with each one's kind and rendered content.

  Options: `unread: true`, `kind:` a kind name, `limit:` 1 to 500 (default
  100), `after:` the id of the last notification of the previous page. An
  `after` outside the inbox is `{:error, :not_found}`; a bad option is
  `{:error, {:invalid, field}}`.
  """
  @spec list_notifications(Scope.t(), keyword()) ::
          {:ok, [item()]} | {:error, :not_found | {:invalid, atom()}}
  def list_notifications(%Scope{} = scope, opts \\ []) do
    with {:ok, opts} <- validate_list_opts(opts),
         {:ok, query} <- after_cursor(inbox_query(scope), opts[:after]) do
      notifications =
        query
        |> filter_unread(opts[:unread])
        |> filter_kind(opts[:kind])
        |> order_by([n], desc: n.inserted_at, desc: n.id)
        |> limit(^opts[:limit])
        |> Repo.all()

      {:ok, Enum.map(notifications, &to_item(&1, scope))}
    end
  end

  defp validate_list_opts(opts) do
    unread = Keyword.get(opts, :unread, false)
    kind = Keyword.get(opts, :kind)
    limit = Keyword.get(opts, :limit, @list_limit_default)
    after_id = Keyword.get(opts, :after)

    cond do
      not is_boolean(unread) -> {:error, {:invalid, :unread}}
      kind != nil and not Catalog.kind?(kind) -> {:error, {:invalid, :kind}}
      not (is_integer(limit) and limit in 1..@list_limit_max) -> {:error, {:invalid, :limit}}
      after_id != nil and Ecto.UUID.cast(after_id) == :error -> {:error, {:invalid, :after}}
      true -> {:ok, [unread: unread, kind: kind, limit: limit, after: after_id]}
    end
  end

  defp after_cursor(query, nil), do: {:ok, query}

  defp after_cursor(query, id) do
    case Repo.one(from n in query, where: n.id == ^id, select: {n.inserted_at, n.id}) do
      nil ->
        {:error, :not_found}

      {at, cursor_id} ->
        {:ok,
         from(n in query,
           where:
             n.inserted_at < ^at or
               (n.inserted_at == ^at and n.id < type(^cursor_id, :binary_id))
         )}
    end
  end

  defp filter_unread(query, true), do: from(n in query, where: is_nil(n.read_at))
  defp filter_unread(query, _), do: query

  defp filter_kind(query, nil), do: query
  defp filter_kind(query, kind), do: from(n in query, where: n.kind == ^kind)

  defp to_item(notification, scope) do
    kind = Catalog.fetch!(notification.kind)
    %{notification: notification, kind: kind, rendered: render(notification, scope)}
  end

  @doc """
  One notification of the scope's user's inbox, as `list_notifications/2`
  returns it, or `:error` for an id outside the inbox.
  """
  @spec fetch_notification(Scope.t(), term()) :: {:ok, item()} | :error
  def fetch_notification(%Scope{} = scope, id) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         %Notification{} = notification <-
           Repo.one(from n in inbox_query(scope), where: n.id == ^id) do
      {:ok, to_item(notification, scope)}
    else
      _ -> :error
    end
  end

  @doc "The number of unread notifications `list_notifications/2` would list."
  @spec unread_count(Scope.t()) :: non_neg_integer()
  def unread_count(%Scope{} = scope) do
    scope |> inbox_query() |> filter_unread(true) |> select([n], count()) |> Repo.one()
  end

  @doc """
  Marks the scope's user's unread notifications read: those in `ids` (1 to
  500), or all of them. Ids outside the inbox are ignored. Returns the count
  marked and tells the user's other pages (`subscribe/1`).

  `notifications.mark_read` revision 1 measures this call. Marking none is
  `:success`, and a malformed selection is `:invalid`.
  """
  @spec mark_read(Scope.t(), %{ids: [String.t()]} | %{all: true}) ::
          {:ok, non_neg_integer()} | {:error, {:invalid, :ids}}
  def mark_read(%Scope{} = scope, selection) do
    GoodBase.Instrumentation.operation(
      scope,
      "notifications.mark_read",
      [classify: &mark_outcome/1],
      fn -> mark_selected(scope, selection) end
    )
  end

  defp mark_outcome({:ok, _}), do: :success
  defp mark_outcome({:error, {:invalid, :ids}}), do: :invalid

  defp mark_selected(scope, selection) do
    with {:ok, query} <- mark_query(scope, selection) do
      {count, _} = Repo.update_all(query, set: [read_at: DateTime.utc_now()])

      if count > 0 do
        Phoenix.PubSub.broadcast(
          GoodBase.PubSub,
          topic(scope.account.id, scope.user.id),
          {:notifications_marked, selection}
        )
      end

      {:ok, count}
    end
  end

  defp mark_query(scope, %{all: true}), do: {:ok, scope |> inbox_query() |> filter_unread(true)}

  defp mark_query(scope, %{ids: ids})
       when is_list(ids) and ids != [] and length(ids) <= @mark_ids_max do
    if Enum.all?(ids, &match?({:ok, _}, Ecto.UUID.cast(&1))),
      do: {:ok, from(n in filter_unread(inbox_query(scope), true), where: n.id in ^ids)},
      else: {:error, {:invalid, :ids}}
  end

  defp mark_query(_scope, _selection), do: {:error, {:invalid, :ids}}

  @doc """
  What the reader sees for `notification`, from its kind's source. When the
  source raises or the kind left the catalog, logs the id and kind and
  returns the kind's label (or the kind name) with no body or path, so one
  bad row cannot break an inbox.
  """
  @spec render(Notification.t(), Scope.t()) :: Source.rendered()
  def render(%Notification{} = notification, %Scope{} = scope) do
    case Catalog.source_for(notification.kind) do
      nil ->
        fallback(notification)

      source ->
        try do
          source.render(notification, scope)
        rescue
          error ->
            Logger.error(
              "notification render failed id=#{notification.id} kind=#{notification.kind} " <>
                "error=#{inspect(error.__struct__)}"
            )

            fallback(notification)
        end
    end
  end

  defp fallback(notification) do
    title =
      case Catalog.fetch(notification.kind) do
        {:ok, kind} -> kind.label
        :error -> notification.kind
      end

    %{title: title, body: nil, path: nil}
  end

  @doc """
  The account and kind an unsubscribe link names, when the user is still a
  member of the account and the kind is in the catalog. The caller has
  already verified the signed link, which is the proof of identity.
  """
  @spec unsubscribe_target(String.t(), String.t(), String.t()) ::
          {:ok, %{account: Account.t(), kind: Kind.t()}} | {:error, :not_found}
  def unsubscribe_target(user_id, account_id, kind_name) do
    with {:ok, kind} <- Catalog.fetch(kind_name),
         %Account{} = account <- Repo.get(Account, account_id),
         true <-
           Authorization.member_user_ids(account_id, [user_id], nil) |> MapSet.member?(user_id) do
      {:ok, %{account: account, kind: kind}}
    else
      _ -> {:error, :not_found}
    end
  end

  @doc """
  Turns off the email of one kind for one user in one account, from a
  verified unsubscribe link. See `unsubscribe_target/3`.
  """
  @spec unsubscribe(String.t(), String.t(), String.t()) ::
          {:ok, %{account: Account.t(), kind: Kind.t()}} | {:error, :not_found}
  def unsubscribe(user_id, account_id, kind_name) do
    with {:ok, target} <- unsubscribe_target(user_id, account_id, kind_name) do
      put_override(%{account: target.account, user: %{id: user_id}}, %{
        kind: kind_name,
        channel: :email,
        delivery: :off
      })

      {:ok, target}
    end
  end

  @doc """
  Deletes a user's notifications, preferences and digest schedule in an account. Called when
  the user's membership is removed, in the same transaction.
  """
  @spec delete_member_data(String.t(), String.t()) :: :ok
  def delete_member_data(account_id, user_id) do
    for schema <- [Notification, Preference, DigestSchedule] do
      Repo.delete_all(
        from(r in schema, where: r.account_id == ^account_id and r.user_id == ^user_id)
      )
    end

    :ok
  end

  ## Digest schedule

  @schedule_fields [:cadence, :weekday, :send_time, :time_zone, :enabled]

  @type digest_schedule :: %{
          cadence: :daily | :weekdays | :weekly,
          weekday: 1..7,
          send_time: Time.t(),
          time_zone: String.t(),
          enabled: boolean(),
          next_send_at: DateTime.t(),
          active: boolean()
        }

  @doc """
  The scope's user's digest schedule in the scope's account. Without a
  stored schedule it is the default (`GoodBase.Notifications.Schedule`),
  enabled, with `active: false`; reading never writes one.
  """
  @spec digest_schedule(Scope.t()) :: digest_schedule()
  def digest_schedule(%Scope{} = scope) do
    case stored_schedule(scope) do
      nil ->
        default = default_schedule(scope)

        schedule_map(
          %{default | next_send_at: Schedule.next_after(default, DateTime.utc_now())},
          false
        )

      schedule ->
        schedule_map(schedule, true)
    end
  end

  @doc "Validates `attrs` against the current schedule without writing, for forms."
  @spec change_digest_schedule(Scope.t(), map()) :: Ecto.Changeset.t()
  def change_digest_schedule(%Scope{} = scope, attrs \\ %{}) do
    DigestSchedule.changeset(stored_schedule(scope) || default_schedule(scope), attrs)
  end

  @doc """
  Changes the scope's user's digest schedule in the scope's account, creating
  it from the default when there is none. Every save recomputes the next
  send time from now. Returns `digest_schedule/1`, an invalid changeset, or
  `{:error, :unauthorized}` for a user who is no longer a member.
  """
  @spec update_digest_schedule(Scope.t(), map()) ::
          {:ok, digest_schedule()} | {:error, Ecto.Changeset.t() | :unauthorized}
  def update_digest_schedule(%Scope{user: user, account: account} = scope, attrs) do
    Repo.transaction(fn ->
      with {:ok, _resolved} <- Authorization.resolve(user, account),
           {:ok, applied} <-
             scope |> change_digest_schedule(attrs) |> Ecto.Changeset.apply_action(:update) do
        now = DateTime.utc_now()

        upsert_schedule(
          Map.merge(Map.take(applied, @schedule_fields), %{
            account_id: account.id,
            user_id: user.id,
            next_send_at: Schedule.next_after(applied, now)
          }),
          {:replace, @schedule_fields ++ [:next_send_at, :updated_at]},
          now
        )

        digest_schedule(scope)
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  @doc """
  The account of a verified digest unsubscribe link, or `{:error,
  :not_found}` when the user is no longer a member. Changes nothing.
  """
  @spec digest_unsubscribe_target(String.t(), String.t()) ::
          {:ok, Account.t()} | {:error, :not_found}
  def digest_unsubscribe_target(user_id, account_id) do
    with %Account{} = account <- Repo.get(Account, account_id),
         true <-
           Authorization.member_user_ids(account_id, [user_id], nil) |> MapSet.member?(user_id) do
      {:ok, account}
    else
      _ -> {:error, :not_found}
    end
  end

  @doc """
  Turns off a user's digest in an account, from a verified unsubscribe link,
  creating a disabled default schedule when there is none. Pending digest
  notifications stay pending. `{:error, :not_found}` for a non-member.
  """
  @spec disable_digest(String.t(), String.t()) :: {:ok, Account.t()} | {:error, :not_found}
  def disable_digest(user_id, account_id) do
    with {:ok, account} <- digest_unsubscribe_target(user_id, account_id) do
      now = DateTime.utc_now()
      user = Repo.get(User, user_id)
      base = %{Schedule.default() | time_zone: TimeZone.effective(user, account)}

      upsert_schedule(
        Map.merge(base, %{
          account_id: account_id,
          user_id: user_id,
          enabled: false,
          next_send_at: Schedule.next_after(base, now)
        }),
        [set: [enabled: false, updated_at: now]],
        now
      )

      {:ok, account}
    end
  end

  # Called in notify/4's transaction: the first digest-routed notification
  # gives its recipient the default schedule. An existing one, enabled or
  # not, is left alone.
  defp activate_digests(_account_id, []), do: :ok

  defp activate_digests(account_id, user_ids) do
    now = DateTime.utc_now()
    account = Repo.get(Account, account_id)

    user_zones =
      from(u in User, where: u.id in ^user_ids, select: {u.id, u.time_zone})
      |> Repo.all()
      |> Map.new()

    for user_id <- user_ids do
      zone = TimeZone.effective(%{time_zone: Map.get(user_zones, user_id)}, account)
      base = %{Schedule.default() | time_zone: zone}

      upsert_schedule(
        Map.merge(base, %{
          account_id: account_id,
          user_id: user_id,
          enabled: true,
          next_send_at: Schedule.next_after(base, now)
        }),
        :nothing,
        now
      )
    end

    :ok
  end

  defp upsert_schedule(row, on_conflict, now) do
    Repo.insert_all(DigestSchedule, [Map.merge(row, %{inserted_at: now, updated_at: now})],
      on_conflict: on_conflict,
      conflict_target: [:account_id, :user_id]
    )
  end

  defp stored_schedule(%Scope{account: %Account{id: account_id}, user: %User{id: user_id}}),
    do: Repo.get_by(DigestSchedule, account_id: account_id, user_id: user_id)

  defp default_schedule(%Scope{account: account, user: user} = scope),
    do:
      struct(
        DigestSchedule,
        Map.merge(Schedule.default(), %{
          account_id: account.id,
          user_id: user.id,
          time_zone: TimeZone.effective(scope)
        })
      )

  defp schedule_map(schedule, active?) do
    schedule
    |> Map.take(@schedule_fields ++ [:next_send_at])
    |> Map.put(:active, active?)
  end

  ## Preferences

  @doc """
  The scope's user's effective delivery of every kind on every channel in the
  scope's account, in catalog order, with whether it is a default or an
  override and whether the user may receive the kind (`allowed`).
  """
  @spec preferences(Scope.t()) :: [preference()]
  def preferences(%Scope{account: %Account{id: account_id}, user: %User{id: user_id}} = scope) do
    overrides = overrides(account_id, [user_id])

    for kind <- Catalog.all(), kind.scope == :account do
      kind.defaults
      |> Map.new(fn {channel, _} -> {channel, entry(overrides, user_id, kind, channel)} end)
      |> Map.merge(%{kind: kind, allowed: allowed?(scope, kind)})
    end
  end

  defp allowed?(_scope, %Kind{permission: nil}), do: true
  defp allowed?(%Scope{permissions: permissions}, %Kind{permission: p}), do: p in permissions

  defp entry(overrides, user_id, kind, channel) do
    case Map.fetch(overrides, {user_id, kind.name, channel}) do
      {:ok, delivery} -> %{delivery: delivery, source: :override}
      :error -> %{delivery: Map.fetch!(kind.defaults, channel), source: :default}
    end
  end

  defp overrides(nil, _), do: %{}

  defp overrides(account_id, user_ids) do
    from(p in Preference, where: p.account_id == ^account_id and p.user_id in ^user_ids)
    |> Repo.all()
    |> Enum.flat_map(fn
      %{channel: :custom} = row ->
        for key <- Catalog.channels() -- [:email, :in_app],
            {:ok, delivery} <- [to_choice(row.channels[to_string(key)], Catalog.deliveries(key))],
            do: {{row.user_id, row.kind, key}, delivery}

      row ->
        [{{row.user_id, row.kind, row.channel}, row.delivery}]
    end)
    |> Map.new()
  end

  @doc """
  Applies `entries` (`%{kind:, channel:, delivery:}`) to the scope's user's
  preferences in the scope's account, all or none. A `nil` delivery removes
  the override. Channels and deliveries may be atoms or strings. Overrides
  of kinds the user may not receive are kept and apply once allowed.

  An unknown kind, channel or delivery is `{:error, {:invalid, errors}}`,
  each error naming the entry's index. A user who is no longer a member is
  `{:error, :unauthorized}`.
  """
  @spec update_preferences(Scope.t(), [map()]) ::
          {:ok, [preference()]} | {:error, invalid() | :unauthorized}
  def update_preferences(%Scope{} = scope, entries) when is_list(entries) do
    with {:ok, parsed} <- parse_entries(entries) do
      in_member_transaction(scope, fn ->
        Enum.each(parsed, &put_override(scope, &1))
      end)
    end
  end

  @doc "Removes all overrides of `kind_name`. See `update_preferences/2`."
  @spec reset_kind(Scope.t(), String.t()) ::
          {:ok, [preference()]} | {:error, invalid() | :unauthorized}
  def reset_kind(%Scope{} = scope, kind_name) do
    update_preferences(
      scope,
      for(
        channel <- reset_channels(kind_name),
        do: %{kind: kind_name, channel: channel, delivery: nil}
      )
    )
  end

  defp reset_channels(name) do
    case Catalog.fetch(name) do
      {:ok, kind} -> Map.keys(kind.defaults)
      :error -> [:email, :in_app]
    end
  end

  defp in_member_transaction(%Scope{user: user, account: account} = scope, fun) do
    Repo.transaction(fn ->
      case Authorization.resolve(user, account) do
        {:ok, resolved} ->
          fun.()
          %{scope | permissions: resolved.permissions, owner?: resolved.owner?}

        {:error, :unauthorized} ->
          Repo.rollback(:unauthorized)
      end
    end)
    |> case do
      {:ok, scope} -> {:ok, preferences(scope)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp put_override(scope, %{kind: kind, channel: channel, delivery: delivery})
       when channel not in [:in_app, :email] do
    attrs = %{
      account_id: scope.account.id,
      user_id: scope.user.id,
      kind: kind,
      channel: :custom,
      delivery: :off,
      channels: %{to_string(channel) => delivery}
    }

    key = to_string(channel)

    query =
      if is_nil(delivery) do
        from p in Preference, update: [set: [channels: fragment("? - ?::text", p.channels, ^key)]]
      else
        from p in Preference,
          update: [set: [channels: fragment("? || EXCLUDED.channels", p.channels)]]
      end

    Repo.insert!(struct!(Preference, attrs),
      on_conflict: query,
      conflict_target: [:account_id, :user_id, :kind, :channel]
    )
  end

  defp put_override(scope, %{kind: kind, channel: channel, delivery: nil}) do
    from(p in Preference,
      where:
        p.account_id == ^scope.account.id and p.user_id == ^scope.user.id and p.kind == ^kind and
          p.channel == ^channel
    )
    |> Repo.delete_all()
  end

  defp put_override(scope, %{kind: kind, channel: channel, delivery: delivery}) do
    now = DateTime.utc_now()

    Repo.insert_all(
      Preference,
      [
        %{
          account_id: scope.account.id,
          user_id: scope.user.id,
          kind: kind,
          channel: channel,
          delivery: delivery,
          inserted_at: now,
          updated_at: now
        }
      ],
      on_conflict: [set: [delivery: delivery, updated_at: now]],
      conflict_target: [:account_id, :user_id, :kind, :channel]
    )
  end

  defp parse_entries(entries) do
    {parsed, errors} =
      entries
      |> Enum.with_index()
      |> Enum.reduce({[], []}, fn {entry, index}, {parsed, errors} ->
        case parse_entry(entry) do
          {:ok, entry} ->
            {[entry | parsed], errors}

          {:error, field, message} ->
            {parsed, [%{index: index, field: field, message: message} | errors]}
        end
      end)

    if errors == [],
      do: {:ok, Enum.reverse(parsed)},
      else: {:error, {:invalid, Enum.reverse(errors)}}
  end

  defp parse_entry(entry) when is_map(entry) do
    kind = get(entry, :kind)

    with {:kind, {:ok, %Kind{scope: :account} = definition}} <- {:kind, Catalog.fetch(kind)},
         {:channel, {:ok, channel}} <-
           {:channel, to_choice(get(entry, :channel), Map.keys(definition.defaults))},
         {:delivery, {:ok, delivery}} <-
           {:delivery, parse_delivery(get(entry, :delivery), channel)} do
      {:ok, %{kind: kind, channel: channel, delivery: delivery}}
    else
      {:kind, _} -> {:error, :kind, "is not a notification kind"}
      {:channel, :error} -> {:error, :channel, "is not enabled for this kind"}
      {:delivery, :error} -> {:error, :delivery, "is not allowed on this channel"}
    end
  end

  defp parse_entry(_entry), do: {:error, :kind, "is not a notification kind"}

  defp parse_delivery(nil, _channel), do: {:ok, nil}
  defp parse_delivery(value, channel), do: to_choice(value, Catalog.deliveries(channel))

  defp get(map, key), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))

  defp to_choice(value, choices) when is_atom(value),
    do: if(value in choices, do: {:ok, value}, else: :error)

  defp to_choice(value, choices) when is_binary(value) do
    case Enum.find(choices, &(Atom.to_string(&1) == value)) do
      nil -> :error
      choice -> {:ok, choice}
    end
  end

  defp to_choice(_value, _choices), do: :error

  @doc """
  The effective deliveries of `kind` for each of `user_ids` in `account_id`,
  in one query: `%{user_id => %{in_app: delivery, email: delivery}}`.
  """
  @spec effective_deliveries(String.t() | nil, [String.t()], Kind.t()) :: %{
          String.t() => %{
            optional(:push) => Kind.delivery(),
            in_app: Kind.delivery(),
            email: Kind.delivery()
          }
        }
  def effective_deliveries(_account_id, [], _kind), do: %{}

  def effective_deliveries(account_id, user_ids, %Kind{} = kind) do
    overrides = overrides(account_id, user_ids)

    Map.new(user_ids, fn user_id ->
      {user_id,
       Map.new(kind.defaults, fn {key, _} ->
         {key, entry(overrides, user_id, kind, key).delivery}
       end)}
    end)
  end
end
