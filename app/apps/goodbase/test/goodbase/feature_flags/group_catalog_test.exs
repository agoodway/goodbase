defmodule GoodBase.FeatureFlags.GroupCatalogTest do
  use GoodBase.DataCase, async: false

  alias GoodBase.Accounts.{Account, Scope, User}
  alias GoodBase.FeatureFlags
  alias GoodBase.FeatureFlags.{FlagGroup, Group, GroupCatalog}
  alias GoodBase.FeatureFlags.GroupSources.BuiltIn

  defmodule ExtraGroupSource do
    @behaviour GoodBase.FeatureFlags.GroupSource

    @impl true
    def groups do
      [
        %Group{
          key: "extra_beta",
          label: "Extra beta",
          description: "Registered via :extra_feature_flag_group_sources",
          match: fn %Scope{account: account} -> match?(%Account{slug: "beta"}, account) end
        }
      ]
    end
  end

  defmodule UserAppGroupSource do
    @behaviour GoodBase.FeatureFlags.GroupSource

    @impl true
    def groups do
      [
        %Group{
          key: "vip_users",
          label: "VIP users",
          description: "Registered via GoodBase.FeatureFlags :group_sources",
          match: fn %Scope{user: user} -> match?(%User{email: "vip@" <> _}, user) end
        }
      ]
    end
  end

  defmodule DuplicateKeySource do
    @behaviour GoodBase.FeatureFlags.GroupSource
    @impl true
    def groups, do: [%Group{key: "superadmins", label: "Dup", match: fn _ -> false end}]
  end

  defmodule BadKeySource do
    @behaviour GoodBase.FeatureFlags.GroupSource
    @impl true
    def groups, do: [%Group{key: "Bad-Key", label: "Bad", match: fn _ -> false end}]
  end

  defmodule EmptyLabelSource do
    @behaviour GoodBase.FeatureFlags.GroupSource
    @impl true
    def groups, do: [%Group{key: "empty_label", label: "   ", match: fn _ -> false end}]
  end

  defmodule BadAritySource do
    @behaviour GoodBase.FeatureFlags.GroupSource
    @impl true
    def groups, do: [%Group{key: "bad_arity", label: "Bad", match: fn _, _ -> false end}]
  end

  setup do
    prev_extra = Application.get_env(:goodbase, :extra_feature_flag_group_sources)
    prev_ff = Application.get_env(:goodbase, GoodBase.FeatureFlags)

    on_exit(fn ->
      restore_env(:extra_feature_flag_group_sources, prev_extra)
      restore_env(GoodBase.FeatureFlags, prev_ff)
    end)

    :ok
  end

  defp restore_env(key, nil), do: Application.delete_env(:goodbase, key)
  defp restore_env(key, val), do: Application.put_env(:goodbase, key, val)

  describe "built-in groups" do
    test "match full scopes, partial scopes, and impersonation safely" do
      superadmin = %User{id: Ecto.UUID.generate(), superadmin: true}
      regular = %User{id: Ecto.UUID.generate(), superadmin: false}
      active_acct = %Account{id: Ecto.UUID.generate(), status: :active}
      suspended_acct = %Account{id: Ecto.UUID.generate(), status: :suspended}

      for group <- GroupCatalog.list(),
          scope <- [%Scope{}, %Scope{user: regular}, %Scope{account: active_acct}] do
        assert is_boolean(group.match.(scope))
      end

      assert GroupCatalog.member?("superadmins", %Scope{user: superadmin})
      refute GroupCatalog.member?("superadmins", %Scope{user: regular})

      refute GroupCatalog.member?("superadmins", %Scope{
               user: superadmin,
               impersonator: %{kind: :installation, user: superadmin}
             })

      assert GroupCatalog.member?("account_owners", %Scope{owner?: true})
      refute GroupCatalog.member?("account_owners", %Scope{owner?: false})

      assert GroupCatalog.member?("active_accounts", %Scope{account: active_acct})
      refute GroupCatalog.member?("active_accounts", %Scope{account: suspended_acct})
      refute GroupCatalog.member?("active_accounts", %Scope{})

      assert GroupCatalog.member?("suspended_accounts", %Scope{account: suspended_acct})
      refute GroupCatalog.member?("suspended_accounts", %Scope{account: active_acct})
    end

    test "member?/2 returns false for unknown or removed group keys" do
      refute GroupCatalog.member?("nonexistent_group", %Scope{})
      assert GroupCatalog.fetch("nonexistent_group") == :error
    end
  end

  describe "source composition and validation" do
    test "merges :extra_feature_flag_group_sources (skipping nil/false) and user-app :group_sources" do
      Application.put_env(:goodbase, :extra_feature_flag_group_sources,
        disabled: false,
        empty: nil,
        extra: ExtraGroupSource
      )

      Application.put_env(:goodbase, GoodBase.FeatureFlags, group_sources: [UserAppGroupSource])

      assert :ok == GroupCatalog.validate!()
      assert GroupCatalog.sources() == [BuiltIn, ExtraGroupSource, UserAppGroupSource]
      assert {:ok, %Group{key: "extra_beta"}} = GroupCatalog.fetch("extra_beta")
      assert {:ok, %Group{key: "vip_users"}} = GroupCatalog.fetch("vip_users")

      assert GroupCatalog.member?("extra_beta", %Scope{account: %Account{slug: "beta"}})
      assert GroupCatalog.member?("vip_users", %Scope{user: %User{email: "vip@example.com"}})
    end

    test "validate!/0 rejects duplicate keys, bad keys, empty labels, bad arity, bad module, and upstream dup" do
      for source <- [
            DuplicateKeySource,
            BadKeySource,
            EmptyLabelSource,
            BadAritySource,
            NotARealModule,
            BuiltIn
          ] do
        Application.put_env(:goodbase, GoodBase.FeatureFlags, group_sources: [source])

        assert_raise ArgumentError, fn ->
          GroupCatalog.validate!()
        end
      end
    end
  end

  describe "FlagGroup.changeset/3" do
    test "accepts registered group keys and rejects unknown keys" do
      {:ok, flag} = FeatureFlags.create_flag(%{name: "group_cs_flag"})

      valid = FlagGroup.changeset(flag, "superadmins", true)
      assert valid.valid?

      invalid = FlagGroup.changeset(flag, "no_such_group", true)
      refute invalid.valid?
      assert errors_on(invalid)[:group_key]
    end
  end
end
