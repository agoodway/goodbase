defmodule GoodBase.Oauth.ResourceOwnersTest do
  use GoodBase.DataCase, async: true

  @moduletag :mcp
  @moduletag :oauth

  import GoodBase.AccountsFixtures

  alias Boruta.Oauth.ResourceOwner
  alias GoodBase.Oauth.ResourceOwners

  test "to_resource_owner uses the email as username" do
    user = user_fixture()
    owner = ResourceOwners.to_resource_owner(user)
    assert owner.sub == user.id
    assert owner.username == user.email
  end

  test "get_by looks a user up by email or by sub" do
    user = user_fixture()

    assert {:ok, %ResourceOwner{sub: sub}} = ResourceOwners.get_by(username: user.email)
    assert sub == user.id
    assert {:ok, %ResourceOwner{sub: ^sub}} = ResourceOwners.get_by(sub: user.id)
    assert {:error, _} = ResourceOwners.get_by(username: "nobody@example.com")
    assert {:error, _} = ResourceOwners.get_by(sub: "not-a-uuid")
  end

  test "claims load the email by sub" do
    user = user_fixture()
    owner = ResourceOwners.to_resource_owner(user)
    assert ResourceOwners.claims(owner, "openid") == %{"email" => user.email}
    assert ResourceOwners.claims(%ResourceOwner{sub: Ecto.UUID.generate()}, "openid") == %{}
  end

  test "check_password accepts the right password only" do
    user = user_fixture() |> set_password()
    owner = ResourceOwners.to_resource_owner(user)
    assert :ok = ResourceOwners.check_password(owner, valid_user_password())
    assert {:error, _} = ResourceOwners.check_password(owner, "wrong password")
  end
end
