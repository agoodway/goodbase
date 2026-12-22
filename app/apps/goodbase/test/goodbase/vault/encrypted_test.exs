defmodule GoodBase.Vault.EncryptedTest do
  use GoodBase.VaultCase, async: false

  alias Cloak.Tags.Encoder
  alias GoodBase.Repo
  alias GoodBase.Vault.{DecryptError, NoKeyError}
  alias GoodBase.Vault.Encrypted.Binary, as: EncryptedBinary
  alias GoodBase.Vault.Encrypted.Map, as: EncryptedMap

  @namespace "encrypted.test"

  defmodule Secret do
    @moduledoc false
    use Ecto.Schema

    schema "vault_encrypted_secrets" do
      field :token, EncryptedBinary, namespace: "encrypted.test"
      field :settings, EncryptedMap, namespace: "encrypted.test"
    end
  end

  defmodule Undeclared do
    @moduledoc false
    use Ecto.Schema

    schema "vault_encrypted_secrets" do
      field :token, EncryptedBinary, namespace: "encrypted.undeclared"
    end
  end

  setup tags do
    GoodBase.DataCase.setup_sandbox(tags)

    Repo.query!("""
    CREATE TEMP TABLE vault_encrypted_secrets (
      id bigserial PRIMARY KEY,
      token bytea,
      settings bytea
    ) ON COMMIT DROP
    """)

    declare([[id: @namespace]])
    {env, _previous} = Namespace.dedicated_env(@namespace)
    put_os_env(env, encoded_key(1))
    load_vault!()
    :ok
  end

  defp stored(id) do
    %{rows: [[token, settings]]} =
      Repo.query!("SELECT token, settings FROM vault_encrypted_secrets WHERE id = $1", [id])

    {token, settings}
  end

  defp active_tag, do: Encoder.encode("GBV1." <> Vault.status(@namespace).active)

  test "stores ciphertext under the active key's tag and reads back the plain values" do
    settings = %{"region" => "eu", "retries" => 3}
    secret = Repo.insert!(%Secret{token: "whsec_plain", settings: settings})

    {token, stored_settings} = stored(secret.id)
    tag = active_tag()

    assert String.starts_with?(token, tag)
    assert String.starts_with?(stored_settings, tag)
    refute token =~ "whsec_plain"
    refute stored_settings =~ "region"

    assert %Secret{token: "whsec_plain", settings: ^settings} = Repo.get!(Secret, secret.id)
  end

  test "map keys read back as strings" do
    secret = Repo.insert!(%Secret{settings: %{region: "eu"}})
    assert Repo.get!(Secret, secret.id).settings == %{"region" => "eu"}
  end

  test "nil is stored and read as nil" do
    secret = Repo.insert!(%Secret{token: nil, settings: nil})

    assert stored(secret.id) == {nil, nil}
    assert %Secret{token: nil, settings: nil} = Repo.get!(Secret, secret.id)
  end

  test "an undeclared namespace raises instead of storing plain text" do
    assert_raise NoKeyError, ~r/encrypted.undeclared/, fn ->
      Repo.insert!(%Undeclared{token: "whsec_plain"})
    end

    assert %{rows: []} = Repo.query!("SELECT token FROM vault_encrypted_secrets")
  end

  test "a value no key in the keyring wrote raises on load" do
    %{rows: [[id]]} =
      Repo.query!(
        "INSERT INTO vault_encrypted_secrets (token) VALUES ($1) RETURNING id",
        [Encoder.encode("GBV1.ffffffff") <> :crypto.strong_rand_bytes(40)]
      )

    assert_raise DecryptError, fn -> Repo.get!(Secret, id) end
  end

  test "cast accepts only the field's kind of value" do
    token = Secret.__schema__(:type, :token)
    settings = Secret.__schema__(:type, :settings)

    assert Ecto.Type.cast(token, "abc") == {:ok, "abc"}
    assert Ecto.Type.cast(token, nil) == {:ok, nil}
    assert Ecto.Type.cast(token, 123) == :error
    assert Ecto.Type.cast(token, %{}) == :error

    assert Ecto.Type.cast(settings, %{"a" => 1}) == {:ok, %{"a" => 1}}
    assert Ecto.Type.cast(settings, "abc") == :error
    assert Ecto.Type.cast(settings, [1]) == :error
  end

  test "the field types are binary columns and dump into embeds" do
    for field <- [:token, :settings] do
      type = Secret.__schema__(:type, field)
      assert Ecto.Type.type(type) == :binary
      assert Ecto.Type.embed_as(type, :json) == :dump
    end
  end

  test "equal? compares the plain values" do
    token = Secret.__schema__(:type, :token)
    assert Ecto.Type.equal?(token, "a", "a")
    refute Ecto.Type.equal?(token, "a", "b")

    settings = Secret.__schema__(:type, :settings)
    assert Ecto.Type.equal?(settings, %{"a" => 1}, %{"a" => 1})
    refute Ecto.Type.equal?(settings, %{"a" => 1}, %{"a" => 2})
  end

  test "init/1 rejects a missing or invalid namespace" do
    for type <- [EncryptedBinary, EncryptedMap],
        opts <- [[], [namespace: "Bad Namespace"], [namespace: "single"], [namespace: :atom]] do
      assert_raise ArgumentError, ~r/namespace/, fn ->
        Ecto.ParameterizedType.init(type, [field: :token, schema: Secret] ++ opts)
      end
    end
  end

  test "a schema with an invalid namespace fails to compile" do
    assert_raise ArgumentError, ~r/namespace/, fn ->
      Code.compile_quoted(
        quote do
          defmodule GoodBase.Vault.EncryptedTest.Invalid do
            use Ecto.Schema

            schema "invalid" do
              field :token, GoodBase.Vault.Encrypted.Binary, namespace: "Not.Valid"
            end
          end
        end
      )
    end
  end
end
