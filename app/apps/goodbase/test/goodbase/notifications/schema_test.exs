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
end
