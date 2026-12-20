defmodule GoodBase.Webhooks.Inbound.GrantTest do
  use GoodBase.DataCase, async: true

  import GoodBase.AccountsFixtures
  import GoodBase.InboundWebhooksFixtures

  alias GoodBase.Repo
  alias GoodBase.Webhooks.Inbound.{Endpoint, Event, Grant}
  alias GoodBase.Webhooks.Retention

  setup do
    account = account_fixture()
    endpoint = inbound_endpoint_fixture(account_id: account.id)
    service = inbound_service_account_fixture(account.id)
    %{account: account, endpoint: endpoint, service: service}
  end

  # Each case runs in a savepoint so the sandbox transaction survives the error.
  defp rejected(constraint, fun) do
    Repo.transaction(fn ->
      error = assert_raise Ecto.ConstraintError, fun
      assert error.constraint == constraint
      Repo.rollback(:expected)
    end)
  end

  test "an endpoint points at its grant and events keep the one they were accepted under", ctx do
    first = inbound_grant_fixture(ctx.endpoint, ctx.service)
    event = inbound_event_fixture(ctx.endpoint, grant_id: first.id)
    second = inbound_grant_fixture(ctx.endpoint, ctx.service)

    assert first.id != second.id
    assert Repo.get!(Endpoint, ctx.endpoint.id).current_grant_id == second.id
    assert Repo.get!(Event, event.id).grant_id == first.id
    assert Grant.active?(first)
  end

  test "the database rejects grants that cross accounts or endpoints", ctx do
    other = account_fixture()
    other_service = inbound_service_account_fixture(other.id)
    other_endpoint = inbound_endpoint_fixture(account_id: other.id)
    installation = inbound_endpoint_fixture()

    # Service account from another account.
    rejected("inbound_webhook_grants_service_account_id_fkey", fn ->
      inbound_grant_fixture(ctx.endpoint, other_service, current: false)
    end)

    # Grant claiming another account than its endpoint's.
    rejected("inbound_webhook_grants_endpoint_id_fkey", fn ->
      inbound_grant_fixture(ctx.endpoint, other_service, account_id: other.id, current: false)
    end)

    # Installation endpoints cannot carry grants.
    rejected("inbound_webhook_grants_endpoint_id_fkey", fn ->
      inbound_grant_fixture(installation, ctx.service, account_id: ctx.account.id, current: false)
    end)

    grant = inbound_grant_fixture(ctx.endpoint, ctx.service, current: false)

    # Pointing another endpoint, or another endpoint's event, at this grant.
    rejected("inbound_webhook_endpoints_current_grant_id_fkey", fn ->
      other_endpoint |> Ecto.Changeset.change(current_grant_id: grant.id) |> Repo.update!()
    end)

    rejected("inbound_webhook_events_grant_id_fkey", fn ->
      inbound_event_fixture(other_endpoint, grant_id: grant.id)
    end)

    # Empty ceilings and half-recorded revocations.
    rejected("inbound_webhook_grants_valid_check", fn ->
      inbound_grant_fixture(ctx.endpoint, ctx.service, permissions: [])
    end)

    rejected("inbound_webhook_grants_valid_check", fn ->
      grant
      |> Ecto.Changeset.change(revoked_at: DateTime.utc_now())
      |> Repo.update!()
    end)
  end

  test "deleting an endpoint removes its current and historical grants and events", ctx do
    old = inbound_grant_fixture(ctx.endpoint, ctx.service)
    inbound_event_fixture(ctx.endpoint, grant_id: old.id)
    current = inbound_grant_fixture(ctx.endpoint, ctx.service)
    inbound_event_fixture(ctx.endpoint, grant_id: current.id)

    Repo.delete!(Repo.get!(Endpoint, ctx.endpoint.id))

    refute Repo.get(Grant, old.id)
    refute Repo.get(Grant, current.id)
    assert Repo.aggregate(Event, :count) == 0
  end

  test "deleting the account removes its service accounts, grants and events together", ctx do
    grant = inbound_grant_fixture(ctx.endpoint, ctx.service)
    inbound_event_fixture(ctx.endpoint, grant_id: grant.id)

    Repo.delete!(ctx.account)

    refute Repo.get(Grant, grant.id)
    refute Repo.get(Endpoint, ctx.endpoint.id)
    assert Repo.aggregate(Event, :count) == 0
  end

  test "retention deletes old events while their grants stay on record", ctx do
    grant = inbound_grant_fixture(ctx.endpoint, ctx.service)
    old = DateTime.add(DateTime.utc_now(), -400, :day)
    inbound_event_fixture(ctx.endpoint, grant_id: grant.id, received_at: old)

    Retention.run()

    assert Repo.aggregate(Event, :count) == 0
    assert Repo.get(Grant, grant.id)
  end

  test "legacy endpoints and events keep null references", ctx do
    legacy = inbound_endpoint_fixture()
    event = inbound_event_fixture(legacy)

    assert Repo.get!(Endpoint, legacy.id).current_grant_id == nil
    assert Repo.get!(Event, event.id).grant_id == nil
    assert Repo.get!(Endpoint, ctx.endpoint.id).current_grant_id == nil
  end
end
