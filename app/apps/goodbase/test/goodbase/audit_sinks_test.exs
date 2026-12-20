defmodule GoodBase.AuditSinksTest do
  use GoodBase.DataCase, async: false
  import GoodBase.AccountsFixtures
  alias GoodBase.{Audit, Credentials, TestEnv}

  defmodule Async do
    def enabled?, do: true
    def mode, do: :async

    def deliver(entry) do
      send(self(), {:async, entry})
      :ok
    end
  end

  def enabled?, do: true
  def mode, do: :sync

  def deliver(%{"action" => action}) when action in ["fail", "user.password_reset"],
    do: {:error, :failed}

  def deliver(entry) do
    send(self(), {:sync, entry, Repo.in_transaction?()})
    :ok
  end

  test "synchronous failure rolls back password reset and suppresses telemetry" do
    user = user_fixture()
    TestEnv.put_env_on_exit(:goodbase, Audit, sinks: [__MODULE__])
    event = [:goodbase, :accounts, :user_password_updated]
    ref = :telemetry_test.attach_event_handlers(self(), [event])

    assert_raise RuntimeError, fn ->
      GoodBase.Accounts.reset_user_password(user, %{password: "valid password 123"})
    end

    refute Repo.reload!(user).hashed_password
    refute_received {^event, ^ref, _, _}
  end

  test "a service account key acts as its service account, in that account's tenant" do
    account = account_fixture()
    service = service_account_fixture(account)
    {key, token} = service_account_credential_fixture(service)
    {:ok, %{scope: scope}} = Credentials.authenticate_bearer(token, channel: :api)
    TestEnv.put_env_on_exit(:goodbase, Audit, sinks: [__MODULE__])
    :ok = Audit.log(scope, "job.started", {"job", 1})

    assert_received {:sync, %{"actor_type" => "service"} = entry, false}
    assert entry["actor_id"] == "service:" <> service.id
    assert entry["external_tenant_id"] == account.id
    assert entry["metadata"]["credential"] == %{"kind" => "api_key", "id" => key.id}
  end

  test "an admin key is an API key actor without a tenant" do
    {key, _token} = admin_api_key_fixture()
    TestEnv.put_env_on_exit(:goodbase, Audit, sinks: [__MODULE__])
    :ok = Audit.log(key, "job.started", {"job", 1})

    assert_received {:sync, %{"actor_type" => "api_key"} = entry, false}
    assert entry["actor_id"] == "api_key:" <> key.id
    refute Map.has_key?(entry, "external_tenant_id")
  end

  test "dispatches only to registered sinks and supports service actors" do
    TestEnv.put_env_on_exit(:goodbase, Audit, sinks: [__MODULE__, Async])

    assert {:ok, :ok} =
             Repo.transaction(fn ->
               Audit.log({:service, "worker", "tenant"}, "run", {"job", 1})
             end)

    assert_received {:sync, %{"actor_id" => "service:worker", "external_tenant_id" => "tenant"},
                     true}

    input =
      Repo.one!(
        from r in "runs", prefix: "pgflow", where: r.flow_slug == "audit_deliver", select: r.input
      )

    assert input["sink"] == Atom.to_string(Async)
    Audit.DeliverJob.run(input)
    assert_received {:async, %{"actor_type" => "service"}}

    assert_raise ArgumentError, fn ->
      Audit.DeliverJob.run(%{input | "sink" => "Elixir.UnknownSink"})
    end

    assert_raise RuntimeError, fn ->
      Repo.transaction(fn -> Audit.log({:system, "cron"}, "fail", {"job", 1}) end)
    end
  end

  test "emits only safe metadata after commit even with no sinks" do
    TestEnv.put_env_on_exit(:goodbase, Audit, sinks: [])
    event = [:goodbase, :audit, :logged]
    ref = :telemetry_test.attach_event_handlers(self(), [event])

    Repo.transaction(fn ->
      Audit.log({:system, "cron", "tenant"}, "run", {"job", 1},
        metadata: %{"detail" => "private"}
      )

      refute_received {^event, _, _, _}
    end)

    assert_received {^event, ^ref, _,
                     %{enabled_sinks_count: 0, external_tenant_id: "tenant"} = meta}

    refute Map.has_key?(meta, :metadata)
  end
end
