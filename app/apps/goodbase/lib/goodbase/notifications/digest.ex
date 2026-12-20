defmodule GoodBase.Notifications.Digest do
  @moduledoc """
  Digest emails, in two steps.

  `dispatch/1` (`GoodBase.Notifications.DigestJob`, every minute) finds
  enabled schedules whose `next_send_at` has passed. For each, in one
  transaction, it enqueues a `GoodBase.Notifications.SendDigestJob` for the
  occurrence (named by the old `next_send_at`, with the dispatch time as its
  cutoff) and moves `next_send_at` to the next slot after now. Slots missed
  during downtime collapse into one occurrence. A failed enqueue rolls the
  advance back, so the next run retries. With `email_enabled: false` it
  advances schedules and enqueues nothing.

  At most one dispatch works at a time (advisory lock
  `hashtext('notification_digest_dispatch')`).

  `send_occurrence/1` (`GoodBase.Notifications.SendDigestJob`) sends one
  occurrence at most once: it takes the schedule's lease (`sending_until`)
  only while the occurrence is not yet completed, and marks it completed
  before calling the mailer. It sends the recipient's pending digest rows
  created up to the cutoff, grouped by kind in catalog order, at most 25
  listed per kind, and stamps them `digest_sent_at`. Rows whose kind left the
  catalog or whose permission the recipient lost are left out but stamped.
  A failed send stamps nothing: the rows go out with the next digest.
  """

  import Ecto.Query
  import Swoosh.Email, only: [header: 3]

  require Logger

  alias GoodBase.Accounts.{Scope, User}
  alias GoodBase.{AdvisoryLock, Authorization, EmailTemplates, Mailer, Notifications}
  alias GoodBase.EmailTemplates.Liquid

  alias GoodBase.Notifications.{
    Catalog,
    DigestSchedule,
    Kind,
    Notification,
    Schedule,
    SendDigestJob
  }

  alias GoodBase.Repo

  @batch 200
  @budget_ms 40_000
  @lease_seconds 150
  @items_per_kind 25

  @doc """
  Dispatches due schedules. Returns `%{"dispatched" => count}` of sends
  enqueued, or `%{"skipped" => true}` when another run holds the lock.

  `:enqueue` (a function of the job input) and `:batch` are for tests.
  """
  @spec dispatch(keyword()) :: map()
  def dispatch(opts \\ []) do
    case AdvisoryLock.try_run("notification_digest_dispatch", fn -> dispatch_due(opts) end) do
      {:ok, counts} -> counts
      :locked -> %{"skipped" => true}
      {:error, exception} -> raise exception
    end
  end

  defp dispatch_due(opts) do
    config = %{
      now: DateTime.utc_now(),
      enqueue: Keyword.get(opts, :enqueue, &PgFlow.enqueue(SendDigestJob, &1)),
      batch: Keyword.get(opts, :batch, @batch),
      email?: Notifications.config(:email_enabled, true) == true,
      deadline: System.monotonic_time(:millisecond) + @budget_ms
    }

    %{"dispatched" => dispatch_batches(config, [], 0)}
  end

  defp dispatch_batches(config, seen, count) do
    ids =
      from(s in DigestSchedule,
        where: s.enabled and s.next_send_at <= ^config.now and s.id not in ^seen,
        order_by: [s.next_send_at, s.id],
        limit: ^config.batch,
        select: s.id
      )
      |> Repo.all()

    count = count + Enum.count(ids, &(dispatch_one(&1, config) == :enqueued))

    if length(ids) == config.batch and System.monotonic_time(:millisecond) < config.deadline,
      do: dispatch_batches(config, seen ++ ids, count),
      else: count
  end

  defp dispatch_one(id, config) do
    Repo.transaction(fn ->
      from(s in DigestSchedule,
        where: s.id == ^id and s.enabled and s.next_send_at <= ^config.now,
        lock: "FOR UPDATE SKIP LOCKED"
      )
      |> Repo.one()
      |> case do
        nil -> :none
        schedule -> enqueue_and_advance(schedule, config)
      end
    end)
    |> case do
      {:ok, result} ->
        result

      {:error, _reason} ->
        Logger.warning("digest schedule #{id} not enqueued; the next dispatch retries")
        :failed
    end
  end

  defp enqueue_and_advance(schedule, config) do
    result =
      if config.email? do
        input = %{
          "schedule_id" => schedule.id,
          "occurrence" => DateTime.to_iso8601(schedule.next_send_at),
          "cutoff" => DateTime.to_iso8601(config.now)
        }

        case config.enqueue.(input) do
          {:ok, _run_id} -> :enqueued
          {:error, reason} -> Repo.rollback(reason)
        end
      else
        :advanced
      end

    {1, _} =
      from(s in DigestSchedule, where: s.id == ^schedule.id)
      |> Repo.update_all(
        set: [next_send_at: Schedule.next_after(schedule, config.now), updated_at: config.now]
      )

    result
  end

  ## Sending

  @type outcome :: :sent | :empty | :skipped | :failed | :done | :busy

  @doc """
  Sends one occurrence (`%{"schedule_id", "occurrence", "cutoff"}`, ISO 8601
  times). `:busy` means another send holds the lease and the job should
  retry; `:done` means the occurrence was already handled.
  """
  @spec send_occurrence(map()) :: {:ok, outcome()}
  def send_occurrence(%{"schedule_id" => id, "occurrence" => occurrence, "cutoff" => cutoff}) do
    if Notifications.config(:email_enabled, true) == true do
      {:ok, occurrence, _} = DateTime.from_iso8601(occurrence)
      {:ok, cutoff, _} = DateTime.from_iso8601(cutoff)

      case take_lease(id, occurrence, DateTime.utc_now()) do
        nil -> {:ok, if(incomplete?(id, occurrence), do: :busy, else: :done)}
        schedule -> schedule |> Repo.preload([:account, :user]) |> send_leased(occurrence, cutoff)
      end
    else
      {:ok, :done}
    end
  end

  defp take_lease(id, occurrence, now) do
    from(s in DigestSchedule,
      where: s.id == ^id,
      where: is_nil(s.completed_occurrence_at) or s.completed_occurrence_at < ^occurrence,
      where: is_nil(s.sending_until) or s.sending_until < ^now,
      select: s
    )
    |> Repo.update_all(set: [sending_until: DateTime.add(now, @lease_seconds, :second)])
    |> case do
      {1, [schedule]} -> schedule
      {0, []} -> nil
    end
  end

  defp incomplete?(id, occurrence) do
    Repo.exists?(
      from s in DigestSchedule,
        where: s.id == ^id,
        where: is_nil(s.completed_occurrence_at) or s.completed_occurrence_at < ^occurrence
    )
  end

  defp send_leased(schedule, occurrence, cutoff) do
    {outcome, listed} =
      with true <- schedule.enabled,
           {:ok, scope} <- recipient_scope(schedule) do
        pending = pending(schedule, cutoff)

        case groups(pending, scope) do
          [] ->
            stamp(pending)
            complete(schedule, occurrence, release: true)
            {:empty, 0}

          groups ->
            complete(schedule, occurrence, release: false)
            {deliver(schedule, pending, scope, groups), Enum.sum_by(groups, &length(&1.items))}
        end
      else
        _ ->
          complete(schedule, occurrence, release: true)
          {:skipped, 0}
      end

    :telemetry.execute(
      [:goodbase, :notifications, :digest, :stop],
      %{count: listed},
      %{account_id: schedule.account_id, outcome: outcome}
    )

    {:ok, outcome}
  end

  defp recipient_scope(%DigestSchedule{user: %User{confirmed_at: nil}}),
    do: {:error, :unconfirmed_email}

  defp recipient_scope(%DigestSchedule{user: user, account: account}),
    do: Authorization.load_scope(Scope.for_user(user), account)

  defp deliver(schedule, pending, scope, groups) do
    case scope |> build_email(groups) |> Mailer.deliver() do
      {:ok, _metadata} ->
        stamp(pending)
        release(schedule)
        :sent

      {:error, _reason} ->
        release(schedule)

        Logger.warning(
          "digest schedule #{schedule.id} send failed; its notifications wait for the next digest"
        )

        :failed
    end
  end

  defp pending(schedule, cutoff) do
    since = Notifications.live_since()

    from n in Notification,
      where: n.account_id == ^schedule.account_id and n.user_id == ^schedule.user_id,
      where: n.email == :digest and is_nil(n.digest_sent_at),
      where: n.inserted_at <= ^cutoff and n.inserted_at > ^since
  end

  defp groups(pending, scope) do
    counts =
      from(n in pending, group_by: n.kind, select: {n.kind, count()})
      |> Repo.all()
      |> Map.new()

    ranked =
      from n in pending,
        select: %{
          id: n.id,
          rank:
            over(row_number(), partition_by: n.kind, order_by: [desc: n.inserted_at, desc: n.id])
        }

    listed =
      from(n in Notification,
        join: r in subquery(ranked),
        on: r.id == n.id,
        where: r.rank <= @items_per_kind,
        order_by: [desc: n.inserted_at, desc: n.id]
      )
      |> Repo.all()
      |> Enum.group_by(& &1.kind)

    for %Kind{} = kind <- Catalog.all(),
        Map.has_key?(counts, kind.name),
        kind.permission == nil or kind.permission in scope.permissions do
      %{
        kind: kind,
        count: counts[kind.name],
        items: Enum.map(listed[kind.name], &Notifications.render(&1, scope))
      }
    end
  end

  defp stamp(pending), do: Repo.update_all(pending, set: [digest_sent_at: DateTime.utc_now()])

  defp complete(schedule, occurrence, release: release?) do
    set =
      [completed_occurrence_at: occurrence] ++ if(release?, do: [sending_until: nil], else: [])

    Repo.update_all(from(s in DigestSchedule, where: s.id == ^schedule.id), set: set)
  end

  defp release(schedule),
    do:
      Repo.update_all(from(s in DigestSchedule, where: s.id == ^schedule.id),
        set: [sending_until: nil]
      )

  @doc """
  Builds the digest email of `groups` for the recipient's `scope` from the
  `notifications:digest` template, then the settings and unsubscribe footer
  and the `List-Unsubscribe` headers.
  """
  @spec build_email(Scope.t(), [map()]) :: Swoosh.Email.t()
  def build_email(%Scope{} = scope, groups) do
    links = Notifications.config(:links, nil)
    unsubscribe = links.digest_unsubscribe_url(scope.user.id, scope.account.id)
    settings = links.settings_url(scope.account)

    footer = """


    --
    You get this digest because of your notification settings in #{scope.account.name}.
    Change them: #{settings}
    Stop digest emails: #{unsubscribe}
    """

    html_footer =
      ~s(<hr><p>You get this digest because of your notification settings in ) <>
        ~s(#{Liquid.escape(scope.account.name)}. <a href="#{Liquid.escape(settings)}">) <>
        ~s(Change them</a> or <a href="#{Liquid.escape(unsubscribe)}">stop digest emails</a>.</p>\n)

    parts =
      "notifications:digest"
      |> EmailTemplates.render(%{
        "account" => %{"name" => scope.account.name},
        "groups" => Enum.map(groups, &group_variables(&1, links))
      })
      |> EmailTemplates.append_footer(footer, html_footer)

    scope.user.email
    |> EmailTemplates.email(parts)
    |> header("List-Unsubscribe", "<#{unsubscribe}>")
    |> header("List-Unsubscribe-Post", "List-Unsubscribe=One-Click")
  end

  defp group_variables(%{kind: kind, count: count, items: items}, links) do
    %{
      "label" => kind.label,
      "count" => count,
      "more" => count - length(items),
      "items" =>
        for item <- items do
          %{
            "title" => item.title,
            "body" => item.body,
            "url" => item.path && links.absolute_url(item.path)
          }
        end
    }
  end
end
