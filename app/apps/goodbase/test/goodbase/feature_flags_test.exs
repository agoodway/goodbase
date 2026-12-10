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
        target: {:key, {:feature_flag, "broadcast_flag"}}
      }
    end
  end
end
