defmodule GoodBase.Notifications.SchemaTest do
  use GoodBase.DataCase, async: true

  import GoodBase.AccountsFixtures

  setup do
    account = account_fixture()
    user = user_fixture()
    %{account: account, user: user}
  end

  defp row(ctx, attrs) do
    Map.merge(
      %{
        id: Ecto.UUID.bingenerate(),
        account_id: Ecto.UUID.dump!(ctx.account.id),
        user_id: Ecto.UUID.dump!(ctx.user.id),
        kind: "fixture:ping",
        in_app: "immediate",
        email: "immediate"
      },
      attrs
    )
  end

  defp insert(ctx, attrs) do
    Repo.insert_all("notifications", [row(ctx, attrs)])
  end

  test "accepts a valid row", ctx do
    assert {1, _} = insert(ctx, %{})
  end

  test "rejects both channels off", ctx do
    assert_raise Postgrex.Error, ~r/notifications_deliveries_check/, fn ->
      insert(ctx, %{in_app: "off", email: "off"})
    end
  end

  test "rejects an email marker on a digest row", ctx do
    assert_raise Postgrex.Error, ~r/notifications_immediate_email_markers/, fn ->
      insert(ctx, %{email: "digest", email_sent_at: DateTime.utc_now()})
    end
  end

  test "rejects a subject type without an id", ctx do
    assert_raise Postgrex.Error, ~r/notifications_subject_pair/, fn ->
      insert(ctx, %{subject_type: "invoice"})
    end
  end

  test "rejects a kind without a prefix", ctx do
    assert_raise Postgrex.Error, ~r/notifications_kind_check/, fn ->
      insert(ctx, %{kind: "ping"})
    end
  end

  test "dedupe key is unique per account, user and kind; nil keys are not", ctx do
    assert {1, _} = insert(ctx, %{dedupe_key: "k"})

    assert_raise Postgrex.Error, ~r/notifications_dedupe_index/, fn ->
      insert(ctx, %{dedupe_key: "k"})
    end

    assert {1, _} = insert(ctx, %{})
    assert {1, _} = insert(ctx, %{})
  end

  test "the deliver job's flow is compiled" do
    assert {:ok, _run_id} = PgFlow.enqueue(GoodBase.Notifications.DeliverJob, %{"ids" => []})
  end

  test "the digest jobs' flows are compiled" do
    assert {:ok, _} = PgFlow.enqueue(GoodBase.Notifications.DigestJob, %{})
    assert {:ok, _} = PgFlow.enqueue(GoodBase.Notifications.SendDigestJob, %{})
  end

  describe "notification_digest_schedules" do
    defp insert_schedule(ctx, attrs) do
      Repo.insert_all("notification_digest_schedules", [
        Map.merge(
          %{
            id: Ecto.UUID.bingenerate(),
            account_id: Ecto.UUID.dump!(ctx.account.id),
            user_id: Ecto.UUID.dump!(ctx.user.id),
            cadence: "weekdays",
            send_time: ~T[07:00:00],
            time_zone: "Etc/UTC",
            next_send_at: DateTime.utc_now(),
            inserted_at: DateTime.utc_now(),
            updated_at: DateTime.utc_now()
          },
          attrs
        )
      ])
    end

    test "accepts a valid row with weekday 1 and enabled by default", ctx do
      assert {1, _} = insert_schedule(ctx, %{})

      assert [[1, true]] =
               Repo.query!("SELECT weekday, enabled FROM notification_digest_schedules").rows
    end

    for {name, attrs, constraint} <- [
          {"an unknown cadence", %{cadence: "hourly"}, "cadence_check"},
          {"weekday 8", %{weekday: 8}, "weekday_check"},
          {"a send time off the quarter hour", %{send_time: ~T[07:10:00]}, "send_time_check"},
          {"seconds in the send time", %{send_time: ~T[07:15:30]}, "send_time_check"},
          {"an empty time zone", %{time_zone: ""}, "time_zone_check"}
        ] do
      test "rejects #{name}", ctx do
        assert_raise Postgrex.Error,
                     ~r/notification_digest_schedules_#{unquote(constraint)}/,
                     fn -> insert_schedule(ctx, unquote(Macro.escape(attrs))) end
      end
    end

    test "allows one schedule per account and user", ctx do
      assert {1, _} = insert_schedule(ctx, %{})

      assert_raise Postgrex.Error, ~r/account_id_user_id/, fn -> insert_schedule(ctx, %{}) end

      other = account_fixture()
      assert {1, _} = insert_schedule(ctx, %{account_id: Ecto.UUID.dump!(other.id)})
    end
  end
end
