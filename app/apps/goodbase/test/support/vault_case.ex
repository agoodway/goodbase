defmodule GoodBase.VaultCase do
  @moduledoc """
  Test case for the vault. It changes application config and OS env vars,
  so use it with `async: false`:

      use GoodBase.VaultCase, async: false

  `declare/1` registers namespaces through a test source, `put_os_env/2` sets
  key variables, and `key/1` gives fixed 32-byte keys. Everything is
  restored when the test exits.
  """

  use ExUnit.CaseTemplate

  alias ExUnit.Callbacks
  alias GoodBase.TestEnv
  alias GoodBase.Vault.Namespace

  using do
    quote do
      import GoodBase.VaultCase
      alias GoodBase.Vault
      alias GoodBase.Vault.{Key, Namespace}
    end
  end

  # Registered first so it runs last, after the config and env restores. It
  # puts back the keyrings published before the test rather than resolving
  # them again, which would run key checks after the test's sandbox owner
  # has stopped.
  setup do
    published = published_keyrings()
    Callbacks.on_exit(fn -> restore_keyrings(published) end)
    :ok
  end

  defp published_keyrings do
    ids = :persistent_term.get({GoodBase.Vault, :namespaces}, [])
    {ids, Map.new(ids, &{&1, :persistent_term.get({GoodBase.Vault, &1})})}
  end

  defp restore_keyrings({ids, entries}) do
    current = :persistent_term.get({GoodBase.Vault, :namespaces}, [])
    Enum.each(entries, fn {id, entry} -> :persistent_term.put({GoodBase.Vault, id}, entry) end)
    :persistent_term.put({GoodBase.Vault, :namespaces}, ids)
    Enum.each(current -- ids, &:persistent_term.erase({GoodBase.Vault, &1}))
  end

  defmodule Source do
    @moduledoc "A `GoodBase.Vault.Source` whose declarations a test sets with `GoodBase.VaultCase.declare/1`."
    @behaviour GoodBase.Vault.Source

    @impl true
    def namespaces, do: Application.get_env(:goodbase, __MODULE__, [])
  end

  defmodule FakeKMS do
    @moduledoc """
    A `GoodBase.Vault.KMS` that "wraps" a key by prefixing it. Unwrapping
    `"fail"` returns an error, for boot failure tests.
    """
    @behaviour GoodBase.Vault.KMS

    @prefix "fake-kms:"

    @doc "The wrapped form of `key`."
    def wrap(<<_::256>> = key), do: @prefix <> key

    @impl true
    def unwrap(@prefix <> <<key::binary-size(32)>>, _context), do: {:ok, key}
    def unwrap(_wrapped, _context), do: {:error, :unwrap_failed}
  end

  @doc "A fixed 32-byte key; the same `n` always gives the same key."
  @spec key(term()) :: <<_::256>>
  def key(n), do: :crypto.hash(:sha256, "goodbase vault test key #{n}")

  @doc "`key/1` in base64, the form env vars hold."
  @spec encoded_key(term()) :: String.t()
  def encoded_key(n), do: Base.encode64(key(n))

  @doc "Declares `specs` as user-app namespaces for this test."
  @spec declare([Namespace.spec()]) :: :ok
  def declare(specs) when is_list(specs) do
    TestEnv.put_env_on_exit(:goodbase, Source, specs)
    config = Application.get_env(:goodbase, GoodBase.Vault, [])
    sources = Keyword.get(config, :sources, [])

    TestEnv.put_env_on_exit(
      :goodbase,
      GoodBase.Vault,
      Keyword.put(config, :sources, Enum.uniq([Source | sources]))
    )
  end

  @doc "Merges `opts` into `config :goodbase, GoodBase.Vault` for this test."
  @spec put_vault_config(keyword()) :: :ok
  def put_vault_config(opts) do
    config = Application.get_env(:goodbase, GoodBase.Vault, [])
    TestEnv.put_env_on_exit(:goodbase, GoodBase.Vault, Keyword.merge(config, opts))
  end

  @doc """
  Resolves and publishes every keyring, so this test's `declare/1`, config
  and env vars take effect. Raises `GoodBase.Vault.BootError` like boot.
  """
  @spec load_vault!() :: :ok
  def load_vault!, do: GoodBase.Vault.reload()

  @doc "Sets an OS env var, or deletes it for `nil`, for this test."
  @spec put_os_env(String.t(), String.t() | nil) :: :ok
  def put_os_env(name, value) do
    original = System.get_env(name)
    set_os_env(name, value)
    Callbacks.on_exit(fn -> set_os_env(name, original) end)
  end

  defp set_os_env(name, nil), do: System.delete_env(name)
  defp set_os_env(name, value), do: System.put_env(name, value)
end
