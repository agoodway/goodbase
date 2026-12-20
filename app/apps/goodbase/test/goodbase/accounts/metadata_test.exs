defmodule GoodBase.Accounts.MetadataTest do
  use GoodBase.DataCase, async: false
  import GoodBase.AccountsFixtures
  alias GoodBase.{Accounts, Authorization, TestEnv}

  def reject(changeset), do: Ecto.Changeset.add_error(changeset, :metadata, "invalid")

  test "metadata replacement is validated and account writes require permission" do
    account = account_fixture()
    scope = user_scope_fixture()
    account_user_fixture(scope.user, account, :owner)
    {:ok, scope} = Authorization.load_scope(scope, account)
    data = %{"hello" => "world"}
    assert {:ok, %{metadata: ^data}} = Accounts.update_account_metadata(scope, account, data)

    assert {:error, :unauthorized} =
             Accounts.update_account_metadata(scope, account_fixture(), data)

    assert {:ok, %{metadata: ^data}} = Accounts.update_user_metadata(scope, data)
    TestEnv.put_env_on_exit(:goodbase, Accounts, user_metadata_validator: {__MODULE__, :reject})
    assert {:error, %{valid?: false}} = Accounts.update_user_metadata(scope, %{})
  end
end
