defmodule GoodBase.Vault.Shim do
  @moduledoc """
  Turns a module into a `Cloak.Vault` backed by one `GoodBase.Vault`
  namespace, so `cloak_ecto` types and code written against an app's own
  Cloak vault keep working after the app moves to the core vault:

      defmodule GoodBase.Webhooks.Vault do
        use GoodBase.Vault.Shim, namespace: "webhooks.signing_secrets"
      end

      defmodule GoodBase.Webhooks.Encrypted.Binary do
        use Cloak.Ecto.Binary, vault: GoodBase.Webhooks.Vault
      end

  The module gets every `Cloak.Vault` callback: `encrypt/1`, `encrypt!/1`,
  `encrypt/2`, `encrypt!/2`, `decrypt/1`, `decrypt!/1` and `json_library/0`.
  Errors are returned as `{:error, exception}`, the shape `Cloak.Vault`
  promises and `cloak_ecto` matches on, holding a `GoodBase.Vault.NoKeyError`
  or `GoodBase.Vault.DecryptError`; the `!` variants raise that exception.

  The namespace's keyring has one active key, so the cipher label that
  `encrypt/2` and `encrypt!/2` take is ignored: every value is encrypted with
  the active key, and read back with whichever key its tag names.

  The module starts no process. It keeps `start_link/1` and `child_spec/1`,
  which return `:ignore`, so a supervisor that listed the old Cloak vault
  needs no change. The namespace must be a literal valid ID (see
  `GoodBase.Vault.Namespace.valid_id?/1`) when the module compiles.
  """

  alias GoodBase.Vault.Namespace

  defmacro __using__(opts) do
    namespace = opts |> Keyword.get(:namespace) |> Macro.expand(__CALLER__)

    unless Namespace.valid_id?(namespace) do
      raise ArgumentError,
            "use GoodBase.Vault.Shim needs a literal, valid `namespace:` option, " <>
              "such as \"my_app.secrets\", got: #{Macro.to_string(namespace)}"
    end

    quote bind_quoted: [namespace: namespace] do
      @behaviour Cloak.Vault

      @vault_namespace namespace

      @doc "Starts nothing; the core vault holds the keys."
      @spec start_link(keyword()) :: :ignore
      def start_link(_opts \\ []), do: :ignore

      @doc false
      @spec child_spec(keyword()) :: Supervisor.child_spec()
      def child_spec(opts) do
        %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}, type: :worker}
      end

      @impl Cloak.Vault
      @spec encrypt(binary()) :: {:ok, binary()} | {:error, GoodBase.Vault.error()}
      def encrypt(plaintext), do: GoodBase.Vault.encrypt(@vault_namespace, plaintext)

      @impl Cloak.Vault
      @spec encrypt!(binary()) :: binary()
      def encrypt!(plaintext), do: GoodBase.Vault.encrypt!(@vault_namespace, plaintext)

      @impl Cloak.Vault
      @spec encrypt(binary(), atom()) :: {:ok, binary()} | {:error, GoodBase.Vault.error()}
      def encrypt(plaintext, _label), do: encrypt(plaintext)

      @impl Cloak.Vault
      @spec encrypt!(binary(), atom()) :: binary()
      def encrypt!(plaintext, _label), do: encrypt!(plaintext)

      @impl Cloak.Vault
      @spec decrypt(binary()) :: {:ok, binary()} | {:error, GoodBase.Vault.error()}
      def decrypt(ciphertext), do: GoodBase.Vault.decrypt(@vault_namespace, ciphertext)

      @impl Cloak.Vault
      @spec decrypt!(binary()) :: binary()
      def decrypt!(ciphertext), do: GoodBase.Vault.decrypt!(@vault_namespace, ciphertext)

      @impl Cloak.Vault
      @spec json_library() :: module()
      def json_library, do: Jason
    end
  end
end
