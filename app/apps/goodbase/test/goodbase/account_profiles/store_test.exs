defmodule GoodBase.AccountProfiles.StoreTest do
  use GoodBase.DataCase
  import GoodBase.AccountsFixtures
  alias GoodBase.AccountProfiles.{Command, Override, Store}

  test "copy includes profile differences but excludes account exceptions and deletion needs replacement" do
    account = account_fixture()
    assert is_nil(Store.profile(account.id))

    assert {:ok, p} =
             Store.change(%Command{
               action: "create",
               key: "starter",
               label: "Starter",
               values: %{"api" => "deny"}
             })

    assert {:ok, 1} =
             Store.change(%Command{action: "assign", profile_id: p.id, account_id: account.id})

    Repo.insert!(%Override{profile_id: p.id, key: "api", value: %{"value" => "allow"}})
    at = ~U[2026-12-16 00:00:00.000000Z]

    Repo.insert!(%Override{
      account_id: account.id,
      key: "api",
      value: %{"value" => "deny"},
      expires_at: at
    })

    assert Store.layers(account.id, at).temporary == %{}
    assert Store.layers(account.id, DateTime.add(at, -1)).temporary == %{"api" => "deny"}

    assert {:ok, copy} =
             Store.change(%Command{
               action: "duplicate",
               profile_id: p.id,
               key: "copy",
               label: "Copy"
             })

    assert copy.values == %{"api" => "allow"}
    delete = %Command{action: "delete", profile_id: p.id}
    assert {:error, :assigned} = Store.change(delete)
    assert {:ok, _} = Store.change(%{delete | replacement_id: copy.id})
    assert Store.profile(account.id).id == copy.id
  end
end
