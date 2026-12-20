defmodule GoodBase.Views.SavedViewTest do
  use GoodBase.DataCase, async: true

  import GoodBase.AccountsFixtures

  alias GoodBase.Repo
  alias GoodBase.Views.SavedView

  setup do
    %{account: account_fixture(), user: user_fixture()}
  end

  defp insert(account, user_id, name) do
    %SavedView{
      account_id: account.id,
      user_id: user_id,
      page: "members",
      position: 0,
      filters: %{},
      columns: ["email"],
      sort: "email.asc"
    }
    |> SavedView.changeset(%{name: name})
    |> Repo.insert()
  end

  test "stores the name trimmed", %{account: account} do
    assert {:ok, view} = insert(account, nil, "  Open orders \n")
    assert view.name == "Open orders"
  end

  test "refuses a blank, too long or hidden-character name", %{account: account} do
    for name <- ["   ", String.duplicate("é", 81), "Open\u200Borders", "Open\torders"] do
      assert {:error, changeset} = insert(account, nil, name)
      assert Keyword.has_key?(changeset.errors, :name), "accepted #{inspect(name)}"
    end

    assert {:ok, _view} = insert(account, nil, String.duplicate("é", 80))
  end

  test "account view names are unique ignoring case", %{account: account} do
    assert {:ok, _view} = insert(account, nil, "Open")
    assert {:error, changeset} = insert(account, nil, "open")
    assert {"is already used by another view", _} = changeset.errors[:name]
  end

  test "personal view names are unique per user, ignoring case", %{account: account, user: user} do
    other = user_fixture()
    assert {:ok, _view} = insert(account, user.id, "Open")
    assert {:error, changeset} = insert(account, user.id, "OPEN")
    assert {"is already used by another view", _} = changeset.errors[:name]
    assert {:ok, _view} = insert(account, other.id, "Open")
  end

  test "a personal and an account view may share a name", %{account: account, user: user} do
    assert {:ok, _view} = insert(account, nil, "Open")
    assert {:ok, _view} = insert(account, user.id, "Open")
  end
end
