defmodule GoodBase.Vault.KeySources.Env do
  @moduledoc """
  A key from an env var holding a base64-encoded 32-byte value, as a
  `GoodBase.Vault.Ciphers.AESGCM` key tagged `GBV1.<kid>`.

  Options: `env:` (the variable), `state:` (`:active` by default) and
  `source:` (the `GoodBase.Vault.Key` source, `:dedicated_env` by default).
  An unset or blank variable is `:unset`.
  """

  @behaviour GoodBase.Vault.KeySource

  alias GoodBase.Vault.{Keyring, Namespace}

  @impl true
  def fetch(%Namespace{} = ns, opts) do
    name = Keyword.fetch!(opts, :env)

    case read(name) do
      :unset ->
        :unset

      {:ok, key} ->
        state = Keyword.get(opts, :state, :active)
        {:ok, [Keyring.aes_key(ns.id, key, state, Keyword.get(opts, :source, :dedicated_env))]}

      :error ->
        {:error, malformed(name)}
    end
  end

  @doc "Reads `name` as a base64-encoded 32-byte key."
  @spec read(String.t()) :: {:ok, <<_::256>>} | :unset | :error
  def read(name) do
    case name |> System.get_env("") |> String.trim() do
      "" ->
        :unset

      encoded ->
        case Base.decode64(encoded) do
          {:ok, <<_::256>> = key} -> {:ok, key}
          _other -> :error
        end
    end
  end

  @doc "The problem for a malformed key variable; it names the variable, never its value."
  @spec malformed(String.t()) :: String.t()
  def malformed(name),
    do: "#{name} must be a base64-encoded 32-byte value (`openssl rand -base64 32`)"
end
