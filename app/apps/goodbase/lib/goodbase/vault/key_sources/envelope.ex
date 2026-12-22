defmodule GoodBase.Vault.KeySources.Envelope do
  @moduledoc """
  A data key wrapped by a KMS. Declare it on a namespace with
  `key_source: {GoodBase.Vault.KeySources.Envelope, env: "MY_WRAPPED_KEY", kms: MyApp.KMS}`.

  Options:

    * `env:` - the variable holding the base64-encoded wrapped key; the
      variable named `env <> "_PREVIOUS"` holds a decrypt-only one.
    * `kms:` - a module implementing `GoodBase.Vault.KMS`.
    * `context:` - a map passed to `unwrap/2`, with `namespace` added.

  Each wrapped key is unwrapped once per fetch. Errors name the variable and
  KMS module, never the wrapped value.
  """

  @behaviour GoodBase.Vault.KeySource

  alias GoodBase.Vault.{Keyring, Namespace}

  @impl true
  def fetch(%Namespace{} = ns, opts) do
    env = Keyword.fetch!(opts, :env)
    kms = Keyword.fetch!(opts, :kms)
    context = opts |> Keyword.get(:context, %{}) |> Map.new() |> Map.put(:namespace, ns.id)

    with {:ok, current} <- unwrap(ns, env, kms, context, :active),
         {:ok, previous} <- previous(ns, env <> "_PREVIOUS", kms, context) do
      {:ok, [current | previous]}
    end
  end

  defp previous(ns, name, kms, context) do
    case unwrap(ns, name, kms, context, :decrypt_only) do
      :unset -> {:ok, []}
      {:ok, key} -> {:ok, [key]}
      error -> error
    end
  end

  defp unwrap(ns, name, kms, context, state) do
    with {:ok, wrapped} <- read(name),
         {:ok, key} <- call(kms, wrapped, context, name) do
      {:ok, Keyring.aes_key(ns.id, key, state, __MODULE__)}
    end
  end

  defp read(name) do
    case name |> System.get_env("") |> String.trim() do
      "" ->
        :unset

      encoded ->
        case Base.decode64(encoded) do
          {:ok, wrapped} -> {:ok, wrapped}
          :error -> {:error, "#{name} must hold a base64-encoded wrapped key"}
        end
    end
  end

  defp call(kms, wrapped, context, name) do
    case kms.unwrap(wrapped, context) do
      {:ok, <<_::256>> = key} ->
        {:ok, key}

      {:error, reason} when is_atom(reason) ->
        {:error, failed(kms, name) <> " (#{inspect(reason)})"}

      _other ->
        {:error, failed(kms, name)}
    end
  end

  defp failed(kms, name), do: "#{inspect(kms)} could not unwrap the key in #{name}"
end
