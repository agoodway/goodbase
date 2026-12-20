defmodule GoodBase.Webhooks.Inbound.AuthorityTest do
  use GoodBase.DataCase, async: false

  import GoodBase.AccountsFixtures
  import GoodBase.InboundWebhooksFixtures
  alias GoodBase.Accounts.Scope
  alias GoodBase.{Repo, TestEnv}
  alias GoodBase.Webhooks.Inbound
  alias GoodBase.Webhooks.Inbound.{Authority, Event, Example, ProcessJob}

  setup do
    TestEnv.put_env_on_exit(:goodbase_webhooks, Inbound, handlers: [Example])
    %{scope: Scope.for_user(superadmin_fixture()), endpoint: inbound_endpoint_fixture()}
  end

  test "ownership attributes are rejected on create and update", %{scope: scope, endpoint: ep} do
    for key <- [
          :plugin_id,
          :plugin_generation,
          "plugin_activation",
          "plugin_capability",
          "plugin_contract_id"
        ] do
      attrs = Map.put(%{name: "Forged", handler: "example"}, key, "fake")
      assert {:error, %Ecto.Changeset{}} = Inbound.create_endpoint(scope, attrs)
      assert {:error, %Ecto.Changeset{}} = Inbound.update_endpoint(scope, ep.id, attrs)
    end
  end

  test "a rotation after verification fences storage and challenge success", %{
    scope: scope,
    endpoint: ep
  } do
    assert {:ok, verified} = Authority.capture(ep)
    assert {:ok, _} = Inbound.rotate_secret(scope, ep.id)
    assert {:error, :endpoint_changed} = Inbound.record_event(verified, %{raw_body: "{}"})
    refute Inbound.confirm_challenge(verified) == {:ok, :ok}
    assert Repo.aggregate(Event, :count) == 0
  end

  test "an explicit handler cannot adopt a removed plugin's endpoint or event", %{
    scope: scope,
    endpoint: ep
  } do
    ownership = %{
      plugin_activation: "installation",
      plugin_id: "gone",
      plugin_contract_id: "retired",
      plugin_capability: "receive"
    }

    ep = ep |> Ecto.Changeset.change(ownership) |> Repo.update!()

    event =
      ep
      |> inbound_event_fixture()
      |> Ecto.Changeset.change(Map.put(ownership, :plugin_generation, Ecto.UUID.generate()))
      |> Repo.update!()

    assert {:error, :stale_binding} = Authority.capture(ep)
    assert {:error, :endpoint_changed} = Inbound.record_event(ep, %{raw_body: "{}"})
    assert {:ok, _} = Inbound.disable_endpoint(scope, ep.id)
    assert {:error, :handler_ineligible} = Inbound.enable_endpoint(scope, ep.id)
    assert {:error, :handler_ineligible} = Inbound.replay_event(scope, event.id)
    assert %{"failed" => 1} = ProcessJob.run(%{"ids" => [event.id]})
    assert %{status: :failed, last_error: ":stale_binding"} = Repo.get!(Event, event.id)
  end
end
