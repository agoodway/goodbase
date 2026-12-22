defmodule GoodBase.Vault.Reencrypt do
  @moduledoc """
  Rewrites stored values onto their namespace's active key after a rotation,
  and counts stored values per key.

  A namespace's `:reencrypt` declaration names what to walk: a list of
  `{schema, [field]}` targets, or a module implementing
  `GoodBase.Vault.Reencryptor`.

  For a schema target the engine reads the schema's table without loading
  it through the schema, so encrypted Ecto types never decrypt on load. It
  walks the table in primary key order, `batch_size` rows at a time, and for
  each field:

    * skips `nil` and values already written by the active key;
    * leaves values whose tag matches no key in the keyring untouched, and
      logs how many there were;
    * decrypts the rest, encrypts them with the active key, and writes them
      with `UPDATE ... WHERE pk = $1 AND column = <value read>`, so a write
      made after the read is never overwritten.

  A second run rewrites nothing. Schema targets need a single-column primary
  key. The vault (`GoodBase.Vault.Server`) and the repo must be running; in a
  release use `GoodBase.Release.vault_reencrypt/1` and
  `GoodBase.Release.vault_status/0`.
  """

  import Ecto.Query

  require Logger

  alias Cloak.Tags.Decoder
  alias GoodBase.Repo
  alias GoodBase.Vault
  alias GoodBase.Vault.{Namespace, NoKeyError, Registry, Server}

  @default_batch_size 500

  @typedoc "Values per key ID; `:unknown` counts values whose tag matches no key."
  @type counts :: %{optional(Vault.key_id() | :unknown) => non_neg_integer()}

  @doc """
  Re-encrypts every value of `namespace` (or of every declared namespace
  with `:all`) that its active key did not write. Returns the number of
  values rewritten per namespace.

  With `:all`, namespaces that declare nothing to re-encrypt, are
  `check_only`, or have no active key are left out. A single namespace that
  is not declared or has no active key returns a `GoodBase.Vault.NoKeyError`.

  Options: `:batch_size` (default #{@default_batch_size}).
  """
  @spec run(Vault.namespace() | :all, keyword()) ::
          {:ok, %{Vault.namespace() => non_neg_integer()}} | {:error, term()}
  def run(namespace, opts \\ []) do
    batch_size = Keyword.get(opts, :batch_size, @default_batch_size)

    with {:ok, rings} <- keyrings(namespace) do
      Enum.reduce_while(rings, {:ok, %{}}, &run_ring(&1, &2, batch_size))
    end
  end

  defp run_ring(ring, {:ok, acc}, batch_size) do
    case run_namespace(ring, batch_size) do
      {:ok, count} -> {:cont, {:ok, Map.put(acc, ring.namespace.id, count)}}
      {:error, reason} -> {:halt, {:error, {ring.namespace.id, reason}}}
    end
  end

  @doc """
  Counts the stored non-nil values of `namespace` (or of every declared
  namespace with `:all`) per key ID that wrote them. Values whose tag
  matches no key count under `:unknown`. A namespace whose `:reencrypt` is a
  module reports an empty map, since only the module knows where its values
  live.
  """
  @spec status(Vault.namespace() | :all) :: %{Vault.namespace() => counts()}
  def status(namespace) do
    case keyrings(namespace, true) do
      {:ok, rings} -> Map.new(rings, &{&1.namespace.id, status_namespace(&1)})
      {:error, reason} -> raise_error(reason)
    end
  end

  defp raise_error(%NoKeyError{} = error), do: raise(error)
  defp raise_error(problems), do: raise(ArgumentError, Enum.join(List.wrap(problems), "\n"))

  # Keyrings

  defp keyrings(namespace, include_keyless? \\ false)

  defp keyrings(:all, include_keyless?) do
    with {:ok, namespaces} <- Registry.namespaces() do
      rings =
        for %Namespace{check_only: false, reencrypt: targets} = ns <- namespaces,
            targets != [],
            {:ok, ring} <- [Server.fetch(ns.id)],
            include_keyless? or ring.active != nil,
            do: ring

      {:ok, Enum.sort_by(rings, & &1.namespace.id)}
    end
  end

  defp keyrings(namespace, include_keyless?) when is_binary(namespace) do
    case Server.fetch(namespace) do
      {:ok, %{active: nil}} when not include_keyless? ->
        {:error, %NoKeyError{namespace: namespace, reason: :no_key}}

      {:ok, ring} ->
        {:ok, [ring]}

      :error ->
        {:error, %NoKeyError{namespace: namespace, reason: :undeclared}}
    end
  end

  # Re-encryption

  defp run_namespace(%{namespace: %Namespace{reencrypt: module} = ns}, batch_size)
       when is_atom(module) do
    module.reencrypt(ns, batch_size)
  end

  defp run_namespace(%{namespace: %Namespace{reencrypt: targets}} = ring, batch_size) do
    {count, unknown} =
      Enum.reduce(targets, {0, 0}, fn {schema, fields}, {count, unknown} ->
        {c, u} = reencrypt_target(ring, table(schema, fields), batch_size)
        {count + c, unknown + u}
      end)

    if unknown > 0 do
      Logger.warning(
        "vault namespace #{inspect(ring.namespace.id)} has #{unknown} stored values whose " <>
          "key is not in its keyring; they were left unchanged"
      )
    end

    {:ok, count}
  end

  defp reencrypt_target(ring, table, batch_size) do
    reduce_batches(table, batch_size, {0, 0}, fn {pk, values}, acc ->
      table.columns
      |> Enum.zip(values)
      |> Enum.reduce(acc, &reencrypt_value(&1, &2, ring, table, pk))
    end)
  end

  defp reencrypt_value({column, value}, {count, unknown}, ring, table, pk) do
    case classify(value, ring) do
      :skip -> {count, unknown}
      :unknown -> {count, unknown + 1}
      :rewrite -> {count + rewrite(ring, table, pk, column, value), unknown}
    end
  end

  defp classify(nil, _ring), do: :skip

  defp classify(value, ring) do
    case key_for(value, ring) do
      nil -> :unknown
      key when key.tag == ring.active.tag -> :skip
      _key -> :rewrite
    end
  end

  defp rewrite(ring, table, pk, column, old) do
    namespace = ring.namespace.id
    new = Vault.encrypt!(namespace, Vault.decrypt!(namespace, old))

    {updated, _} =
      table
      |> base_query()
      |> where([r], field(r, ^table.pk) == ^pk and field(r, ^column) == ^old)
      |> Repo.update_all(set: [{column, new}])

    updated
  end

  # Status

  defp status_namespace(%{namespace: %Namespace{reencrypt: module}}) when is_atom(module),
    do: %{}

  defp status_namespace(%{namespace: %Namespace{reencrypt: targets}} = ring) do
    Enum.reduce(targets, %{}, fn {schema, fields}, acc ->
      reduce_batches(table(schema, fields), @default_batch_size, acc, fn {_pk, values}, acc ->
        Enum.reduce(values, acc, &count_value(&1, ring, &2))
      end)
    end)
  end

  defp count_value(nil, _ring, acc), do: acc

  defp count_value(value, ring, acc) do
    id =
      case key_for(value, ring) do
        nil -> :unknown
        key -> key.id
      end

    Map.update(acc, id, 1, &(&1 + 1))
  end

  # Tags

  defp key_for(value, ring) when byte_size(value) >= 2 do
    case Decoder.decode(value) do
      %{tag: tag} -> Map.get(ring.by_tag, tag)
      :error -> nil
    end
  end

  defp key_for(_value, _ring), do: nil

  # Raw table access

  defp table(schema, fields) do
    pk =
      case schema.__schema__(:primary_key) do
        [pk] ->
          schema.__schema__(:field_source, pk)

        other ->
          raise ArgumentError,
                "vault re-encryption needs #{inspect(schema)} to have a single-column " <>
                  "primary key, got: #{inspect(other)}"
      end

    columns =
      for field <- fields do
        schema.__schema__(:field_source, field) ||
          raise ArgumentError, "#{inspect(schema)} has no field #{inspect(field)}"
      end

    %{
      source: schema.__schema__(:source),
      prefix: schema.__schema__(:prefix),
      pk: pk,
      columns: columns
    }
  end

  defp base_query(table) do
    query = from(r in table.source)
    if table.prefix, do: put_query_prefix(query, table.prefix), else: query
  end

  defp reduce_batches(table, batch_size, acc, fun),
    do: reduce_batches(table, batch_size, :start, acc, fun)

  defp reduce_batches(table, batch_size, after_pk, acc, fun) do
    rows =
      table
      |> base_query()
      |> after_pk(table.pk, after_pk)
      |> order_by([r], asc: field(r, ^table.pk))
      |> limit(^batch_size)
      |> select([r], map(r, ^Enum.uniq([table.pk | table.columns])))
      |> Repo.all()
      |> Enum.map(fn row ->
        {Map.fetch!(row, table.pk), Enum.map(table.columns, &Map.fetch!(row, &1))}
      end)

    acc = Enum.reduce(rows, acc, fun)

    case List.last(rows) do
      nil -> acc
      _ when length(rows) < batch_size -> acc
      {last, _values} -> reduce_batches(table, batch_size, {:after, last}, acc, fun)
    end
  end

  defp after_pk(query, _pk, :start), do: query
  defp after_pk(query, pk, {:after, last}), do: where(query, [r], field(r, ^pk) > ^last)
end
