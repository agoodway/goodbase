defmodule GoodBase.PgFlow.TelemetryTest do
  use GoodBase.DataCase, async: false
  use Mimic

  import GoodBase.AccountsFixtures

  alias GoodBase.Hooks.DeliverJob, as: HookJob
  alias GoodBase.Notifications
  alias GoodBase.Notifications.{DeliverJob, Notification}
  alias GoodBase.PgFlow.Telemetry
  alias PgFlow.Schema.Run

  @enqueue [:goodbase, :jobs, :enqueue]
  @start [:goodbase, :jobs, :perform, :start]
  @stop [:goodbase, :jobs, :perform, :stop]
  @exception [:goodbase, :jobs, :perform, :exception]

  setup do
    ref = :telemetry_test.attach_event_handlers(self(), [@enqueue, @start, @stop, @exception])
    on_exit(fn -> :telemetry.detach(ref) end)
    %{ref: ref}
  end

  test "hook run identity is provisional and rejected attempts have normal job spans", %{ref: ref} do
    assert {:error, id} =
             Repo.transaction(fn ->
               {:ok, id} = Telemetry.enqueue(HookJob, %{"private" => "sentinel"})
               assert_received {@enqueue, ^ref, _, %{label: :hooks_deliver, run_id: ^id}}
               assert Repo.get!(Run, id)
               Repo.rollback(id)
             end)

    refute Repo.get(Run, id)

    spans =
      for n <- 1..2 do
        assert %{"outcome" => "rejected"} =
                 HookJob.perform(%{"private" => "sentinel"}, context(id, n))

        assert_received {@start, ^ref, _,
                         %{label: :hooks_deliver, run_id: ^id, attempt: ^n} = metadata}

        assert_received {@stop, ^ref, _, ^metadata}
        refute inspect(metadata) =~ "sentinel"
        metadata.telemetry_span_context
      end

    assert length(Enum.uniq(spans)) == 2
  end

  test "enqueue preserves input and result and emits only the normalized run identity", %{
    ref: ref
  } do
    id = Ecto.UUID.generate()
    result = {:ok, String.upcase(id)}
    input = %{"private" => "input canary"}
    expect(PgFlow, :enqueue, fn DeliverJob, ^input -> result end)

    assert Telemetry.enqueue(DeliverJob, input) == result
    assert_received {@enqueue, ^ref, %{count: 1}, metadata}
    assert metadata == %{label: :notification_deliver, result: :ok, run_id: id}
  end

  test "enqueue preserves failures without exposing the reason", %{ref: ref} do
    error = {:error, {:private, "error canary"}}
    expect(PgFlow, :enqueue, fn _, _ -> error end)
    expect(PgFlow, :enqueue, fn _, _ -> raise "exception canary" end)
    expect(PgFlow, :enqueue, fn _, _ -> throw(error) end)
    expect(PgFlow, :enqueue, fn _, _ -> exit(error) end)

    assert Telemetry.enqueue(DeliverJob, %{}) == error
    assert_raise RuntimeError, "exception canary", fn -> Telemetry.enqueue(DeliverJob, %{}) end
    assert catch_throw(Telemetry.enqueue(DeliverJob, %{})) == error
    assert catch_exit(Telemetry.enqueue(DeliverJob, %{})) == error

    for result <- [:error, :exception, :throw, :exit] do
      assert_received {@enqueue, ^ref, %{count: 1}, metadata}
      assert metadata == %{label: :notification_deliver, result: result}
    end
  end

  test "delivery attempts have distinct spans and share the enqueue ID", %{ref: ref} do
    input = %{"ids" => [], "private" => "input canary"}
    assert {:ok, id} = Telemetry.enqueue(DeliverJob, input)
    assert_received {@enqueue, ^ref, _, %{run_id: ^id}}

    spans =
      for attempt <- [1, 2] do
        ctx = context(id, attempt)
        assert DeliverJob.perform(input, ctx) == %{}
        assert_received {@start, ^ref, _, %{telemetry_span_context: span} = metadata}
        assert_received {@stop, ^ref, %{duration: duration}, ^metadata}
        assert duration >= 0

        assert metadata == %{
                 label: :notification_deliver,
                 run_id: id,
                 task_index: 0,
                 attempt: attempt,
                 telemetry_span_context: span
               }

        span
      end

    assert [first, second] = spans
    assert first != second
    refute_received {@exception, ^ref, _, _}
  end

  test "returned errors are normal stops and never become metadata", %{ref: ref} do
    result = {:error, "output canary"}
    assert Telemetry.perform(DeliverJob, context(), fn -> result end) == result
    assert_received {@start, ^ref, _, metadata}
    assert_received {@stop, ^ref, _, ^metadata}
    refute_received {@exception, ^ref, _, _}
  end

  test "exceptions, throws and exits keep the original failure private", %{ref: ref} do
    ctx = context()
    error = {:private, "failure canary"}

    assert_raise FunctionClauseError, fn -> DeliverJob.perform(%{"secret" => error}, ctx) end
    assert catch_throw(Telemetry.perform(DeliverJob, ctx, fn -> throw(error) end)) == error
    assert catch_exit(Telemetry.perform(DeliverJob, ctx, fn -> exit(error) end)) == error

    for kind <- [:error, :throw, :exit] do
      assert_received {@start, ^ref, _, metadata}
      assert_received {@exception, ^ref, %{duration: _}, terminal}
      assert terminal == Map.merge(metadata, %{kind: kind, reason: :redacted, stacktrace: []})
    end

    refute_received {@stop, ^ref, _, _}
  end

  test "without listeners the caller receives the original error and stack", %{ref: ref} do
    :ok = :telemetry.detach(ref)
    assert DeliverJob.perform(%{"ids" => []}, context()) == %{}

    try do
      DeliverJob.perform(%{"private" => "input canary"}, context())
      flunk("expected delivery to fail")
    rescue
      FunctionClauseError ->
        assert [{DeliverJob, :run, [%{"private" => "input canary"}], _} | _] = __STACKTRACE__
    end
  end

  test "invalid context fields cannot expose arbitrary terms or prevent execution", %{ref: ref} do
    ctx = context("invalid run id")
    assert :ok = Telemetry.perform(DeliverJob, ctx, fn -> :ok end)
    assert_received {@start, ^ref, _, %{run_id: nil}}
    assert_received {@stop, ^ref, _, %{run_id: nil}}

    assert :ok = Telemetry.perform(DeliverJob, %{ctx | attempt: "private"}, fn -> :ok end)
    refute_received {@start, ^ref, _, _}
  end

  describe "notification transactions" do
    setup do
      account = account_fixture()
      user = user_fixture()
      account_user_fixture(user, account, :member)
      %{account: account, user: user}
    end

    test "disabled workers still allow the unchanged delivery input to be queued", ctx do
      refute GoodBase.PgFlow.enabled?()
      assert {:ok, 1} = notify(ctx)
      assert_received {@enqueue, _, _, %{run_id: id, result: :ok, label: :notification_deliver}}
      notification = Repo.get_by!(Notification, account_id: ctx.account.id)
      assert Repo.get!(Run, id).input == %{"ids" => [notification.id]}

      assert {:ok, 0} = Notifications.notify(ctx.account.id, "fixture:ping", [])
      refute_received {@enqueue, _, _, _}
      refute_received {@start, _, _, _}
    end

    test "enqueue is synchronous and the caller can still roll back both rows", ctx do
      assert {:error, id} =
               Repo.transaction(fn ->
                 assert {:ok, 1} = notify(ctx)
                 assert_received {@enqueue, _, _, %{run_id: id}}
                 assert Repo.get!(Run, id)
                 Repo.rollback(id)
               end)

      refute Repo.get(Run, id)
      refute Repo.get_by(Notification, account_id: ctx.account.id)
      refute_received {@start, _, _, _}
    end

    test "a failed enqueue still raises and rolls back notification insertion", ctx do
      expect(PgFlow, :enqueue, fn DeliverJob, _ -> {:error, :unavailable} end)

      assert_raise RuntimeError, "notification delivery not enqueued: :unavailable", fn ->
        notify(ctx)
      end

      assert_received {@enqueue, _, _, %{result: :error}}
      refute Repo.get_by(Notification, account_id: ctx.account.id)
    end
  end

  defp notify(ctx), do: Notifications.notify(ctx.account.id, "fixture:ping", [ctx.user.id])

  defp context(id \\ Ecto.UUID.generate(), attempt \\ 1) do
    PgFlow.Context.new(
      run_id: id,
      step_slug: :private_step,
      task_index: 0,
      attempt: attempt,
      repo: Repo,
      flow_input: %{"private" => "flow input canary"}
    )
  end
end
