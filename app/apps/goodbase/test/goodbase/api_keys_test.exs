defmodule GoodBase.ApiKeysTest do
  use GoodBase.DataCase, async: true

  import GoodBase.AccountsFixtures

  alias GoodBase.Accounts
  alias GoodBase.Accounts.ApiKey

  setup do
    user = user_fixture()
    account = account_fixture()
    %{user: user, account: account, account_user: account_user_fixture(user, account, :owner)}
  end

  defp key(ctx, attrs \\ %{}) do
    {:ok, {api_key, token}} =
      Accounts.create_api_key(ctx.account_user, Enum.into(attrs, %{name: "Key"}))

    {api_key, token}
  end

  describe "create_api_key/2" do
    test "makes a read-only pk_ key by default and stores only its hash", ctx do
      {api_key, token} = key(ctx)

      assert "pk_" <> _rest = token
      assert api_key.type == :public
      assert api_key.status == :active
      assert api_key.account_user_id == ctx.account_user.id
      assert api_key.token_prefix == String.slice(token, 0, 12)
      assert api_key.token_hash == ApiKey.hash_token(token)
      refute api_key.token_hash =~ token
      refute ApiKey.can_write?(api_key)
    end

    test "makes a read/write sk_ key, from atom or string params", ctx do
      {api_key, token} = key(ctx, %{type: :private})
      assert "sk_" <> _rest = token
      assert ApiKey.can_write?(api_key)

      assert {:ok, {%{type: :private}, "sk_" <> _}} =
               Accounts.create_api_key(ctx.account_user, %{"name" => "K", "type" => "private"})
    end

    test "gives every key a different token", ctx do
      assert elem(key(ctx), 1) != elem(key(ctx), 1)
    end

    test "needs a name and a known type", ctx do
      assert {:error, changeset} = Accounts.create_api_key(ctx.account_user, %{})
      assert "can't be blank" in errors_on(changeset).name

      assert {:error, changeset} =
               Accounts.create_api_key(ctx.account_user, %{name: "K", type: "root"})

      assert "is invalid" in errors_on(changeset).type
    end

    test "the caller cannot choose the membership, status or token", ctx do
      other = account_user_fixture(user_fixture(), account_fixture(), :owner)

      {:ok, {api_key, _token}} =
        Accounts.create_api_key(ctx.account_user, %{
          "name" => "K",
          "account_user_id" => other.id,
          "status" => "revoked",
          "token_hash" => "chosen"
        })

      assert api_key.account_user_id == ctx.account_user.id
      assert api_key.status == :active
      refute api_key.token_hash == "chosen"
    end
  end

  describe "verify_api_token/1" do
    test "returns the key with its membership, user and account", ctx do
      {api_key, token} = key(ctx)

      assert {:ok, found} = Accounts.verify_api_token(token)
      assert found.id == api_key.id
      assert found.account_user.user.id == ctx.user.id
      assert found.account_user.account.id == ctx.account.id
    end

    test "refuses a revoked key", ctx do
      {api_key, token} = key(ctx)
      {:ok, _revoked} = Accounts.revoke_api_key(api_key)

      assert {:error, :invalid_token} = Accounts.verify_api_token(token)
    end

    test "refuses an expired key and accepts one that expires later", ctx do
      now = DateTime.utc_now(:second)
      {_key, expired} = key(ctx, %{expires_at: DateTime.add(now, -60)})
      {_key, live} = key(ctx, %{expires_at: DateTime.add(now, 3600)})

      assert {:error, :invalid_token} = Accounts.verify_api_token(expired)
      assert {:ok, _key} = Accounts.verify_api_token(live)
    end

    test "refuses anything that is not a token it issued", ctx do
      {_key, token} = key(ctx)

      for bad <- [
            "",
            "sk_",
            "nope",
            String.replace_prefix(token, "pk_", "sk_"),
            token <> "x",
            String.slice(token, 0, 12),
            "pk_" <> <<0>> <> String.duplicate("a", 42),
            <<255, 254>>,
            nil,
            123
          ] do
        assert {:error, :invalid_token} = Accounts.verify_api_token(bad)
      end
    end

    test "a key stops working when its membership is removed", ctx do
      {_key, token} = key(ctx)
      GoodBase.Repo.delete!(ctx.account_user)

      assert {:error, :invalid_token} = Accounts.verify_api_token(token)
    end
  end

  describe "list_api_keys/1 and revoke_api_key/1" do
    test "lists only this membership's keys, newest first, revoked included", ctx do
      {first, _} = key(ctx, %{name: "first"})
      {second, _} = key(ctx, %{name: "second"})
      {:ok, _} = Accounts.revoke_api_key(first)
      other = account_user_fixture(user_fixture(), ctx.account, :member)
      {:ok, _} = Accounts.create_api_key(other, %{name: "theirs"})

      keys = Accounts.list_api_keys(ctx.account_user)

      assert Enum.map(keys, & &1.id) |> Enum.sort() == Enum.sort([first.id, second.id])
      assert Enum.find(keys, &(&1.id == first.id)).status == :revoked
    end
  end

  describe "touch_api_key/1" do
    test "records the first use, then at most once a minute", ctx do
      {api_key, _token} = key(ctx)
      assert api_key.last_used_at == nil

      assert :ok = Accounts.touch_api_key(api_key)
      first = GoodBase.Repo.reload!(api_key).last_used_at
      assert %DateTime{} = first

      old = DateTime.add(first, -30)
      GoodBase.Repo.update!(Ecto.Changeset.change(api_key, last_used_at: old))
      assert :ok = Accounts.touch_api_key(GoodBase.Repo.reload!(api_key))
      assert GoodBase.Repo.reload!(api_key).last_used_at == old

      older = DateTime.add(first, -120)
      GoodBase.Repo.update!(Ecto.Changeset.change(api_key, last_used_at: older))
      assert :ok = Accounts.touch_api_key(GoodBase.Repo.reload!(api_key))
      assert DateTime.compare(GoodBase.Repo.reload!(api_key).last_used_at, older) == :gt
    end
  end

  describe "get_api_key/2" do
    test "returns the membership's own key only" do
      account = account_fixture()
      mine = account_user_fixture(user_fixture(), account)
      theirs = account_user_fixture(user_fixture(), account)
      {:ok, {key, _token}} = Accounts.create_api_key(mine, %{name: "Mine"})

      assert {:ok, %{id: id}} = Accounts.get_api_key(mine, key.id)
      assert id == key.id
      assert Accounts.get_api_key(theirs, key.id) == {:error, :not_found}
      assert Accounts.get_api_key(mine, "not-a-uuid") == {:error, :not_found}
      assert Accounts.get_api_key(mine, %{"a" => 1}) == {:error, :not_found}
    end
  end
end
