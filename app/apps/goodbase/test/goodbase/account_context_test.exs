defmodule GoodBase.AccountContextTest do
  use GoodBase.DataCase, async: true

  import GoodBase.AccountsFixtures

  alias GoodBase.AccountContext
  alias GoodBase.Accounts
  alias GoodBase.Accounts.Account

  setup do
    user = user_fixture()
    account = account_fixture(%{name: "Beta"})
    account_user_fixture(user, account, :owner)
    %{user: user, account: account}
  end

  describe "create_account/1" do
    test "derives the slug from the name" do
      assert {:ok, account} = Accounts.create_account(%{name: "Acme Corp, Inc."})
      assert account.slug == "acme-corp-inc"
      assert account.status == :active
    end

    test "rejects a slug that is not URL-safe" do
      for slug <- ["Acme", "acme corp", "acme/corp", "-acme", "acme-", "acme--corp", "é"] do
        assert {:error, changeset} = Accounts.create_account(%{name: "Acme", slug: slug})
        assert errors_on(changeset).slug != [], "expected #{inspect(slug)} to be rejected"
      end

      assert {:ok, _account} = Accounts.create_account(%{name: "Acme", slug: "acme-corp-2"})
    end

    test "a name with no letters or digits has no slug" do
      assert {:error, changeset} = Accounts.create_account(%{name: "!!!"})
      assert "can't be blank" in errors_on(changeset).slug
    end

    test "rejects a duplicate slug" do
      assert {:ok, _} = Accounts.create_account(%{name: "Same Name"})
      assert {:error, changeset} = Accounts.create_account(%{name: "Same Name"})
      assert "has already been taken" in errors_on(changeset).slug
    end

    test "requires a name" do
      assert {:error, changeset} = Accounts.create_account(%{})
      assert "can't be blank" in errors_on(changeset).name
    end
  end

  describe "create_account_user/1" do
    test "rejects a second membership for the same user and account", ctx do
      assert {:error, changeset} =
               Accounts.create_account_user(%{user_id: ctx.user.id, account_id: ctx.account.id})

      assert "has already been taken" in errors_on(changeset).user_id
    end
  end

  describe "list_user_accounts/1" do
    test "returns the user's active accounts sorted by name", ctx do
      alpha = account_fixture(%{name: "Alpha"})
      account_user_fixture(ctx.user, alpha, :member)

      suspended = account_fixture(%{name: "Gone", status: :suspended})
      account_user_fixture(ctx.user, suspended)

      _someone_elses = account_fixture()

      assert [first, second] = AccountContext.list_user_accounts(ctx.user)
      assert first.id == alpha.id
      assert second.id == ctx.account.id
    end
  end

  describe "get_account_for_user/2" do
    test "returns the account for a member", ctx do
      assert {:ok, account} = AccountContext.get_account_for_user(ctx.user, ctx.account.id)
      assert account.id == ctx.account.id
    end

    test "hides an account the user does not belong to", ctx do
      other = account_fixture()
      assert {:error, :not_found} = AccountContext.get_account_for_user(ctx.user, other.id)
    end

    test "treats a missing, malformed or unknown ID as not found", ctx do
      assert {:error, :not_found} = AccountContext.get_account_for_user(ctx.user, nil)
      assert {:error, :not_found} = AccountContext.get_account_for_user(ctx.user, "not-a-uuid")

      assert {:error, :not_found} =
               AccountContext.get_account_for_user(ctx.user, Ecto.UUID.generate())
    end
  end

  describe "get_account_for_user_by_slug/2" do
    test "returns the account for a member", ctx do
      assert {:ok, account} =
               AccountContext.get_account_for_user_by_slug(ctx.user, ctx.account.slug)

      assert account.id == ctx.account.id
    end

    test "hides an account the user does not belong to", ctx do
      other = account_fixture()

      assert {:error, :not_found} =
               AccountContext.get_account_for_user_by_slug(ctx.user, other.slug)
    end

    test "treats a missing, unknown or unusable slug as not found", ctx do
      for slug <- [nil, "", "no-such-account", ctx.account.id, "a" <> <<0>> <> "b", <<255>>] do
        assert {:error, :not_found} = AccountContext.get_account_for_user_by_slug(ctx.user, slug)
      end
    end
  end

  describe "get_default_account/2" do
    test "prefers the last visited account", ctx do
      alpha = account_fixture(%{name: "Alpha"})
      account_user_fixture(ctx.user, alpha)

      session = %{"last_account_id" => ctx.account.id}
      assert {:ok, account} = AccountContext.get_default_account(ctx.user, session)
      assert account.id == ctx.account.id
    end

    test "falls back to the first account when the last one is out of reach", ctx do
      other = account_fixture()
      session = %{"last_account_id" => other.id}

      assert {:ok, account} = AccountContext.get_default_account(ctx.user, session)
      assert account.id == ctx.account.id
    end

    test "reports a user with no accounts" do
      assert {:error, :no_accounts} = AccountContext.get_default_account(user_fixture(), %{})
    end

    test "skips locked memberships across access checks, listing, and default account", ctx do
      member = user_fixture()
      owner_scope = GoodBase.AuthorizationFixtures.account_scope_fixture(ctx.user, ctx.account)
      locked_membership = account_user_fixture(member, ctx.account, :member)

      other = account_fixture(%{name: "Zeta"})
      other_owner = user_fixture()
      account_user_fixture(other_owner, other, :owner)
      other_owner_scope = GoodBase.AuthorizationFixtures.account_scope_fixture(other_owner, other)
      other_membership = account_user_fixture(member, other, :member)

      assert {:ok, _} = Accounts.lock_account_member(owner_scope, locked_membership.id)

      refute AccountContext.user_has_access?(member, ctx.account)
      assert AccountContext.user_has_access?(member, other)
      assert Enum.map(AccountContext.list_user_accounts(member), & &1.id) == [other.id]
      assert {:error, :not_found} = AccountContext.get_account_for_user(member, ctx.account.id)

      assert {:error, :not_found} =
               AccountContext.get_account_for_user_by_slug(member, ctx.account.slug)

      assert {:ok, fallback} =
               AccountContext.get_default_account(member, %{"last_account_id" => ctx.account.id})

      assert fallback.id == other.id

      assert {:ok, _} = Accounts.lock_account_member(other_owner_scope, other_membership.id)
      assert AccountContext.list_user_accounts(member) == []

      assert {:error, :no_accounts} =
               AccountContext.get_default_account(member, %{"last_account_id" => other.id})
    end
  end

  describe "get_active_account_by_slug/1" do
    test "finds an active account and refuses anything else" do
      account = account_fixture()
      assert {:ok, %{id: id}} = AccountContext.get_active_account_by_slug(account.slug)
      assert id == account.id

      {:ok, _} = account |> Account.changeset(%{status: :suspended}) |> Repo.update()
      assert {:error, :not_found} = AccountContext.get_active_account_by_slug(account.slug)
      assert {:error, :not_found} = AccountContext.get_active_account_by_slug("Not A Slug")
      assert {:error, :not_found} = AccountContext.get_active_account_by_slug(nil)
    end
  end
end
