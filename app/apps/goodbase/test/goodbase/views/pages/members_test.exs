defmodule GoodBase.Views.Pages.MembersTest do
  use GoodBase.DataCase, async: true

  import GoodBase.AccountsFixtures
  import GoodBase.AuthorizationFixtures

  alias GoodBase.Authorization
  alias GoodBase.Views
  alias GoodBase.Views.Pages.Members
  alias GoodBase.Views.SavedView

  setup do
    account = account_fixture()
    user = user_fixture()
    account_user_fixture(user, account, :admin)
    %{account: account, scope: account_scope_fixture(user, account)}
  end

  defp attrs(filters) do
    %{
      "name" => "View",
      "filters" => filters,
      "columns" => ["email", "roles"],
      "sort" => "email.asc"
    }
  end

  test "saves the URL's email and role filters", %{account: account, scope: scope} do
    role = role_fixture(account)

    for email <- ["ilike.*ada*", "eq.ada@example.com"] do
      filters = %{"email" => email, "role" => "eq." <> role.id}

      assert {:ok, view} =
               Views.create_view(scope, "members", %{attrs(filters) | "name" => email})

      assert view.filters == filters
    end
  end

  test "saves and validates the status filter", %{scope: scope} do
    for status <- ["eq.active", "eq.locked"] do
      filters = %{"status" => status}

      assert {:ok, view} =
               Views.create_view(scope, "members", %{attrs(filters) | "name" => status})

      assert view.filters == filters
    end

    for bad <- ["eq.other", "neq.locked", "locked"] do
      assert {:error, changeset} = Views.create_view(scope, "members", attrs(%{"status" => bad}))
      assert {"has an invalid status filter", _} = changeset.errors[:filters]
    end
  end

  test "refuses an email filter of another operator or with control characters", %{scope: scope} do
    for email <- ["gt.a", "ilike.", "ilike.a\nb", "a@example.com"] do
      assert {:error, changeset} = Views.create_view(scope, "members", attrs(%{"email" => email}))
      assert {"has an invalid email filter", _} = changeset.errors[:filters]
    end
  end

  test "refuses a role of another account, naming the filter", %{scope: scope} do
    foreign = Authorization.template_role(account_fixture().id, "member")

    assert {:error, changeset} =
             Views.create_view(scope, "members", attrs(%{"role" => "eq." <> foreign.id}))

    assert {"names a role this account doesn't have", opts} = changeset.errors[:filters]
    assert opts[:filter] == "role"
  end

  test "a deleted role loads as dropped", %{account: account, scope: scope} do
    role = role_fixture(account)

    {:ok, view} =
      Views.create_view(
        scope,
        "members",
        attrs(%{"email" => "ilike.*a*", "role" => "eq." <> role.id})
      )

    {:ok, _role} = Authorization.delete_role(scope, role.id)

    assert {definition, dropped} = Views.resolve(scope, Repo.reload!(view))
    assert definition.filters == %{"email" => "ilike.*a*"}
    assert dropped.filters == ["role"]
  end

  test "a role of another account in a stored view loads as dropped", %{scope: scope} do
    foreign = Authorization.template_role(account_fixture().id, "member")

    view = %SavedView{
      page: "members",
      filters: %{"role" => "eq." <> foreign.id},
      columns: ["email"],
      sort: "email.asc"
    }

    assert {%{filters: %{}}, %{filters: ["role"]}} =
             Members.resolve(scope, view |> Map.from_struct())
  end

  test "email is required and first", %{scope: scope} do
    assert {:error, changeset} =
             Views.create_view(scope, "members", %{attrs(%{}) | "columns" => ["roles"]})

    assert {"must include email", _} = changeset.errors[:columns]
    assert Members.built_in_views() |> hd() |> Map.fetch!(:columns) == ~w(email roles joined)
  end
end
