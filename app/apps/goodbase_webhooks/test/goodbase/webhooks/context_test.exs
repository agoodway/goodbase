defmodule GoodBase.Webhooks.ContextTest do
  use GoodBase.DataCase, async: false

  import GoodBase.AccountsFixtures
  import GoodBase.AuthorizationFixtures
  import GoodBase.WebhooksFixtures

  alias GoodBase.Accounts
  alias GoodBase.Accounts.{Impersonation, Scope}
  alias GoodBase.{Authorization, Credentials, ServiceAccounts, TestEnv, Webhooks}
  alias GoodBase.Webhooks.{Delivery, Endpoint, Event, Release, Sender, Signature, Vault}

  @url "https://93.184.215.14/hook"

  setup do
    account = account_fixture()
    admin = scope_with_permissions(account, ["webhooks:view", "webhooks:manage"])
    viewer = scope_with_permissions(account, ["webhooks:view"])
    %{account: account, admin: admin, viewer: viewer}
  end

  defp create!(scope, attrs \\ %{}) do
    {:ok, endpoint} =
      Webhooks.create_endpoint(scope, Map.merge(%{url: @url, event_types: ["example:*"]}, attrs))

    endpoint
  end

  defp deliver_runs do
    Repo.all(
      from r in "runs",
        prefix: "pgflow",
        where: r.flow_slug == "webhook_deliver",
        select: r.input
    )
  end

  describe "permissions and accounts" do
    test "a viewer reads but every write is refused and changes nothing", ctx do
      endpoint = create!(ctx.admin)
      {:ok, event} = Webhooks.emit(ctx.account.id, "example:ping", %{})
      delivery = Repo.get_by!(Delivery, event_id: event.id)

      assert {:ok, [_]} = Webhooks.list_endpoints(ctx.viewer)
      assert {:ok, _} = Webhooks.get_endpoint(ctx.viewer, endpoint.id)
      assert {:ok, [_]} = Webhooks.list_deliveries(ctx.viewer)
      assert {:ok, _} = Webhooks.get_delivery(ctx.viewer, delivery.id)

      for write <- [
            fn ->
              Webhooks.create_endpoint(ctx.viewer, %{url: @url, event_types: ["example:*"]})
            end,
            fn -> Webhooks.update_endpoint(ctx.viewer, endpoint.id, %{description: "x"}) end,
            fn -> Webhooks.delete_endpoint(ctx.viewer, endpoint.id) end,
            fn -> Webhooks.disable_endpoint(ctx.viewer, endpoint.id) end,
            fn -> Webhooks.reveal_secret(ctx.viewer, endpoint.id) end,
            fn -> Webhooks.rotate_secret(ctx.viewer, endpoint.id) end,
            fn -> Webhooks.send_test(ctx.viewer, endpoint.id, "example:ping") end,
            fn -> Webhooks.redeliver(ctx.viewer, delivery.id) end
          ] do
        assert write.() == {:error, :unauthorized}
      end

      assert Repo.get!(Endpoint, endpoint.id) == endpoint
      assert Repo.aggregate(Endpoint, :count) == 1
    end

    test "a member without webhooks:view reads nothing", ctx do
      nobody = scope_with_permissions(ctx.account, [])
      assert Webhooks.list_endpoints(nobody) == {:error, :unauthorized}
      assert Webhooks.list_deliveries(nobody) == {:error, :unauthorized}
    end

    test "another account's ids are not found", ctx do
      other_account = account_fixture()
      other = scope_with_permissions(other_account, ["webhooks:view", "webhooks:manage"])
      endpoint = create!(other)
      {:ok, event} = Webhooks.emit(other_account.id, "example:ping", %{})
      delivery = Repo.get_by!(Delivery, event_id: event.id)

      for call <- [
            fn -> Webhooks.get_endpoint(ctx.admin, endpoint.id) end,
            fn -> Webhooks.update_endpoint(ctx.admin, endpoint.id, %{description: "x"}) end,
            fn -> Webhooks.delete_endpoint(ctx.admin, endpoint.id) end,
            fn -> Webhooks.enable_endpoint(ctx.admin, endpoint.id) end,
            fn -> Webhooks.reveal_secret(ctx.admin, endpoint.id) end,
            fn -> Webhooks.rotate_secret(ctx.admin, endpoint.id) end,
            fn -> Webhooks.send_test(ctx.admin, endpoint.id, "example:ping") end,
            fn -> Webhooks.get_delivery(ctx.admin, delivery.id) end,
            fn -> Webhooks.redeliver(ctx.admin, delivery.id) end,
            fn -> Webhooks.get_endpoint(ctx.admin, "not-a-uuid") end
          ] do
        assert call.() == {:error, :not_found}
      end

      assert {:ok, []} = Webhooks.list_endpoints(ctx.admin)
      assert {:ok, []} = Webhooks.list_deliveries(ctx.admin)
      assert {:ok, []} = Webhooks.list_deliveries(ctx.admin, endpoint_id: endpoint.id)
    end
  end

  describe "endpoints" do
    test "create checks the URL, the types and the cap", ctx do
      assert {:error, changeset} =
               Webhooks.create_endpoint(ctx.admin, %{url: "https://10.0.0.1", event_types: []})

      assert %{url: [_], event_types: [_]} = errors_on(changeset)

      config = Application.get_env(:goodbase_webhooks, GoodBase.Webhooks)
      on_exit(fn -> Application.put_env(:goodbase_webhooks, GoodBase.Webhooks, config) end)

      Application.put_env(
        :goodbase_webhooks,
        GoodBase.Webhooks,
        Keyword.put(config, :max_endpoints, 2)
      )

      create!(ctx.admin)
      create!(ctx.admin)

      assert {:error, changeset} =
               Webhooks.create_endpoint(ctx.admin, %{url: @url, event_types: ["example:*"]})

      assert %{url: ["this account already has 2 endpoints"]} = errors_on(changeset)
    end

    test "create returns the secret; update changes fields and toggles", ctx do
      endpoint = create!(ctx.admin)
      assert "whsec_" <> _ = endpoint.secret
      assert endpoint.account_id == ctx.account.id

      assert {:ok, updated} =
               Webhooks.update_endpoint(ctx.admin, endpoint.id, %{
                 "description" => "Orders",
                 "enabled" => "false"
               })

      assert updated.description == "Orders"
      refute updated.enabled
      assert updated.disabled_reason == :manual

      assert {:ok, %Endpoint{enabled: true, disabled_reason: nil}} =
               Webhooks.update_endpoint(ctx.admin, endpoint.id, %{enabled: true})
    end

    test "enable clears the failing state and sends pending deliveries now", ctx do
      endpoint = create!(ctx.admin)
      {:ok, event} = Webhooks.emit(ctx.account.id, "example:ping", %{})
      delivery = Repo.get_by!(Delivery, event_id: event.id)
      later = DateTime.add(DateTime.utc_now(), 3600)
      Repo.update_all(from(d in Delivery), set: [next_attempt_at: later])
      Webhooks.put_disabled(Repo.reload!(endpoint), :failing)

      Repo.update_all(from(e in Endpoint), set: [failing_since: DateTime.utc_now()])
      before = length(deliver_runs())

      assert {:ok, %Endpoint{enabled: true, failing_since: nil, disabled_reason: nil}} =
               Webhooks.enable_endpoint(ctx.admin, endpoint.id)

      assert DateTime.compare(Repo.reload!(delivery).next_attempt_at, later) == :lt
      assert length(deliver_runs()) == before + 1
      assert List.last(deliver_runs()) == %{"ids" => [delivery.id]}
    end

    test "delete removes the endpoint and its deliveries, not the event", ctx do
      endpoint = create!(ctx.admin)
      {:ok, event} = Webhooks.emit(ctx.account.id, "example:ping", %{})

      assert {:ok, _} = Webhooks.delete_endpoint(ctx.admin, endpoint.id)
      assert Repo.aggregate(Delivery, :count) == 0
      assert Repo.get(Event, event.id)
    end
  end

  describe "secrets" do
    test "rotation keeps the old secret for 24 hours, then only the new one signs", ctx do
      endpoint = create!(ctx.admin)
      first = endpoint.secret

      {:ok, rotated} = Webhooks.rotate_secret(ctx.admin, endpoint.id)
      second = rotated.secret
      refute second == first

      {:ok, revealed} = Webhooks.reveal_secret(ctx.admin, endpoint.id)
      assert revealed.secret == second
      assert revealed.previous_secret == first

      assert DateTime.diff(revealed.previous_secret_expires_at, DateTime.utc_now()) in (24 * 3600 -
                                                                                          60)..(24 *
                                                                                                  3600)

      header =
        Signature.header(
          Sender.secrets(Repo.reload!(rotated), DateTime.utc_now()),
          "id",
          1,
          "b"
        )

      assert Signature.verify(header, first, "id", 1, "b")
      assert Signature.verify(header, second, "id", 1, "b")

      {:ok, _} = Webhooks.rotate_secret(ctx.admin, endpoint.id)
      {:ok, again} = Webhooks.reveal_secret(ctx.admin, endpoint.id)
      assert again.previous_secret == second

      Repo.update_all(from(e in Endpoint),
        set: [previous_secret_expires_at: DateTime.add(DateTime.utc_now(), -1)]
      )

      {:ok, expired} = Webhooks.reveal_secret(ctx.admin, endpoint.id)
      assert expired.previous_secret == nil

      [single] =
        Repo.get!(Endpoint, endpoint.id)
        |> Sender.secrets(DateTime.utc_now())

      assert single == expired.secret
    end
  end

  describe "while impersonating" do
    setup ctx do
      owner = user_fixture()
      account_user_fixture(owner, ctx.account, :owner)
      target = member_with_permissions(ctx.account, ["webhooks:view", "webhooks:manage"])
      token_id = Accounts.session_token_id(Accounts.generate_user_session_token(owner))

      {:ok, row} =
        Impersonation.start(account_scope_fixture(owner, ctx.account), target.id,
          session_token_id: token_id
        )

      {:ok, impersonator, target_au} = Impersonation.check(row, owner)

      {:ok, scope} =
        Scope.for_user(owner)
        |> Scope.impersonate(target_au.user, impersonator)
        |> Authorization.load_scope(ctx.account)

      %{impersonating: scope}
    end

    test "creating, changing the URL, revealing and rotating are refused", ctx do
      endpoint = create!(ctx.admin)
      scope = ctx.impersonating

      assert Webhooks.create_endpoint(scope, %{url: @url, event_types: ["example:*"]}) ==
               {:error, :unauthorized}

      assert Webhooks.update_endpoint(scope, endpoint.id, %{url: "https://93.184.215.15"}) ==
               {:error, :unauthorized}

      assert Webhooks.reveal_secret(scope, endpoint.id) == {:error, :unauthorized}
      assert Webhooks.rotate_secret(scope, endpoint.id) == {:error, :unauthorized}

      assert {:ok, %Endpoint{description: "Note"}} =
               Webhooks.update_endpoint(scope, endpoint.id, %{description: "Note"})

      assert {:ok, %Endpoint{enabled: false}} = Webhooks.disable_endpoint(scope, endpoint.id)
      assert Repo.reload!(endpoint).url == @url
    end
  end

  describe "test sends and redelivery" do
    test "send_test delivers the sample to that endpoint only", ctx do
      endpoint = create!(ctx.admin, %{event_types: ["example:order_paid"]})
      other = create!(ctx.admin, %{event_types: ["example:*"]})

      assert {:ok, %Delivery{} = delivery} =
               Webhooks.send_test(ctx.admin, endpoint.id, "example:ping")

      event = Repo.get!(Event, delivery.event_id)
      assert event.test

      assert Jason.decode!(event.body)["data"] == %{
               "message" => "Hello from the webhooks example"
             }

      assert delivery.endpoint_id == endpoint.id
      refute Repo.get_by(Delivery, endpoint_id: other.id)

      assert Webhooks.send_test(ctx.admin, endpoint.id, "example:nope") ==
               {:error, :unknown_event_type}

      {:ok, _} = Webhooks.disable_endpoint(ctx.admin, endpoint.id)

      assert Webhooks.send_test(ctx.admin, endpoint.id, "example:ping") ==
               {:error, :endpoint_disabled}
    end

    test "redeliver enqueues a manual attempt, not for a disabled endpoint", ctx do
      endpoint = create!(ctx.admin)
      {:ok, event} = Webhooks.emit(ctx.account.id, "example:ping", %{})
      delivery = Repo.get_by!(Delivery, event_id: event.id)

      assert {:ok, _} = Webhooks.redeliver(ctx.admin, delivery.id)
      assert %{"ids" => [delivery.id], "manual" => true} in deliver_runs()

      {:ok, _} = Webhooks.disable_endpoint(ctx.admin, endpoint.id)
      assert Webhooks.redeliver(ctx.admin, delivery.id) == {:error, :endpoint_disabled}
    end
  end

  describe "list_deliveries/2" do
    test "filters and pages", ctx do
      a = create!(ctx.admin, %{event_types: ["example:ping"]})
      b = create!(ctx.admin, %{event_types: ["example:order_paid"]})

      for type <- ["example:ping", "example:ping", "example:ping", "example:order_paid"] do
        {:ok, _} = Webhooks.emit(ctx.account.id, type, %{})
      end

      {:ok, all} = Webhooks.list_deliveries(ctx.admin)
      assert length(all) == 4
      assert [%Delivery{event: %Event{type: "example:order_paid", body: nil}} | _] = all

      {:ok, page1} = Webhooks.list_deliveries(ctx.admin, endpoint_id: a.id, limit: 2)
      assert length(page1) == 2

      {:ok, page2} =
        Webhooks.list_deliveries(ctx.admin,
          endpoint_id: a.id,
          limit: 2,
          after: List.last(page1).id
        )

      assert length(page2) == 1
      assert MapSet.disjoint?(MapSet.new(page1, & &1.id), MapSet.new(page2, & &1.id))

      assert {:ok, [%Delivery{endpoint_id: b_id}]} =
               Webhooks.list_deliveries(ctx.admin, event_type: "example:order_paid")

      assert b_id == b.id
      assert {:ok, []} = Webhooks.list_deliveries(ctx.admin, status: :succeeded)
      assert {:ok, [_, _, _, _]} = Webhooks.list_deliveries(ctx.admin, status: :pending)

      future = DateTime.add(DateTime.utc_now(), 60)
      assert {:ok, []} = Webhooks.list_deliveries(ctx.admin, since: future)
    end

    test "get_delivery loads the body and attempts in order", ctx do
      create!(ctx.admin)
      {:ok, event} = Webhooks.emit(ctx.account.id, "example:ping", %{"x" => 1})
      delivery = Repo.get_by!(Delivery, event_id: event.id)

      for offset <- [10, 0] do
        Repo.insert!(%GoodBase.Webhooks.Attempt{
          delivery_id: delivery.id,
          attempted_at: DateTime.add(DateTime.utc_now(), -offset),
          duration_ms: offset
        })
      end

      {:ok, loaded} = Webhooks.get_delivery(ctx.admin, delivery.id)
      assert loaded.event.body =~ ~s("x":1)
      assert Enum.map(loaded.attempts, & &1.duration_ms) == [10, 0]
    end
  end

  describe "audit" do
    setup do
      original = Application.get_env(:goodbase, GoodBase.Audit)

      Application.put_env(:goodbase, GoodBase.Audit,
        api_key: "test-key",
        base_url: "https://goodaudit.test"
      )

      on_exit(fn ->
        if original,
          do: Application.put_env(:goodbase, GoodBase.Audit, original),
          else: Application.delete_env(:goodbase, GoodBase.Audit)
      end)
    end

    test "writes are recorded, without the secret", ctx do
      endpoint = create!(ctx.admin)
      {:ok, _} = Webhooks.reveal_secret(ctx.admin, endpoint.id)
      {:ok, rotated} = Webhooks.rotate_secret(ctx.admin, endpoint.id)

      entries = audit_entries()

      assert Enum.map(entries, & &1["action"]) |> Enum.sort() ==
               Enum.sort([
                 "webhook_endpoint.created",
                 "webhook_endpoint.secret_revealed",
                 "webhook_endpoint.secret_rotated"
               ])

      assert Enum.all?(entries, &(&1["resource_id"] == endpoint.id))
      json = Jason.encode!(entries)
      refute json =~ endpoint.secret
      refute json =~ rotated.secret
    end

    test "a service account's reveal and rotation name it and its credential", ctx do
      config = Application.get_env(:goodbase, ServiceAccounts, [])

      TestEnv.put_env_on_exit(
        :goodbase,
        ServiceAccounts,
        Keyword.put(config, :external_permissions, ["webhooks:manage"])
      )

      endpoint = create!(ctx.admin)
      service = service_account_fixture(ctx.account, permissions: ["webhooks:manage"])
      {credential, token} = service_account_credential_fixture(service)
      {:ok, %{scope: scope}} = Credentials.authenticate_bearer(token, channel: :api)

      {:ok, _} = Webhooks.reveal_secret(scope, endpoint.id)
      {:ok, _} = Webhooks.rotate_secret(scope, endpoint.id)

      for action <- ["secret_revealed", "secret_rotated"] do
        assert [entry] =
                 Enum.filter(audit_entries(), &(&1["action"] == "webhook_endpoint." <> action))

        assert entry["actor_type"] == "service"
        assert entry["actor_id"] == "service:" <> service.id
        assert entry["resource_id"] == endpoint.id
        assert entry["metadata"]["credential"] == %{"kind" => "api_key", "id" => credential.id}
      end
    end

    defp audit_entries do
      Repo.all(
        from r in "runs",
          prefix: "pgflow",
          where: r.flow_slug == "audit_deliver",
          select: r.input
      )
      |> Enum.map(& &1["entry"])
    end
  end

  test "reencrypt_all moves secrets to the new default cipher", ctx do
    endpoint = create!(ctx.admin)
    original = Application.get_env(:goodbase_webhooks, Vault)
    [default: {cipher, old_opts}] = original[:ciphers]

    new_key = :crypto.strong_rand_bytes(32)

    restart_vault = fn ciphers ->
      Application.put_env(:goodbase_webhooks, Vault, ciphers: ciphers)
      :ok = Supervisor.terminate_child(GoodBase.Webhooks.Supervisor, Vault)
      {:ok, _} = Supervisor.restart_child(GoodBase.Webhooks.Supervisor, Vault)
    end

    on_exit(fn -> restart_vault.(original[:ciphers]) end)

    restart_vault.(
      default: {cipher, tag: "AES.GCM.V2", key: new_key, iv_length: 12},
      retired: {cipher, old_opts}
    )

    raw = fn ->
      %{rows: [[raw]]} =
        Repo.query!("SELECT secret FROM webhook_endpoints WHERE id = $1", [
          Ecto.UUID.dump!(endpoint.id)
        ])

      raw
    end

    assert raw.() =~ "AES.GCM.V1"
    assert Release.reencrypt_all() == 1
    assert raw.() =~ "AES.GCM.V2"
    assert Repo.get!(Endpoint, endpoint.id).secret == endpoint.secret
  end
end
