defmodule GoodBase.AccountProfiles.SystemAssignmentsTest do
  use GoodBase.DataCase, async: false

  import Ecto.Query

  alias GoodBase.{AccountProfiles, AccountProfilesFixtures, Audit, Usage}
  alias GoodBase.AccountProfiles.Alerts.Delivery
  alias GoodBase.AccountProfiles.{Assignment, Command, Profile, Query, Store}
  alias GoodBase.Notifications.Notification

  setup do
    previous_audit = Application.get_env(:goodbase, Audit)

    on_exit(fn ->
      case previous_audit do
        nil -> Application.delete_env(:goodbase, Audit)
        val -> Application.put_env(:goodbase, Audit, val)
      end
    end)

    ctx = AccountProfilesFixtures.install!()

    {:ok, pro} =
      Store.change(%Command{
        action: "create",
        key: "pro",
        label: "Pro",
        values: %{"exports" => 500_000}
      })

    Map.put(ctx, :pro, pro)
  end

  defp enable_audit do
    Application.put_env(:goodbase, Audit,
      api_key: "test-key",
      base_url: "https://goodaudit.test",
      req_options: [plug: fn conn -> Plug.Conn.send_resp(conn, 200, "") end]
    )
  end

  defp audit_entries(action) do
    Repo.all(
      from r in "runs",
        prefix: "pgflow",
        where: r.flow_slug == "audit_deliver",
        order_by: r.started_at,
        select: r.input
    )
    |> Enum.map(& &1["entry"])
    |> Enum.filter(&(&1["action"] == action))
  end

  test "assigns an active profile by key, updates Usage limits immediately, and records history + audit",
       ctx do
    enable_audit()
    now = DateTime.utc_now()

    assert {:ok, %{limit: 100_000}} = Usage.status(ctx.account.id, "exports", now)

    assert {:ok, result} =
             AccountProfiles.assign_system(ctx.account.id, "pro",
               actor: {:system, "payments"},
               reason: "stripe subscription sub_123 active",
               metadata: %{"subscription_id" => "sub_123", "plan_key" => "pro"}
             )

    assert result == %{
             account_id: ctx.account.id,
             profile_id: ctx.pro.id,
             profile_key: "pro",
             changed?: true
           }

    assert Store.profile(ctx.account.id).key == "pro"
    assert {:ok, %{limit: 500_000}} = Usage.status(ctx.account.id, "exports", now)

    assert {:ok, %{total: 1, items: [entry]}} =
             AccountProfiles.query(ctx.operator, %Query{action: "inspect_history"})

    assert entry.payload["action"] == "assign"
    assert entry.payload["actor_type"] == "system"
    assert entry.payload["actor_id"] == "system:payments"
    assert entry.payload["command"]["profile_key"] == "pro"
    assert entry.payload["command"]["reason"] == "stripe subscription sub_123 active"

    assert entry.payload["command"]["metadata"] == %{
             "subscription_id" => "sub_123",
             "plan_key" => "pro"
           }

    assert [audit] = audit_entries("account_profile.assign")
    assert audit["actor_type"] == "system"
    assert audit["actor_id"] == "system:payments"
    assert audit["external_tenant_id"] == ctx.account.id
  end

  test "is a clean idempotent no-op when the account already has that profile", ctx do
    enable_audit()
    opts = [actor: {:system, "payments"}, reason: "stripe sync"]

    assert {:ok, %{changed?: true}} = AccountProfiles.assign_system(ctx.account.id, "pro", opts)
    assignment = Repo.get!(Assignment, ctx.account.id)
    assert assignment.revision == 1

    assert {:ok, %{changed?: false, profile_key: "pro"}} =
             AccountProfiles.assign_system(ctx.account.id, "pro", opts)

    assert Repo.get!(Assignment, ctx.account.id).revision == 1

    assert {:ok, %{total: 1}} =
             AccountProfiles.query(ctx.operator, %Query{action: "inspect_history"})

    assert length(audit_entries("account_profile.assign")) == 1
  end

  test "preserves temporary and permanent operator overrides above the assigned profile", ctx do
    now = DateTime.utc_now()
    expires_at = DateTime.add(now, 3600, :second)

    temp_cmd = %Command{
      action: "set_temporary",
      account_id: ctx.account.id,
      key: "exports",
      value: 999_999,
      reason: "Operator comp",
      expires_at: expires_at
    }

    perm_cmd = %Command{
      action: "set_permanent",
      account_id: ctx.account.id,
      key: "retention",
      value: 365,
      reason: "Compliance contract"
    }

    for cmd <- [temp_cmd, perm_cmd] do
      assert {:ok, preview} = AccountProfiles.preview(ctx.operator, cmd)
      assert {:ok, _} = AccountProfiles.apply_change(ctx.operator, cmd, preview.token)
    end

    assert {:ok, %{changed?: true}} =
             AccountProfiles.assign_system(ctx.account.id, "pro",
               actor: {:system, "payments"},
               reason: "plan changed"
             )

    assert {:ok, %{value: 999_999, source: :temporary}} =
             AccountProfiles.resolve(ctx.account.id, "exports", now)

    assert {:ok, %{value: 365, source: :permanent}} =
             AccountProfiles.resolve(ctx.account.id, "retention", now)

    assert {:ok, %{value: 500_000, source: :profile_file}} =
             AccountProfiles.resolve(
               ctx.account.id,
               "exports",
               DateTime.add(expires_at, 1, :second)
             )
  end

  test "rejects invalid actors, reasons, metadata, accounts, and inactive or unknown profiles",
       ctx do
    valid = [actor: {:system, "payments"}, reason: "sync"]

    assert {:error, :invalid_account} = AccountProfiles.assign_system("not-a-uuid", "pro", valid)

    assert {:error, :invalid_account} =
             AccountProfiles.assign_system(Ecto.UUID.generate(), "pro", valid)

    assert {:error, :not_found} = AccountProfiles.assign_system(ctx.account.id, "missing", valid)
    assert {:error, :not_found} = AccountProfiles.assign_system(ctx.account.id, " ", valid)

    for bad_actor <- [
          ctx.operator,
          ctx.impersonated,
          {:user, "payments"},
          {:system, ""},
          {:system, "Payments"},
          {:service, Ecto.UUID.generate()}
        ] do
      assert {:error, :invalid_actor} =
               AccountProfiles.assign_system(ctx.account.id, "pro",
                 actor: bad_actor,
                 reason: "sync"
               )
    end

    assert {:error, :invalid_reason} =
             AccountProfiles.assign_system(ctx.account.id, "pro",
               actor: {:system, "payments"},
               reason: "   "
             )

    assert {:error, :invalid_reason} =
             AccountProfiles.assign_system(ctx.account.id, "pro",
               actor: {:system, "payments"},
               reason: String.duplicate("a", 256)
             )

    assert {:error, :invalid_metadata} =
             AccountProfiles.assign_system(ctx.account.id, "pro",
               actor: {:system, "payments"},
               reason: "sync",
               metadata: %{atom_key: "nope"}
             )

    {:ok, _} = Store.change(%Command{action: "archive", profile_id: ctx.pro.id})

    assert {:error, :inactive_profile} =
             AccountProfiles.assign_system(ctx.account.id, "pro", valid)

    Repo.update!(Ecto.Changeset.change(Repo.get!(Profile, ctx.custom.id), state: "orphaned"))

    assert {:error, :inactive_profile} =
             AccountProfiles.assign_system(ctx.account.id, "custom", valid)
  end

  test "composes inside an outer transaction and rolls back atomically on failure", ctx do
    enable_audit()

    assert {:error, :billing_failed} =
             Repo.transact(fn ->
               assert {:ok, %{changed?: true}} =
                        AccountProfiles.assign_system(ctx.account.id, "pro",
                          actor: {:system, "payments"},
                          reason: "checkout completed"
                        )

               {:error, :billing_failed}
             end)

    assert is_nil(Repo.get(Assignment, ctx.account.id))
    assert Store.profile(ctx.account.id).key == "standard"

    assert {:ok, %{total: 0}} =
             AccountProfiles.query(ctx.operator, %Query{action: "inspect_history"})

    assert audit_entries("account_profile.assign") == []
  end

  test "invalidates an in-flight operator preview for the account", ctx do
    cmd = %Command{action: "assign", account_id: ctx.account.id, profile_id: ctx.custom.id}
    assert {:ok, preview} = AccountProfiles.preview(ctx.operator, cmd)

    assert {:ok, %{changed?: true}} =
             AccountProfiles.assign_system(ctx.account.id, "pro",
               actor: {:system, "payments"},
               reason: "webhook arrived mid-preview"
             )

    assert {:error, :stale_preview} =
             AccountProfiles.apply_change(ctx.operator, cmd, preview.token)
  end

  test "clear_system_assignment falls back to default, triggers alerts, and is idempotent", ctx do
    alert_cmd = %Command{
      action: "update_alert_policy",
      value: %{"assignment" => true, "recipients" => ["admins"]}
    }

    assert {:ok, preview} = AccountProfiles.preview(ctx.operator, alert_cmd)
    assert {:ok, _} = AccountProfiles.apply_change(ctx.operator, alert_cmd, preview.token)

    opts = [actor: {:service, "payments"}, reason: "subscription ended"]

    assert {:ok, %{changed?: false, profile_id: nil}} =
             AccountProfiles.clear_system_assignment(ctx.account.id, opts)

    assert {:ok, %{changed?: true}} =
             AccountProfiles.assign_system(ctx.account.id, "pro",
               actor: {:service, "payments"},
               reason: "subscription active"
             )

    assert {:ok, %{changed?: true, profile_id: nil}} =
             AccountProfiles.clear_system_assignment(ctx.account.id, opts)

    assert is_nil(Repo.get(Assignment, ctx.account.id))
    assert Store.profile(ctx.account.id).key == "standard"

    assert {:ok, %{changed?: false, profile_id: nil}} =
             AccountProfiles.clear_system_assignment(ctx.account.id, opts)

    Delivery.run(DateTime.utc_now())

    assert Repo.exists?(
             from n in Notification,
               where:
                 n.account_id == ^ctx.account.id and
                   n.kind == "account_profiles:changes"
           )
  end
end
