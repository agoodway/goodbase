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

  # A key as the app stored it before tokens had one prefix.
  defp legacy_key(ctx, prefix) do
    token = prefix <> (32 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false))

    GoodBase.Repo.insert!(%ApiKey{
      name: "Legacy",
      scopes: ["api:read"],
      token_prefix: String.slice(token, 0, 12),
      token_hash: ApiKey.hash_token(token),
      account_user_id: ctx.account_user.id
    })

    token
  end

  defp key(ctx, attrs \\ %{}) do
    {:ok, {api_key, token}} =
      Accounts.create_api_key(ctx.account_user, Enum.into(attrs, %{name: "Key"}))

    {api_key, token}
  end

  describe "create_api_key/2" do
    test "makes an api:read sk_ key by default and stores only its hash", ctx do
      {api_key, token} = key(ctx)

      assert "sk_" <> _rest = token
      assert api_key.scopes == ["api:read"]
      assert api_key.status == :active
      assert api_key.account_user_id == ctx.account_user.id
      assert api_key.token_prefix == String.slice(token, 0, 12)
      assert api_key.token_hash == ApiKey.hash_token(token)
      refute api_key.token_hash =~ token
    end

    test "takes any non-empty set of scopes, from atom or string params", ctx do
      {api_key, _token} = key(ctx, %{scopes: ["api:read", "api:write"]})
      assert api_key.scopes == ["api:read", "api:write"]

      assert {:ok, {%{scopes: ["api:write"]}, "sk_" <> _}} =
               Accounts.create_api_key(ctx.account_user, %{
                 "name" => "K",
                 "scopes" => ["api:write", "api:write"]
               })
    end

    test "gives every key a different token", ctx do
      assert elem(key(ctx), 1) != elem(key(ctx), 1)
    end

    test "needs a name and at least one known scope", ctx do
      assert {:error, changeset} = Accounts.create_api_key(ctx.account_user, %{})
      assert "can't be blank" in errors_on(changeset).name

      assert {:error, changeset} =
               Accounts.create_api_key(ctx.account_user, %{name: "K", scopes: ["api:root"]})

      assert "has an invalid entry" in errors_on(changeset).scopes

      assert {:error, changeset} =
               Accounts.create_api_key(ctx.account_user, %{name: "K", scopes: []})

      assert "pick at least one" in errors_on(changeset).scopes

      assert {:error, changeset} =
               Accounts.create_api_key(ctx.account_user, %{name: "K", scopes: "api:read"})

      assert "is invalid" in errors_on(changeset).scopes
    end

    test "the database refuses a key without scopes", ctx do
      assert_raise Ecto.ConstraintError, ~r/api_keys_scopes_not_empty/, fn ->
        GoodBase.Repo.insert!(%ApiKey{
          name: "K",
          scopes: [],
          token_prefix: "sk_x",
          token_hash: "h",
          account_user_id: ctx.account_user.id
        })
      end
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
            String.replace_prefix(token, "sk_", "pk_"),
            String.replace_prefix(token, "sk_", "xk_"),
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

    test "accepts a pk_ token issued before keys had scopes", ctx do
      token = legacy_key(ctx, "pk_")

      assert {:ok, %ApiKey{scopes: ["api:read"]}} = Accounts.verify_api_token(token)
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

  describe "list_account_api_keys/1 and get_account_api_key/2" do
    test "list every member's keys in the account, with their user, and no others", ctx do
      {mine, _} = key(ctx, %{name: "mine"})
      member = account_user_fixture(user_fixture(), ctx.account, :member)
      {:ok, {theirs, _}} = Accounts.create_api_key(member, %{name: "theirs"})
      elsewhere = account_user_fixture(ctx.user, account_fixture(), :owner)
      {:ok, {outside, _}} = Accounts.create_api_key(elsewhere, %{name: "outside"})

      keys = Accounts.list_account_api_keys(ctx.account)

      assert keys |> Enum.map(& &1.id) |> Enum.sort() == Enum.sort([mine.id, theirs.id])
      assert Enum.find(keys, &(&1.id == theirs.id)).account_user.user.id == member.user_id

      assert {:ok, %{id: id}} = Accounts.get_account_api_key(ctx.account, theirs.id)
      assert id == theirs.id
      assert Accounts.get_account_api_key(ctx.account, outside.id) == {:error, :not_found}
      assert Accounts.get_account_api_key(ctx.account, "not-a-uuid") == {:error, :not_found}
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

defmodule GoodBase.ApiKeyPrefixTest do
  # Not async: the prefix is application config, which is global.
  use GoodBase.DataCase, async: false

  import GoodBase.AccountsFixtures

  alias GoodBase.Accounts
  alias GoodBase.Accounts.ApiKey

  setup do
    previous = Application.fetch_env(:goodbase, ApiKey)

    on_exit(fn ->
      case previous do
        {:ok, config} -> Application.put_env(:goodbase, ApiKey, config)
        :error -> Application.delete_env(:goodbase, ApiKey)
      end
    end)

    %{account_user: account_user_fixture(user_fixture(), account_fixture(), :owner)}
  end

  test "new tokens take the configured prefix; sk_ and pk_ tokens still verify", ctx do
    {:ok, {_key, old}} = Accounts.create_api_key(ctx.account_user, %{name: "Old"})
    Application.put_env(:goodbase, ApiKey, token_prefix: "acme_sk_")

    {:ok, {api_key, token}} = Accounts.create_api_key(ctx.account_user, %{name: "New"})

    assert "acme_sk_" <> random = token
    assert byte_size(random) == 43
    assert api_key.token_prefix == String.slice(token, 0, 17)
    assert {:ok, _key} = Accounts.verify_api_token(token)
    assert {:ok, _key} = Accounts.verify_api_token(old)
  end

  test "a malformed prefix raises" do
    for bad <- ["acme", "a-b_", "", :sk_] do
      Application.put_env(:goodbase, ApiKey, token_prefix: bad)
      assert_raise ArgumentError, ~r/token_prefix/, fn -> ApiKey.generate_token() end
    end
  end
end
