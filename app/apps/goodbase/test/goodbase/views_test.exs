defmodule GoodBase.ViewsTest do
  use GoodBase.DataCase, async: true

  import GoodBase.AccountsFixtures
  import GoodBase.AuthorizationFixtures

  alias GoodBase.Accounts
  alias GoodBase.Accounts.{Impersonation, Scope}
  alias GoodBase.Authorization
  alias GoodBase.Views
  alias GoodBase.Views.SavedView

  @page "fixture"

  setup do
    account = account_fixture()
    %{account: account, admin: member(account, :admin), member: member(account, :member)}
  end

  defp member(account, role) do
    user = user_fixture()
    account_user_fixture(user, account, role)
    account_scope_fixture(user, account)
  end

  defp attrs(overrides \\ %{}) do
    Map.merge(
      %{
        "name" => "Open #{System.unique_integer([:positive])}",
        "filters" => %{"status" => "eq.open"},
        "columns" => ["name", "owner"],
        "sort" => "created.desc"
      },
      overrides
    )
  end

  defp create!(scope, overrides \\ %{}) do
    {:ok, view} = Views.create_view(scope, @page, attrs(overrides))
    view
  end

  defp ids(views), do: Enum.map(views, & &1.id)

  describe "personal views" do
    test "a member creates, lists, changes and deletes their own", %{member: scope} do
      view = create!(scope)
      assert view.user_id == scope.user.id
      assert view.created_by_id == scope.user.id
      assert {:ok, %{personal: [listed], account: []}} = Views.list_views(scope, @page)
      assert listed.id == view.id

      assert {:ok, view} = Views.update_view(scope, view.id, %{"columns" => ["name", "created"]})
      assert view.columns == ["name", "created"]
      assert view.filters == %{"status" => "eq.open"}

      assert {:ok, _view} = Views.delete_view(scope, view.id)
      assert {:ok, %{personal: []}} = Views.list_views(scope, @page)
    end

    test "nobody else sees or changes one, views:manage included", ctx do
      view = create!(ctx.member)
      other = member(ctx.account, :member)

      for scope <- [other, ctx.admin] do
        assert {:ok, %{personal: [], account: []}} = Views.list_views(scope, @page)
        assert Views.get_view(scope, @page, view.id) == {:error, :not_found}
        assert Views.update_view(scope, view.id, %{"name" => "Mine"}) == {:error, :not_found}
        assert Views.delete_view(scope, view.id) == {:error, :not_found}
      end

      assert {:ok, %{name: name}} = Views.get_view(ctx.member, @page, view.id)
      assert name == view.name
    end

    test "another account's view is not found", ctx do
      view = create!(ctx.admin, %{"owner" => "account"})
      elsewhere = member(account_fixture(), :admin)

      assert Views.get_view(elsewhere, @page, view.id) == {:error, :not_found}
      assert Views.delete_view(elsewhere, view.id) == {:error, :not_found}
      assert {:ok, %{account: []}} = Views.list_views(elsewhere, @page)
    end

    test "a view is only found on its own page", %{member: scope} do
      view = create!(scope)
      assert Views.get_view(scope, "members", view.id) == {:error, :not_found}
      assert Views.get_view(scope, "nope", view.id) == {:error, :not_found}
    end

    test "a malformed id is not found", %{member: scope} do
      assert Views.get_view(scope, @page, "not-a-uuid") == {:error, :not_found}
      assert Views.delete_view(scope, nil) == {:error, :not_found}
    end
  end

  describe "account views" do
    test "every member who can open the page sees one", ctx do
      view = create!(ctx.admin, %{"owner" => "account"})
      assert view.user_id == nil
      assert {:ok, %{account: [listed]}} = Views.list_views(ctx.member, @page)
      assert listed.id == view.id
      assert {:ok, _view} = Views.get_view(ctx.member, @page, view.id)
    end

    test "creating, changing or deleting one needs views:manage", ctx do
      assert Views.create_view(ctx.member, @page, attrs(%{"owner" => "account"})) ==
               {:error, :forbidden}

      view = create!(ctx.admin, %{"owner" => "account"})
      assert Views.update_view(ctx.member, view.id, %{"name" => "Mine"}) == {:error, :forbidden}
      assert Views.delete_view(ctx.member, view.id) == {:error, :forbidden}
      assert Views.reorder_views(ctx.member, @page, :account, [view.id]) == {:error, :forbidden}
      assert {:ok, %{name: name}} = Views.get_view(ctx.admin, @page, view.id)
      assert name == view.name
    end

    test "a member copies one as a personal view", ctx do
      view = create!(ctx.admin, %{"owner" => "account"})
      copy = create!(ctx.member, %{"name" => view.name, "filters" => view.filters})
      assert copy.user_id == ctx.member.user.id
      assert {:ok, %{user_id: nil}} = Views.get_view(ctx.admin, @page, view.id)
    end

    test "an unknown owner fails on owner", %{admin: scope} do
      assert {:error, changeset} = Views.create_view(scope, @page, attrs(%{"owner" => "team"}))
      assert changeset.errors[:owner]
    end
  end

  test "every call needs the page's permission", %{account: account} do
    %{user: user} = member_with_custom_role(permissions: [])
    account_user_fixture(user, account, nil)
    scope = account_scope_fixture(user, account)

    assert Views.list_views(scope, @page) == {:error, :unauthorized}
    assert Views.create_view(scope, @page, attrs()) == {:error, :unauthorized}
    assert Repo.aggregate(SavedView, :count) == 0
  end

  describe "saving validates strictly" do
    test "an unknown page fails on page", %{member: scope} do
      assert {:error, changeset} = Views.create_view(scope, "nope", attrs())
      assert changeset.errors[:page]
    end

    test "a bad definition fails and stores nothing", %{member: scope} do
      for {overrides, field} <- [
            {%{"columns" => ["name", "secret"]}, :columns},
            {%{"columns" => ["owner"]}, :columns},
            {%{"filters" => %{"status" => "eq.lost"}}, :filters},
            {%{"sort" => "owner.asc"}, :sort}
          ] do
        assert {:error, changeset} = Views.create_view(scope, @page, attrs(overrides))
        assert Keyword.has_key?(changeset.errors, field), "for #{inspect(overrides)}"
      end

      assert Repo.aggregate(SavedView, :count) == 0
    end

    test "a filter naming a record of another account fails on it", %{member: scope} do
      stranger = user_fixture()

      assert {:error, changeset} =
               Views.create_view(
                 scope,
                 @page,
                 attrs(%{"filters" => %{"owner" => "eq." <> stranger.id}})
               )

      assert {"names a owner this account doesn't have", opts} = changeset.errors[:filters]
      assert opts[:filter] == "owner"
      refute inspect(changeset.errors) =~ stranger.id
    end

    test "an update checks supplied filters' records too", %{member: scope} do
      view = create!(scope)

      assert {:error, changeset} =
               Views.update_view(scope, view.id, %{
                 "filters" => %{"owner" => "eq." <> user_fixture().id}
               })

      assert changeset.errors[:filters]
    end

    test "page, owner and user can't change", %{member: scope} do
      view = create!(scope)

      for key <- ["page", "owner", "user_id"] do
        assert {:error, changeset} = Views.update_view(scope, view.id, %{key => "x"})
        assert {"can't be changed", _} = changeset.errors[String.to_existing_atom(key)]
      end
    end
  end

  test "loading leaves out what no longer applies, and says so", ctx do
    gone = member(ctx.account, :member)

    view =
      create!(ctx.member, %{
        "filters" => %{"status" => "eq.open", "owner" => "eq." <> gone.user.id}
      })

    :ok = Accounts.delete_account_member(ctx.admin, gone.account_user.id)

    Repo.update_all(SavedView, set: [columns: ["name", "retired", "owner"], sort: "retired.asc"])
    view = Repo.reload!(view)

    assert {definition, dropped} = Views.resolve(ctx.member, view)

    assert definition == %{
             filters: %{"status" => "eq.open"},
             columns: ["name", "owner"],
             sort: "name.asc"
           }

    assert dropped == %{filters: ["owner"], columns: ["retired"], repaired: [:sort]}

    assert Views.dropped?(dropped)
    refute Views.dropped?(%{filters: [], columns: [], repaired: []})
  end

  describe "limits" do
    test "a personal group stops at its limit, on name", %{member: scope} do
      now = DateTime.utc_now()

      Repo.insert_all(
        SavedView,
        for position <- 1..(Views.personal_limit() - 1) do
          %{
            id: Ecto.UUID.generate(),
            account_id: scope.account.id,
            user_id: scope.user.id,
            page: @page,
            name: "View #{position}",
            position: position,
            filters: %{},
            columns: ["name"],
            sort: "name.asc",
            inserted_at: now,
            updated_at: now
          }
        end
      )

      last = create!(scope)
      assert last.position == Views.personal_limit()
      assert {:error, changeset} = Views.create_view(scope, @page, attrs())

      assert {"can't be saved: you already have 50 personal views of this page", _} =
               changeset.errors[:name]
    end
  end

  describe "reorder_views/4" do
    test "takes the group's ids once each, in their new order", %{member: scope} do
      [a, b, c] = for _ <- 1..3, do: create!(scope)
      assert {:ok, views} = Views.reorder_views(scope, @page, :personal, [c.id, a.id, b.id])
      assert ids(views) == [c.id, a.id, b.id]
      assert {:ok, %{personal: listed}} = Views.list_views(scope, @page)
      assert ids(listed) == [c.id, a.id, b.id]
      assert Enum.map(listed, & &1.position) == [0, 1, 2]
    end

    test "anything else is stale and changes nothing", ctx do
      [a, b] = for _ <- 1..2, do: create!(ctx.member)
      foreign = create!(member(ctx.account, :member))

      for ids <- [[a.id], [a.id, b.id, b.id], [a.id, foreign.id], [a.id, "nope"], "x"] do
        assert Views.reorder_views(ctx.member, @page, :personal, ids) == {:error, :stale}
      end

      assert {:ok, %{personal: listed}} = Views.list_views(ctx.member, @page)
      assert ids(listed) == [a.id, b.id]
    end
  end

  test "a removed member's personal views go with them, and their sessions hear it", ctx do
    leaving = member(ctx.account, :member)
    personal = create!(leaving)
    shared = create!(ctx.admin, %{"owner" => "account"})
    Views.subscribe(leaving, @page)

    :ok = Accounts.delete_account_member(ctx.admin, leaving.account_user.id)

    assert_receive {:views_changed, @page}
    refute Repo.get(SavedView, personal.id)
    assert Repo.get(SavedView, shared.id)
  end

  test "changes are broadcast to the group's subscribers", ctx do
    Views.subscribe(ctx.member, @page)

    create!(ctx.admin, %{"owner" => "account"})
    assert_receive {:views_changed, @page}

    create!(ctx.admin)
    refute_receive {:views_changed, @page}, 50
  end

  test "while impersonating, views are the target's", ctx do
    owner = user_fixture()
    account_user_fixture(owner, ctx.account, :owner)
    mine = create!(account_scope_fixture(owner, ctx.account))
    theirs = create!(ctx.admin)

    token_id = Accounts.session_token_id(Accounts.generate_user_session_token(owner))

    {:ok, row} =
      Impersonation.start(account_scope_fixture(owner, ctx.account), ctx.admin.user.id,
        session_token_id: token_id
      )

    {:ok, impersonator, target} = Impersonation.check(row, owner)

    {:ok, scope} =
      Scope.for_user(owner)
      |> Scope.impersonate(target.user, impersonator)
      |> Authorization.load_scope(ctx.account)

    assert {:ok, %{personal: listed}} = Views.list_views(scope, @page)
    assert ids(listed) == [theirs.id]
    assert Views.get_view(scope, @page, mine.id) == {:error, :not_found}
  end
end
