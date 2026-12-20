defmodule GoodBase.FeatureFlagsTest do
  use GoodBase.DataCase, async: true

  import GoodBase.AccountsFixtures

  alias Ecto.Adapters.SQL.Sandbox
  alias GoodBase.Accounts.Scope
  alias GoodBase.{Cache, FeatureFlags}
  alias Nebulex.Event.CacheEntryEvent

  describe "enabled?/1" do
    test "is false for a flag that does not exist" do
      refute FeatureFlags.enabled?(:missing)
      refute FeatureFlags.enabled?("missing")
    end

    test "follows the stored state, by atom or string name" do
      {:ok, flag} = FeatureFlags.create_flag(%{name: "new_checkout"})
      refute FeatureFlags.enabled?(:new_checkout)

      {:ok, _flag} = FeatureFlags.set_enabled(flag, true)
      assert FeatureFlags.enabled?(:new_checkout)
      assert FeatureFlags.enabled?("new_checkout")
      refute FeatureFlags.enabled?(:new_checkou)

      {:ok, _flag} = FeatureFlags.delete_flag(flag)
      refute FeatureFlags.enabled?(:new_checkout)
    end
  end

  describe "enabled?/2 with an account" do
    setup do
      %{listed: account_fixture(), other: account_fixture()}
    end

    test "an off flag is on only for the accounts on its list", %{listed: listed, other: other} do
      {:ok, flag} = FeatureFlags.create_flag(%{name: "beta"})
      {:ok, _account} = FeatureFlags.add_account(flag, listed)

      assert FeatureFlags.enabled?(:beta, listed)
      assert FeatureFlags.enabled?(:beta, %Scope{account: listed})
      refute FeatureFlags.enabled?(:beta, other)
      refute FeatureFlags.enabled?(:beta)
      refute FeatureFlags.enabled?(:beta, %Scope{account: nil})

      :ok = FeatureFlags.remove_account(flag, listed.id)
      refute FeatureFlags.enabled?(:beta, listed)
    end

    test "an on flag is on for every account", %{other: other} do
      {:ok, _flag} = FeatureFlags.create_flag(%{name: "beta", enabled: true})
      assert FeatureFlags.enabled?(:beta, other)
    end

    test "another flag's list does not count", %{listed: listed} do
      {:ok, _beta} = FeatureFlags.create_flag(%{name: "beta"})
      {:ok, gamma} = FeatureFlags.create_flag(%{name: "gamma"})
      {:ok, _account} = FeatureFlags.add_account(gamma, listed)

      refute FeatureFlags.enabled?(:beta, listed)
    end

    test "adding twice keeps one entry, and list_flags counts it", %{listed: listed} do
      {:ok, flag} = FeatureFlags.create_flag(%{name: "beta"})
      {:ok, _account} = FeatureFlags.add_account(flag, listed)
      {:ok, _account} = FeatureFlags.add_account(flag, listed)

      assert [%{id: id}] = FeatureFlags.list_flag_accounts(flag)
      assert id == listed.id
      assert [%{account_count: 1}] = FeatureFlags.list_flags()
    end

    test "adding to a flag deleted meanwhile is an error", %{listed: listed} do
      {:ok, flag} = FeatureFlags.create_flag(%{name: "beta"})
      {:ok, _flag} = FeatureFlags.delete_flag(flag)

      assert {:error, %Ecto.Changeset{}} = FeatureFlags.add_account(flag, listed)
    end
  end

  describe "create_flag/1" do
    test "rejects names code could not check as an atom literal" do
      for name <- ["New_checkout", "1st", "new-checkout", "new checkout", ""] do
        assert {:error, changeset} = FeatureFlags.create_flag(%{name: name})
        assert errors_on(changeset)[:name], "expected #{inspect(name)} to be rejected"
      end
    end

    test "rejects a duplicate name" do
      {:ok, _flag} = FeatureFlags.create_flag(%{name: "beta"})
      assert {:error, changeset} = FeatureFlags.create_flag(%{name: " beta "})
      assert "has already been taken" in errors_on(changeset).name
    end
  end

  test "switching or deleting a flag deleted meanwhile is an error, not a crash" do
    {:ok, flag} = FeatureFlags.create_flag(%{name: "gone"})
    {:ok, _flag} = FeatureFlags.delete_flag(flag)

    assert {:error, %Ecto.Changeset{}} = FeatureFlags.set_enabled(flag, true)
    assert {:error, %Ecto.Changeset{}} = FeatureFlags.delete_flag(flag)
  end

  describe "caching" do
    setup do
      cache = Module.concat(__MODULE__, :"Cache#{System.unique_integer([:positive])}")
      start_supervised!({Cache, name: cache, bypass_mode: false})
      %{cache: cache, primary: Module.concat(cache, Primary)}
    end

    defp count_repo_queries(fun) do
      caller = self()
      counter = :counters.new(1, [])
      handler_id = {__MODULE__, make_ref()}

      :ok =
        :telemetry.attach(
          handler_id,
          [:goodbase, :repo, :query],
          fn _event, _measurements, _metadata, {pid, cnt} ->
            if self() == pid, do: :counters.add(cnt, 1, 1)
          end,
          {caller, counter}
        )

      try do
        result = fun.()
        {result, :counters.get(counter, 1)}
      after
        :telemetry.detach(handler_id)
      end
    end

    test "serves repeated checks from cache without querying the database", %{cache: cache} do
      account = account_fixture()
      other = account_fixture()
      {:ok, flag} = FeatureFlags.create_flag(%{name: "cached_flag"})
      {:ok, _account} = FeatureFlags.add_account(flag, account)

      Cache.with_dynamic_cache(cache, fn ->
        {first, first_queries} =
          count_repo_queries(fn -> FeatureFlags.enabled?(:cached_flag, account) end)

        assert first
        assert first_queries > 0

        {second, second_queries} =
          count_repo_queries(fn ->
            assert FeatureFlags.enabled?(:cached_flag, account)
            refute FeatureFlags.enabled?(:cached_flag, other)
            refute FeatureFlags.enabled?(:cached_flag)
            :ok
          end)

        assert second == :ok
        assert second_queries == 0
      end)
    end

    test "negative-caches missing flags and evicts on create_flag/1", %{cache: cache} do
      Cache.with_dynamic_cache(cache, fn ->
        {false, first_queries} = count_repo_queries(fn -> FeatureFlags.enabled?(:upcoming) end)
        assert first_queries == 1

        {false, second_queries} = count_repo_queries(fn -> FeatureFlags.enabled?(:upcoming) end)
        assert second_queries == 0

        {:ok, _flag} = FeatureFlags.create_flag(%{name: "upcoming", enabled: true})
        assert FeatureFlags.enabled?(:upcoming)
      end)
    end

    test "evicts on set_enabled/2, add_account/2, remove_account/2 and delete_flag/1", %{
      cache: cache
    } do
      listed = account_fixture()
      other = account_fixture()
      {:ok, flag} = FeatureFlags.create_flag(%{name: "rollout"})

      Cache.with_dynamic_cache(cache, fn ->
        refute FeatureFlags.enabled?(:rollout, listed)

        {:ok, _account} = FeatureFlags.add_account(flag, listed)
        assert FeatureFlags.enabled?(:rollout, listed)
        refute FeatureFlags.enabled?(:rollout, other)

        {:ok, flag} = FeatureFlags.set_enabled(flag, true)
        assert FeatureFlags.enabled?(:rollout, other)

        {:ok, flag} = FeatureFlags.set_enabled(flag, false)
        refute FeatureFlags.enabled?(:rollout, other)
        assert FeatureFlags.enabled?(:rollout, listed)

        # Removing an account not on the list leaves the cached entry intact.
        :ok = FeatureFlags.remove_account(flag, other.id)

        {true, queries_after_noop} =
          count_repo_queries(fn -> FeatureFlags.enabled?(:rollout, listed) end)

        assert queries_after_noop == 0

        :ok = FeatureFlags.remove_account(flag, listed.id)
        refute FeatureFlags.enabled?(:rollout, listed)

        {:ok, _flag} = FeatureFlags.set_enabled(flag, true)
        assert FeatureFlags.enabled?(:rollout)

        {:ok, _flag} = FeatureFlags.delete_flag(flag)
        refute FeatureFlags.enabled?(:rollout)
      end)
    end

    test "broadcasts invalidation over PubSub even when the flag was not cached locally", %{
      cache: cache,
      primary: primary
    } do
      {:ok, flag} = FeatureFlags.create_flag(%{name: "broadcast_flag"})
      :ok = Cache.__primary__().subscribe!(primary, partition: 0)

      parent = self()

      task =
        Task.async(fn ->
          Sandbox.allow(GoodBase.Repo, parent, self())

          Cache.with_dynamic_cache(cache, fn ->
            {:ok, _flag} = FeatureFlags.set_enabled(flag, true)
          end)
        end)

      Task.await(task)

      assert_receive %CacheEntryEvent{
        type: :deleted,
        target: {:key, {:feature_flag, :v1, "broadcast_flag"}}
      }
    end

    test "caches and honors account deny overrides even when the flag is globally enabled", %{
      cache: cache
    } do
      denied = account_fixture()
      other = account_fixture()
      {:ok, flag} = FeatureFlags.create_flag(%{name: "global_with_deny", enabled: true})
      {:ok, _account} = FeatureFlags.set_account_override(flag, denied, false)

      Cache.with_dynamic_cache(cache, fn ->
        {first, first_queries} =
          count_repo_queries(fn -> FeatureFlags.evaluate(:global_with_deny, denied) end)

        assert first == %{enabled?: false, reason: {:account_override, false}}
        assert first_queries > 0

        {second, second_queries} =
          count_repo_queries(fn ->
            assert FeatureFlags.evaluate(:global_with_deny, denied) == %{
                     enabled?: false,
                     reason: {:account_override, false}
                   }

            assert FeatureFlags.evaluate(:global_with_deny, other) == %{
                     enabled?: true,
                     reason: :global
                   }

            assert FeatureFlags.evaluate(:global_with_deny) == %{
                     enabled?: true,
                     reason: :global
                   }

            refute FeatureFlags.enabled?(:global_with_deny, denied)
            assert FeatureFlags.enabled?(:global_with_deny, other)
            :ok
          end)

        assert second == :ok
        assert second_queries == 0
      end)
    end

    test "clear_account_overrides/1 evicts only when overrides existed", %{cache: cache} do
      listed = account_fixture()
      {:ok, flag} = FeatureFlags.create_flag(%{name: "clear_cache_flag"})
      {:ok, _account} = FeatureFlags.set_account_override(flag, listed, true)

      Cache.with_dynamic_cache(cache, fn ->
        assert FeatureFlags.enabled?(:clear_cache_flag, listed)

        assert {:ok, 1} = FeatureFlags.clear_account_overrides(flag)
        refute FeatureFlags.enabled?(:clear_cache_flag, listed)

        assert {:ok, 0} = FeatureFlags.clear_account_overrides(flag)

        {false, queries} =
          count_repo_queries(fn -> FeatureFlags.enabled?(:clear_cache_flag, listed) end)

        assert queries == 0
      end)
    end
  end

  describe "schemas (Flag and FlagAccount)" do
    alias GoodBase.FeatureFlags.{Flag, FlagAccount}

    test "Flag.update_changeset/2 updates description, validates length, and keeps name immutable" do
      {:ok, flag} = FeatureFlags.create_flag(%{name: "immutable_name", description: "initial"})

      cs =
        Flag.update_changeset(flag, %{
          name: "other_name",
          enabled: true,
          description: "updated description"
        })

      assert cs.valid?
      assert Ecto.Changeset.get_change(cs, :description) == "updated description"
      assert Ecto.Changeset.get_change(cs, :name) == nil
      assert Ecto.Changeset.get_change(cs, :enabled) == nil

      long_cs = Flag.update_changeset(flag, %{description: String.duplicate("a", 501)})
      refute long_cs.valid?
      assert errors_on(long_cs)[:description]
    end

    test "FlagAccount.changeset/3 defaults enabled to true and accepts false" do
      {:ok, flag} = FeatureFlags.create_flag(%{name: "fa_schema_flag"})
      account = account_fixture()

      allow_cs = FlagAccount.changeset(flag, account)
      assert allow_cs.valid?
      assert Ecto.Changeset.get_field(allow_cs, :enabled) == true

      deny_cs = FlagAccount.changeset(flag, account, false)
      assert deny_cs.valid?
      assert Ecto.Changeset.get_field(deny_cs, :enabled) == false
    end
  end

  describe "evaluate/2 and read queries" do
    setup do
      %{
        allowed: account_fixture(%{name: "Alpha Co"}),
        denied: account_fixture(%{name: "Beta Co"}),
        neutral: account_fixture(%{name: "Gamma Co"})
      }
    end

    test "full evaluation truth table matches enabled?/2", %{
      allowed: allowed,
      denied: denied,
      neutral: neutral
    } do
      assert FeatureFlags.evaluate(:does_not_exist) == %{enabled?: false, reason: :missing}

      assert FeatureFlags.evaluate(:does_not_exist, allowed) == %{
               enabled?: false,
               reason: :missing
             }

      {:ok, off_flag} = FeatureFlags.create_flag(%{name: "truth_off", enabled: false})
      {:ok, _} = FeatureFlags.set_account_override(off_flag, allowed, true)
      {:ok, _} = FeatureFlags.set_account_override(off_flag, denied, false)

      assert FeatureFlags.evaluate(:truth_off, nil) == %{enabled?: false, reason: :default}

      assert FeatureFlags.evaluate(:truth_off, %Scope{account: nil}) == %{
               enabled?: false,
               reason: :default
             }

      assert FeatureFlags.evaluate(:truth_off, neutral) == %{enabled?: false, reason: :default}

      assert FeatureFlags.evaluate(:truth_off, allowed) == %{
               enabled?: true,
               reason: {:account_override, true}
             }

      assert FeatureFlags.evaluate(:truth_off, %Scope{account: allowed}) == %{
               enabled?: true,
               reason: {:account_override, true}
             }

      assert FeatureFlags.evaluate(:truth_off, denied) == %{
               enabled?: false,
               reason: {:account_override, false}
             }

      {:ok, on_flag} = FeatureFlags.create_flag(%{name: "truth_on", enabled: true})
      {:ok, _} = FeatureFlags.set_account_override(on_flag, allowed, true)
      {:ok, _} = FeatureFlags.set_account_override(on_flag, denied, false)

      assert FeatureFlags.evaluate(:truth_on, nil) == %{enabled?: true, reason: :global}

      assert FeatureFlags.evaluate(:truth_on, %Scope{account: nil}) == %{
               enabled?: true,
               reason: :global
             }

      assert FeatureFlags.evaluate(:truth_on, neutral) == %{enabled?: true, reason: :global}

      assert FeatureFlags.evaluate(:truth_on, allowed) == %{
               enabled?: true,
               reason: {:account_override, true}
             }

      assert FeatureFlags.evaluate(:truth_on, denied) == %{
               enabled?: false,
               reason: {:account_override, false}
             }

      assert FeatureFlags.evaluate(:truth_on, %Scope{account: denied}) == %{
               enabled?: false,
               reason: {:account_override, false}
             }

      for name <- [:does_not_exist, :truth_off, :truth_on],
          target <- [nil, %Scope{account: nil}, neutral, allowed, denied, %Scope{account: denied}] do
        assert FeatureFlags.enabled?(name, target) == FeatureFlags.evaluate(name, target).enabled?
      end
    end

    test "get_flag_by_name/1 handles atom, string, trimmed, unknown, and NUL byte" do
      {:ok, flag} = FeatureFlags.create_flag(%{name: "lookup_flag"})

      assert {:ok, found} = FeatureFlags.get_flag_by_name(:lookup_flag)
      assert found.id == flag.id
      assert {:ok, found} = FeatureFlags.get_flag_by_name("lookup_flag")
      assert found.id == flag.id
      assert {:ok, found} = FeatureFlags.get_flag_by_name("  lookup_flag  ")
      assert found.id == flag.id

      assert {:error, :not_found} = FeatureFlags.get_flag_by_name("unknown_flag")
      assert {:error, :not_found} = FeatureFlags.get_flag_by_name("")
      assert {:error, :not_found} = FeatureFlags.get_flag_by_name("lookup\0flag")
      assert {:error, :not_found} = FeatureFlags.get_flag_by_name(nil)
    end

    test "list_flags/0, list_flag_account_overrides/1, list_flag_accounts/1, and list_flags_for_account/1",
         %{allowed: allowed, denied: denied, neutral: neutral} do
      {:ok, flag} = FeatureFlags.create_flag(%{name: "counts_flag", enabled: true})
      {:ok, _} = FeatureFlags.set_account_override(flag, allowed, true)
      {:ok, _} = FeatureFlags.set_account_override(flag, denied, false)

      assert [listed_flag] = FeatureFlags.list_flags()
      assert listed_flag.account_count == 2
      assert listed_flag.account_allow_count == 1
      assert listed_flag.account_deny_count == 1

      assert [%{id: allowed_id}] = FeatureFlags.list_flag_accounts(flag)
      assert allowed_id == allowed.id

      overrides = FeatureFlags.list_flag_account_overrides(flag)

      assert Enum.map(overrides, &{&1.account.id, &1.enabled}) == [
               {allowed.id, true},
               {denied.id, false}
             ]

      for account <- [allowed, denied, neutral] do
        [row] = FeatureFlags.list_flags_for_account(account.id)
        eval = FeatureFlags.evaluate(:counts_flag, account)
        assert row.effective? == eval.enabled?
        assert row.reason == eval.reason
      end

      [denied_row] = FeatureFlags.list_flags_for_account(denied.id)
      assert denied_row.override == :deny
      assert denied_row.listed? == false
      assert denied_row.effective? == false

      [allowed_row] = FeatureFlags.list_flags_for_account(allowed.id)
      assert allowed_row.override == :allow
      assert allowed_row.listed? == true
      assert allowed_row.effective? == true

      [neutral_row] = FeatureFlags.list_flags_for_account(neutral.id)
      assert neutral_row.override == :inherit
      assert neutral_row.listed? == false
      assert neutral_row.effective? == true
    end
  end

  describe "mutations and scoped superadmin authorization" do
    setup do
      superadmin = superadmin_fixture()
      regular = user_fixture()
      account = account_fixture()

      %{
        superadmin: superadmin,
        superadmin_scope: Scope.for_user(superadmin),
        regular_scope: Scope.for_user(regular),
        impersonating_scope: %Scope{
          user: regular,
          impersonator: superadmin
        },
        impersonated_superadmin_scope: %Scope{
          user: superadmin,
          impersonator: superadmin
        },
        account: account
      }
    end

    test "update_flag/2 updates description without changing name" do
      {:ok, flag} = FeatureFlags.create_flag(%{name: "editable", description: "old"})

      assert {:ok, updated} =
               FeatureFlags.update_flag(flag, %{description: "new", name: "hacked"})

      assert updated.description == "new"
      assert updated.name == "editable"
    end

    test "set_account_override/3 inserts, flips to deny, and flips back to allow", %{
      account: account
    } do
      {:ok, flag} = FeatureFlags.create_flag(%{name: "flip_flag", enabled: true})

      assert {:ok, _} = FeatureFlags.set_account_override(flag, account, false)
      refute FeatureFlags.enabled?(:flip_flag, account)

      assert {:ok, _} = FeatureFlags.set_account_override(flag, account, true)
      assert FeatureFlags.enabled?(:flip_flag, account)

      assert [%{enabled: true}] = FeatureFlags.list_flag_account_overrides(flag)
    end

    test "set_account_flag/4 supports :allow, :deny, :inherit, true, and false", %{
      superadmin_scope: scope,
      account: account
    } do
      {:ok, flag} = FeatureFlags.create_flag(scope, %{name: "console_flag", enabled: true})

      assert {:ok, _} = FeatureFlags.set_account_flag(scope, flag.id, account, :deny)

      assert FeatureFlags.evaluate(:console_flag, account) == %{
               enabled?: false,
               reason: {:account_override, false}
             }

      assert {:ok, _} = FeatureFlags.set_account_flag(scope, flag.id, account, :inherit)
      assert FeatureFlags.evaluate(:console_flag, account) == %{enabled?: true, reason: :global}

      assert {:ok, _} = FeatureFlags.set_account_flag(scope, flag.id, account, :allow)

      assert FeatureFlags.evaluate(:console_flag, account) == %{
               enabled?: true,
               reason: {:account_override, true}
             }

      assert {:ok, _} = FeatureFlags.set_account_flag(scope, flag.id, account, false)
      assert FeatureFlags.evaluate(:console_flag, account) == %{enabled?: true, reason: :global}

      assert {:ok, _} = FeatureFlags.set_account_flag(scope, flag.id, account, true)

      assert FeatureFlags.evaluate(:console_flag, account) == %{
               enabled?: true,
               reason: {:account_override, true}
             }
    end

    test "every scoped write rejects nil, non-superadmin, impersonating, and DB-revoked superadmin",
         %{
           superadmin: superadmin,
           superadmin_scope: superadmin_scope,
           regular_scope: regular_scope,
           impersonating_scope: impersonating_scope,
           impersonated_superadmin_scope: impersonated_superadmin_scope,
           account: account
         } do
      {:ok, flag} = FeatureFlags.create_flag(superadmin_scope, %{name: "guarded_flag"})
      {:ok, _} = FeatureFlags.set_account_override(superadmin_scope, flag, account, true)

      revoked_user = superadmin_fixture()
      stale_superadmin_scope = Scope.for_user(revoked_user)
      {:ok, _} = GoodBase.Accounts.set_superadmin(revoked_user, false)

      bad_scopes = [
        nil,
        regular_scope,
        impersonating_scope,
        impersonated_superadmin_scope,
        stale_superadmin_scope
      ]

      for bad_scope <- bad_scopes do
        assert {:error, :unauthorized} =
                 FeatureFlags.create_flag(bad_scope, %{name: "should_not_create"})

        assert {:error, :unauthorized} =
                 FeatureFlags.update_flag(bad_scope, flag, %{description: "nope"})

        assert {:error, :unauthorized} = FeatureFlags.set_enabled(bad_scope, flag, true)
        assert {:error, :unauthorized} = FeatureFlags.delete_flag(bad_scope, flag)

        assert {:error, :unauthorized} =
                 FeatureFlags.set_account_override(bad_scope, flag, account, false)

        assert {:error, :unauthorized} = FeatureFlags.remove_account(bad_scope, flag, account.id)
        assert {:error, :unauthorized} = FeatureFlags.clear_account_overrides(bad_scope, flag)

        assert {:error, :unauthorized} =
                 FeatureFlags.set_account_flag(bad_scope, flag.id, account, :deny)
      end

      assert {:ok, reloaded} = FeatureFlags.get_flag(flag.id)
      refute reloaded.enabled

      assert [%{account: %{id: id}, enabled: true}] =
               FeatureFlags.list_flag_account_overrides(flag)

      assert id == account.id
      assert {:ok, _} = FeatureFlags.set_enabled(Scope.for_user(superadmin), flag, true)
    end
  end

  describe "telemetry, DebugLog registration, and TTL jitter" do
    alias GoodBase.FeatureFlags.Telemetry

    test "load_error_event is registered in DebugLog" do
      assert Telemetry.load_error_event() in GoodBase.DebugLog.Registry.capture()
    end

    test "jittered_ttl_ms/1 stays within ±10% and clamps >= 1_000ms" do
      for _ <- 1..200 do
        ms = FeatureFlags.jittered_ttl_ms(300)
        assert ms >= 270_000 and ms <= 330_000
      end

      for _ <- 1..50 do
        ms = FeatureFlags.jittered_ttl_ms(1)
        assert ms >= 1_000 and ms <= 1_100
      end
    end

    test "emits :load on cache miss (not hit) and :changed on committed mutations" do
      cache = Module.concat(__MODULE__, :"TelemetryCache#{System.unique_integer([:positive])}")
      start_supervised!({Cache, name: cache, bypass_mode: false})

      caller = self()
      handler_id = {__MODULE__, make_ref()}

      :ok =
        :telemetry.attach_many(
          handler_id,
          [
            [:goodbase, :feature_flags, :load],
            [:goodbase, :feature_flags, :changed]
          ],
          fn event, measurements, metadata, pid ->
            if self() == pid do
              send(pid, {:telemetry, event, measurements, metadata})
            end
          end,
          caller
        )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      account = account_fixture()

      Cache.with_dynamic_cache(cache, fn ->
        refute FeatureFlags.enabled?(:tel_flag)

        assert_received {:telemetry, [:goodbase, :feature_flags, :load], %{duration: d},
                         %{flag_name: "tel_flag", status: :missing, override_count: 0}}

        assert is_integer(d) and d >= 0

        refute FeatureFlags.enabled?(:tel_flag)
        refute_received {:telemetry, [:goodbase, :feature_flags, :load], _, _}

        assert {:error, _} = FeatureFlags.create_flag(%{name: "INVALID"})
        refute_received {:telemetry, [:goodbase, :feature_flags, :changed], _, _}

        {:ok, flag} = FeatureFlags.create_flag(%{name: "tel_flag"})

        assert_received {:telemetry, [:goodbase, :feature_flags, :changed], %{system_time: _},
                         %{action: :created, flag_name: "tel_flag", flag_id: id}}

        assert id == flag.id

        {:ok, flag} = FeatureFlags.update_flag(flag, %{description: "desc"})

        assert_received {:telemetry, [:goodbase, :feature_flags, :changed], _,
                         %{action: :updated, flag_name: "tel_flag", flag_id: ^id}}

        {:ok, flag} = FeatureFlags.set_enabled(flag, true)

        assert_received {:telemetry, [:goodbase, :feature_flags, :changed], _,
                         %{action: :toggled, flag_name: "tel_flag", flag_id: ^id}}

        {:ok, _} = FeatureFlags.set_account_override(flag, account, false)

        assert_received {:telemetry, [:goodbase, :feature_flags, :changed], _,
                         %{action: :account_override_set, flag_name: "tel_flag", flag_id: ^id}}

        refute FeatureFlags.enabled?(:tel_flag, account)

        assert_received {:telemetry, [:goodbase, :feature_flags, :load], _,
                         %{flag_name: "tel_flag", status: :found, override_count: 1}}

        :ok = FeatureFlags.remove_account(flag, account.id)

        assert_received {:telemetry, [:goodbase, :feature_flags, :changed], _,
                         %{action: :account_override_cleared, flag_name: "tel_flag", flag_id: ^id}}

        :ok = FeatureFlags.remove_account(flag, account.id)
        refute_received {:telemetry, [:goodbase, :feature_flags, :changed], _, _}

        {:ok, 0} = FeatureFlags.clear_account_overrides(flag)
        refute_received {:telemetry, [:goodbase, :feature_flags, :changed], _, _}

        {:ok, _} = FeatureFlags.set_account_override(flag, account, true)

        assert_received {:telemetry, [:goodbase, :feature_flags, :changed], _,
                         %{action: :account_override_set}}

        {:ok, 1} = FeatureFlags.clear_account_overrides(flag)

        assert_received {:telemetry, [:goodbase, :feature_flags, :changed], _,
                         %{
                           action: :account_overrides_cleared,
                           flag_name: "tel_flag",
                           flag_id: ^id
                         }}

        {:ok, _} = FeatureFlags.delete_flag(flag)

        assert_received {:telemetry, [:goodbase, :feature_flags, :changed], _,
                         %{action: :deleted, flag_name: "tel_flag", flag_id: ^id}}
      end)
    end
  end

  describe "Phase 2 targeting precedence (6-step)" do
    alias GoodBase.FeatureFlags.Rollout

    test "enforces strict precedence: User > Account > Group (deny-wins) > Global > Rollout > Default" do
      superadmin = superadmin_fixture()
      account = account_fixture()
      scope = %Scope{user: superadmin, account: account, owner?: true}

      flag_name =
        Enum.find_value(1..100, fn i ->
          candidate = "prec_flag_#{i}"
          if Rollout.score(candidate, :account, account.id) < 9_999, do: candidate
        end)

      assert is_binary(flag_name)
      acct_score = Rollout.score(flag_name, :account, account.id)
      assert acct_score < 9_999

      {:ok, flag} = FeatureFlags.create_flag(%{name: flag_name, enabled: false})

      assert FeatureFlags.evaluate(flag_name, scope) == %{enabled?: false, reason: :default}

      include_bp = acct_score + 1
      {:ok, flag} = FeatureFlags.set_rollout(flag, :accounts, include_bp)

      assert FeatureFlags.evaluate(flag_name, scope) == %{
               enabled?: true,
               reason: {:rollout, :accounts, include_bp, score: acct_score}
             }

      assert FeatureFlags.evaluate(flag_name, superadmin) == %{
               enabled?: false,
               reason: :default
             }

      assert FeatureFlags.evaluate(flag_name, nil) == %{enabled?: false, reason: :default}

      {:ok, flag} = FeatureFlags.set_enabled(flag, true)
      assert FeatureFlags.evaluate(flag_name, scope) == %{enabled?: true, reason: :global}

      {:ok, _} = FeatureFlags.set_group_override(flag, "account_owners", true)
      {:ok, _} = FeatureFlags.set_group_override(flag, "superadmins", false)

      assert FeatureFlags.evaluate(flag_name, scope) == %{
               enabled?: false,
               reason: {:group, "superadmins", false}
             }

      {:ok, flag} = FeatureFlags.set_enabled(flag, false)
      :ok = FeatureFlags.remove_group_override(flag, "superadmins")

      assert FeatureFlags.evaluate(flag_name, scope) == %{
               enabled?: true,
               reason: {:group, "account_owners", true}
             }

      {:ok, _} = FeatureFlags.set_account_override(flag, account, false)

      assert FeatureFlags.evaluate(flag_name, scope) == %{
               enabled?: false,
               reason: {:account_override, false}
             }

      {:ok, _} = FeatureFlags.set_group_override(flag, "account_owners", false)
      {:ok, _} = FeatureFlags.set_account_override(flag, account, true)

      assert FeatureFlags.evaluate(flag_name, scope) == %{
               enabled?: true,
               reason: {:account_override, true}
             }

      {:ok, _} = FeatureFlags.set_user_override(flag, superadmin, false)

      assert FeatureFlags.evaluate(flag_name, scope) == %{
               enabled?: false,
               reason: {:user_override, false}
             }

      {:ok, _} = FeatureFlags.set_account_override(flag, account, false)
      {:ok, _} = FeatureFlags.set_user_override(flag, superadmin, true)

      assert FeatureFlags.evaluate(flag_name, scope) == %{
               enabled?: true,
               reason: {:user_override, true}
             }
    end

    test "supports %User{} directly for user overrides, groups, and :users rollout" do
      user = superadmin_fixture()
      {:ok, flag} = FeatureFlags.create_flag(%{name: "user_target_flag", enabled: false})

      {:ok, _} = FeatureFlags.set_rollout(flag, :users, 9_999)
      eval = FeatureFlags.evaluate(:user_target_flag, user)

      assert match?(
               {tag, :users, 9_999, score: _} when tag in [:rollout, :rollout_excluded],
               eval.reason
             )

      assert FeatureFlags.evaluate(:user_target_flag, nil) == %{enabled?: false, reason: :default}

      assert FeatureFlags.evaluate(:user_target_flag, account_fixture()) == %{
               enabled?: false,
               reason: :default
             }

      {:ok, _} = FeatureFlags.set_group_override(flag, "superadmins", true)

      assert FeatureFlags.evaluate(:user_target_flag, user) == %{
               enabled?: true,
               reason: {:group, "superadmins", true}
             }

      {:ok, _} = FeatureFlags.set_user_override(flag, user, false)

      assert FeatureFlags.evaluate(:user_target_flag, user) == %{
               enabled?: false,
               reason: {:user_override, false}
             }
    end

    test "supports :time rollout even with nil target" do
      {:ok, flag} = FeatureFlags.create_flag(%{name: "time_flag", enabled: false})
      {:ok, _} = FeatureFlags.set_rollout(flag, :time, 5_000)

      eval = FeatureFlags.evaluate(:time_flag, nil)
      assert match?({tag, :time, 5_000} when tag in [:rollout, :rollout_excluded], eval.reason)
    end

    test "impersonation evaluates target user/account overrides and excludes superadmins group" do
      operator = superadmin_fixture()
      target = user_fixture()
      account = account_fixture()

      impersonating_scope = %Scope{
        user: target,
        account: account,
        impersonator: %{kind: :installation, user: operator}
      }

      {:ok, flag} = FeatureFlags.create_flag(%{name: "imp_flag", enabled: false})
      {:ok, _} = FeatureFlags.set_group_override(flag, "superadmins", true)
      {:ok, _} = FeatureFlags.set_user_override(flag, operator, true)

      assert FeatureFlags.evaluate(:imp_flag, impersonating_scope) == %{
               enabled?: false,
               reason: :default
             }

      {:ok, _} = FeatureFlags.set_user_override(flag, target, true)

      assert FeatureFlags.evaluate(:imp_flag, impersonating_scope) == %{
               enabled?: true,
               reason: {:user_override, true}
             }
    end

    test "orphaned group keys left in DB are safely ignored during evaluation and can be listed and removed" do
      {:ok, flag} = FeatureFlags.create_flag(%{name: "orphan_group_flag", enabled: false})
      now = DateTime.utc_now(:second)

      GoodBase.Repo.query!(
        """
        INSERT INTO feature_flag_groups (feature_flag_id, group_key, enabled, inserted_at, updated_at)
        VALUES ($1, $2, $3, $4, $4)
        """,
        [Ecto.UUID.dump!(flag.id), "removed_legacy_group", true, now]
      )

      assert FeatureFlags.evaluate(:orphan_group_flag, account_fixture()) == %{
               enabled?: false,
               reason: :default
             }

      assert [%{group_key: "removed_legacy_group", group: nil, enabled: true}] =
               FeatureFlags.list_flag_group_overrides(flag)

      assert :ok = FeatureFlags.remove_group_override(flag, "removed_legacy_group")
      assert FeatureFlags.list_flag_group_overrides(flag) == []
    end
  end

  describe "Phase 2 user, group, rollout CRUD, caching, authorization, and account console parity" do
    alias GoodBase.FeatureFlags.Rollout

    test "CRUD operations update list_flags counts, evict cache, and enforce superadmin auth" do
      cache = Module.concat(__MODULE__, :"Phase2Cache#{System.unique_integer([:positive])}")
      start_supervised!({Cache, name: cache, bypass_mode: false})

      superadmin = superadmin_fixture()
      scope = Scope.for_user(superadmin)
      regular_scope = Scope.for_user(user_fixture())
      target_user = user_fixture()
      account = account_fixture()

      {:ok, flag} = FeatureFlags.create_flag(scope, %{name: "crud_p2_flag"})

      assert {:error, :unauthorized} =
               FeatureFlags.set_user_override(regular_scope, flag, target_user, true)

      assert {:error, :unauthorized} =
               FeatureFlags.remove_user_override(regular_scope, flag, target_user.id)

      assert {:error, :unauthorized} =
               FeatureFlags.set_group_override(regular_scope, flag, "superadmins", true)

      assert {:error, :unauthorized} =
               FeatureFlags.remove_group_override(regular_scope, flag, "superadmins")

      assert {:error, :unauthorized} =
               FeatureFlags.set_rollout(regular_scope, flag, :accounts, 2_500)

      assert {:error, :unauthorized} = FeatureFlags.clear_rollout(regular_scope, flag)

      assert {:error, cs} = FeatureFlags.set_group_override(scope, flag, "bogus_group", true)
      assert errors_on(cs)[:group_key]

      Cache.with_dynamic_cache(cache, fn ->
        refute FeatureFlags.enabled?(:crud_p2_flag, target_user)

        {:ok, _} = FeatureFlags.set_user_override(scope, flag, target_user, true)
        assert FeatureFlags.enabled?(:crud_p2_flag, target_user)

        {:ok, _} = FeatureFlags.set_user_override(scope, flag, target_user, false)
        refute FeatureFlags.enabled?(:crud_p2_flag, target_user)

        {:ok, _} = FeatureFlags.set_group_override(scope, flag, "active_accounts", true)
        assert FeatureFlags.enabled?(:crud_p2_flag, account)

        {:ok, flag} = FeatureFlags.set_rollout(scope, flag, :time, 5_000)
        assert flag.rollout_type == :time
        assert flag.rollout_basis_points == 5_000

        [listed] = FeatureFlags.list_flags()
        assert listed.user_count == 1
        assert listed.group_count == 1
        assert listed.rollout_type == :time
        assert listed.rollout_basis_points == 5_000

        assert [%{user: %{id: uid}, enabled: false}] = FeatureFlags.list_flag_user_overrides(flag)
        assert uid == target_user.id

        assert [
                 %{
                   group_key: "active_accounts",
                   group: %{label: "Active accounts"},
                   enabled: true
                 }
               ] =
                 FeatureFlags.list_flag_group_overrides(flag)

        :ok = FeatureFlags.remove_user_override(scope, flag, target_user.id)
        assert FeatureFlags.list_flag_user_overrides(flag) == []

        :ok = FeatureFlags.remove_group_override(scope, flag, "active_accounts")
        assert FeatureFlags.list_flag_group_overrides(flag) == []

        {:ok, flag} = FeatureFlags.clear_rollout(scope, flag)
        assert flag.rollout_type == :none
        assert flag.rollout_basis_points == nil
      end)
    end

    test "list_flags_for_account/1 matches evaluate/2 for group rules and :accounts rollouts" do
      account = account_fixture()
      {:ok, group_flag} = FeatureFlags.create_flag(%{name: "acct_group_flag"})
      {:ok, _} = FeatureFlags.set_group_override(group_flag, "active_accounts", true)

      {:ok, rollout_flag} = FeatureFlags.create_flag(%{name: "acct_rollout_flag"})
      score = Rollout.score("acct_rollout_flag", :account, account.id)
      bp = if score < 9_999, do: max(score + 1, 1), else: 5_000
      {:ok, _} = FeatureFlags.set_rollout(rollout_flag, :accounts, bp)

      rows = FeatureFlags.list_flags_for_account(account.id)
      assert length(rows) == 2

      for row <- rows do
        eval = FeatureFlags.evaluate(row.flag.name, account)
        assert row.effective? == eval.enabled?
        assert row.reason == eval.reason
      end
    end
  end
end
