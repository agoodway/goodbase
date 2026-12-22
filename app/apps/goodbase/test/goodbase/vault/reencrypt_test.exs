defmodule GoodBase.Vault.ReencryptTest do
  use GoodBase.VaultCase, async: false

  import Ecto.Query
  import ExUnit.CaptureLog

  alias Cloak.Ciphers.AES.GCM
  alias Cloak.Tags.Decoder
  alias Ecto.Adapters.SQL
  alias GoodBase.{Repo, TestEnv}
  alias GoodBase.Vault.{NoKeyError, Reencrypt}

  defmodule Row do
    use Ecto.Schema

    schema "vault_reencrypt_test_rows" do
      field :secret, :binary
      field :previous_secret, :binary, source: :old_secret
    end
  end

  defmodule Custom do
    @behaviour GoodBase.Vault.Reencryptor

    @impl true
    def reencrypt(namespace, batch_size) do
      send(Application.get_env(:goodbase, __MODULE__), {:reencrypt, namespace, batch_size})
      {:ok, 7}
    end
  end

  @ns "testapp.reencrypt"
  @custom "testapp.custom"
  @table "vault_reencrypt_test_rows"
  @env "GOODBASE_VAULT_KEY_TESTAPP__REENCRYPT"
  @legacy_env "TESTAPP_REENCRYPT_CLOAK_KEY"

  setup do
    GoodBase.DataCase.setup_sandbox(%{async: false})

    SQL.query!(
      Repo,
      "CREATE TABLE #{@table} (id bigserial PRIMARY KEY, secret bytea, old_secret bytea)"
    )

    declare([
      [
        id: @ns,
        legacy_env: {@legacy_env, @legacy_env <> "_PREVIOUS"},
        reencrypt: [{Row, [:secret, :previous_secret]}]
      ],
      [id: @custom, reencrypt: Custom]
    ])

    put_os_env(@env, encoded_key(1))
    put_os_env(@env <> "_PREVIOUS", nil)
    put_os_env(@legacy_env, encoded_key(3))
    put_os_env(@legacy_env <> "_PREVIOUS", nil)
    put_os_env("GOODBASE_VAULT_KEY_TESTAPP__CUSTOM", encoded_key(5))
    load_vault!()
    :ok
  end

  test "rows written under an old key end on the active key with the same plain text" do
    a = insert(Vault.encrypt!(@ns, "alpha"), Vault.encrypt!(@ns, "alpha-old"))
    b = insert(Vault.encrypt!(@ns, "bravo"), nil)
    c = insert(Vault.encrypt!(@ns, "charlie"), Vault.encrypt!(@ns, "charlie-old"))

    assert Reencrypt.status(@ns) == %{@ns => %{key_id(1) => 5}}

    rotate()
    assert Reencrypt.status(@ns) == %{@ns => %{key_id(1) => 5}}

    assert Reencrypt.run(@ns, batch_size: 2) == {:ok, %{@ns => 5}}
    assert Reencrypt.status(@ns) == %{@ns => %{key_id(2) => 5}}

    assert plain(a) == {"alpha", "alpha-old"}
    assert plain(b) == {"bravo", nil}
    assert plain(c) == {"charlie", "charlie-old"}

    for id <- [a, b, c],
        value <- Tuple.to_list(raw(id)),
        value != nil,
        do: assert(tag(value) == "GBV1." <> key_id(2))

    before = Enum.map([a, b, c], &raw/1)
    assert Reencrypt.run(@ns) == {:ok, %{@ns => 0}}
    assert Enum.map([a, b, c], &raw/1) == before
  end

  test "a value changed between read and write is not overwritten" do
    a = insert(Vault.encrypt!(@ns, "alpha"), nil)
    b = insert(Vault.encrypt!(@ns, "bravo"), nil)
    rotate()

    concurrent = Vault.encrypt!(@ns, "written meanwhile")
    test_pid = self()
    handler = {__MODULE__, make_ref()}

    :telemetry.attach(
      handler,
      [:goodbase, :vault, :decrypt],
      fn _event, _measurements, _metadata, _config ->
        if self() == test_pid and Process.put(:concurrent_written, true) == nil do
          from(r in @table, where: r.id == ^a) |> Repo.update_all(set: [secret: concurrent])
        end
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    assert Reencrypt.run(@ns, batch_size: 1) == {:ok, %{@ns => 1}}
    assert raw(a) == {concurrent, nil}
    assert plain(a) == {"written meanwhile", nil}
    assert plain(b) == {"bravo", nil}
    assert Reencrypt.status(@ns) == %{@ns => %{key_id(2) => 2}}
  end

  test "legacy AES.GCM rows and GBV1 rows all end on the active key" do
    legacy = legacy_encrypt("legacy", key(3))
    a = insert(legacy, Vault.encrypt!(@ns, "current"))

    assert Reencrypt.status(@ns) == %{@ns => %{key_id(3) => 1, key_id(1) => 1}}

    rotate()
    assert Reencrypt.run(@ns) == {:ok, %{@ns => 2}}
    assert Reencrypt.status(@ns) == %{@ns => %{key_id(2) => 2}}
    assert plain(a) == {"legacy", "current"}
  end

  test "values whose key is not in the keyring are counted and left untouched" do
    stranger = legacy_encrypt("stranger", key(9))
    a = insert(stranger, Vault.encrypt!(@ns, "known"))
    rotate()

    assert Reencrypt.status(@ns) == %{@ns => %{:unknown => 1, key_id(1) => 1}}

    log =
      capture_log(fn -> assert Reencrypt.run(@ns) == {:ok, %{@ns => 1}} end)

    assert log =~ @ns
    assert log =~ "1 stored values"
    refute log =~ "stranger"
    assert elem(raw(a), 0) == stranger
    assert Reencrypt.status(@ns) == %{@ns => %{:unknown => 1, key_id(2) => 1}}
  end

  test "a module target runs the namespace's Reencryptor" do
    TestEnv.put_env_on_exit(:goodbase, Custom, self())

    assert Reencrypt.run(@custom, batch_size: 3) == {:ok, %{@custom => 7}}
    assert_received {:reencrypt, %Namespace{id: @custom}, 3}
    assert Reencrypt.status(@custom) == %{@custom => %{}}
  end

  test "an undeclared namespace is an error" do
    assert {:error, %NoKeyError{namespace: "testapp.missing", reason: :undeclared}} =
             Reencrypt.run("testapp.missing")
  end

  defp rotate do
    put_os_env(@env, encoded_key(2))
    put_os_env(@env <> "_PREVIOUS", encoded_key(1))
    load_vault!()
  end

  defp key_id(n), do: key_id_of(key(n))

  defp legacy_encrypt(plaintext, key) do
    tag = "AES.GCM." <> key_id_of(key)

    {:ok, ciphertext} =
      GCM.encrypt(plaintext, tag: tag, key: key, iv_length: 12)

    ciphertext
  end

  defp key_id_of(key),
    do: :crypto.hash(:sha256, key) |> Base.encode16(case: :lower) |> binary_part(0, 8)

  defp tag(value), do: Decoder.decode(value).tag

  defp insert(secret, previous) do
    {1, [%{id: id}]} =
      Repo.insert_all(Row, [%{secret: secret, previous_secret: previous}], returning: [:id])

    id
  end

  defp raw(id),
    do: Repo.one!(from(r in @table, where: r.id == ^id, select: {r.secret, r.old_secret}))

  defp plain(id) do
    {secret, previous} = raw(id)
    {decrypt(secret), decrypt(previous)}
  end

  defp decrypt(nil), do: nil
  defp decrypt(value), do: Vault.decrypt!(@ns, value)
end
