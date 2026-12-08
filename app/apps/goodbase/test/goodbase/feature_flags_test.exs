defmodule GoodBase.FeatureFlagsTest do
  use GoodBase.DataCase, async: true

  import GoodBase.AccountsFixtures

  alias GoodBase.Accounts.Scope
  alias GoodBase.FeatureFlags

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
end
