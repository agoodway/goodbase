defmodule GoodBase.Issues.CloudIPBlocker.Store do
  @moduledoc """
  Stores and queries the compiled `Iptrie` of cloud provider CIDR ranges in
  `:persistent_term` for lock-free per-request IP lookups.
  """

  require Logger

  @key {GoodBase.Issues, :cloud_ip_trie}

  @doc """
  Builds an `Iptrie` from `cidr_blocks`, stores it in `:persistent_term`, and
  returns it. Invalid or non-binary CIDR entries are dropped with a warning.
  """
  @spec build_and_put([String.t()]) :: Iptrie.t()
  def build_and_put(cidr_blocks) when is_list(cidr_blocks) do
    entries =
      cidr_blocks
      |> Enum.filter(fn cidr ->
        if valid_cidr?(cidr) do
          true
        else
          Logger.warning(
            "GoodBase.Issues.CloudIPBlocker.Store: Dropping invalid CIDR entry: #{inspect(cidr)}"
          )

          false
        end
      end)
      |> Enum.map(fn cidr -> {cidr, true} end)

    trie = Iptrie.new(entries)
    :persistent_term.put(@key, trie)
    trie
  end

  @doc "Stores a prebuilt `Iptrie` in `:persistent_term`."
  @spec put(Iptrie.t()) :: :ok
  def put(trie) do
    :persistent_term.put(@key, trie)
    :ok
  end

  @doc "Returns the stored `Iptrie`, or `nil` when none is loaded."
  @spec get() :: Iptrie.t() | nil
  def get do
    :persistent_term.get(@key, nil)
  end

  @doc "Removes the stored `Iptrie` from `:persistent_term`."
  @spec clear() :: :ok
  def clear do
    _ = :persistent_term.erase(@key)
    :ok
  end

  @doc """
  Looks up an IP tuple in the stored trie. Returns `true` if matched, `false` if
  not matched, or `nil` if no trie is loaded yet.
  """
  @spec lookup(:inet.ip_address()) :: boolean() | nil
  def lookup(ip_tuple) when is_tuple(ip_tuple) do
    case get() do
      nil -> nil
      trie -> Iptrie.lookup(trie, ip_tuple) != nil
    end
  end

  defp valid_cidr?(cidr) when is_binary(cidr) do
    _ = Pfx.new(cidr)
    true
  rescue
    ArgumentError -> false
  end

  defp valid_cidr?(_other), do: false
end
