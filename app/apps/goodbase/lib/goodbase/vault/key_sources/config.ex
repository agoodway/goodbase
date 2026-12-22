defmodule GoodBase.Vault.KeySources.Config do
  @moduledoc """
  Keys from a Cloak-style `ciphers:` keyword list, such as
  `[default: {GoodBase.Vault.Ciphers.AESGCM, key: key}, previous: {...}]`.
  The first cipher is `:active` and the rest are `:decrypt_only`, as in a
  Cloak vault.

  A `GoodBase.Vault.Ciphers.AESGCM` cipher gets the namespace and, without
  a `:tag`, the `GBV1.<kid>` tag. Any other cipher module must export the
  `Cloak.Cipher` callbacks and set a `:tag`.

  Options: `ciphers:`, `source:` (`:config` by default) and `where:`, which
  names the config in problems.
  """

  @behaviour GoodBase.Vault.KeySource

  alias GoodBase.Vault.Ciphers.AESGCM
  alias GoodBase.Vault.{Key, Keyring, Namespace}

  @impl true
  def fetch(%Namespace{} = ns, opts) do
    source = Keyword.get(opts, :source, :config)
    where = Keyword.get(opts, :where, "config :goodbase, GoodBase.Vault")

    case Keyword.get(opts, :ciphers) do
      ciphers when ciphers in [nil, []] -> :unset
      ciphers when is_list(ciphers) -> keys(ns, ciphers, source, where)
      _other -> {:error, "#{where} ciphers must be a keyword list"}
    end
  end

  defp keys(ns, ciphers, source, where) do
    ciphers
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {entry, index}, {:ok, keys} ->
      state = if index == 0, do: :active, else: :decrypt_only

      case key(ns, entry, state, source) do
        {:ok, key} -> {:cont, {:ok, [key | keys]}}
        {:error, message} -> {:halt, {:error, "#{where} #{message}"}}
      end
    end)
    |> case do
      {:ok, keys} -> {:ok, Enum.reverse(keys)}
      error -> error
    end
  end

  defp key(ns, {label, {AESGCM, opts}}, state, source) when is_list(opts) do
    case Keyword.get(opts, :key) do
      <<_::256>> = raw ->
        opts =
          opts
          |> Keyword.put_new(:namespace, ns.id)
          |> Keyword.put_new_lazy(:tag, fn -> "GBV1." <> Keyring.key_id(raw) end)

        {:ok,
         %Key{
           id: Keyring.key_id(raw),
           tag: opts[:tag],
           cipher: {AESGCM, opts},
           state: state,
           source: source
         }}

      _other ->
        {:error, "cipher #{inspect(label)} needs a 32-byte :key"}
    end
  end

  defp key(_ns, {label, {module, opts}}, state, source) when is_atom(module) and is_list(opts) do
    cond do
      not Keyring.cipher?(module) ->
        {:error,
         "cipher #{inspect(label)}: #{inspect(module)} must export encrypt/2, decrypt/2 and can_decrypt?/2"}

      not is_binary(opts[:tag]) or opts[:tag] == "" ->
        {:error, "cipher #{inspect(label)} has no :tag"}

      true ->
        id = if is_binary(opts[:key]), do: Keyring.key_id(opts[:key]), else: opts[:tag]
        {:ok, %Key{id: id, tag: opts[:tag], cipher: {module, opts}, state: state, source: source}}
    end
  end

  defp key(_ns, {label, _cipher}, _state, _source) when is_atom(label),
    do: {:error, "cipher #{inspect(label)} must be {module, opts}"}

  defp key(_ns, _entry, _state, _source), do: {:error, "ciphers must be a keyword list"}
end
