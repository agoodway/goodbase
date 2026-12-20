defmodule GoodBase.Search.Indexing do
  @moduledoc """
  Write-side indexing requests. Call these inside the product's authorized
  write transaction: a rollback discards the request with the source change.

      Repo.transact(fn ->
        with {:ok, product} <- Repo.insert(changeset),
             {:ok, _} <- Search.index(Products, product) do
          {:ok, product}
        end
      end)

  Async targets record durable pending work that the drain publishes after
  commit. `sync: true` (or a `sync :sync` target) publishes in the caller's
  transaction. `sync :manual` targets hold work until `process/2` or
  `release/2`.
  """
  import Ecto.Query
  alias GoodBase.Repo
  alias GoodBase.Search.Indexing.{Extract, Job, Pipeline, Store, Target}

  @doc "Requests indexing of one record of an indexed resource."
  def index(resource, record, opts \\ []), do: index_many(resource, [record], opts)

  @doc "Requests indexing of several records in one transaction."
  def index_many(resource, records, opts \\ []) when is_list(records) do
    with {:ok, target} <- resource_target(resource),
         {:ok, opts} <- Keyword.validate(opts, sync: nil) do
      in_transaction(fn ->
        identities = Enum.map(records, &identity(target, &1))
        request(target, identities, false, opts[:sync])
      end)
    else
      {:error, keys} when is_list(keys) -> {:error, {:validation, %{options: keys}}}
      error -> error
    end
  end

  @doc "Requests removal of records or IDs from the index."
  def delete(resource, records) when is_atom(resource) do
    with {:ok, target} <- resource_target(resource) do
      in_transaction(fn ->
        identities = records |> List.wrap() |> Enum.flat_map(&removal(target, &1))
        request(target, identities, true, nil)
      end)
    end
  end

  defp removal(target, %{__struct__: _} = record), do: [identity(target, record)]
  defp removal(target, id), do: known(target, to_string(id), false)

  @doc "Requests a fresh pass for IDs, rereading current data (explicit dependency refresh)."
  def refresh(resource, ids) do
    with {:ok, target} <- resource_target(resource) do
      ids = ids |> List.wrap() |> Enum.map(&to_string/1)
      in_transaction(fn -> refresh_ids(target, ids) end)
    end
  end

  defp refresh_ids(%{schema: schema, pk: pk} = target, ids) do
    type = schema.__schema__(:type, pk)
    cast = for id <- ids, {:ok, value} <- [Ecto.Type.cast(type, id)], do: value
    records = Repo.all(from(r in schema, where: field(r, ^pk) in ^cast), log: false)
    live = Enum.map(records, &identity(target, &1))
    found = MapSet.new(live, &elem(&1, 1))
    gone = for id <- ids, id not in found, row <- known(target, id, true), do: row

    with {:ok, a} <- request(target, live, false, nil),
         {:ok, b} <- request(target, gone, true, nil),
         do: {:ok, %{requested: a.requested + b.requested}}
  end

  defp known(target, id, live_only?) do
    for [account] <-
          Store.query!(
            """
            SELECT account_id::text FROM search_documents
            WHERE resource = $1 AND source_id = $2 AND (NOT $3 OR NOT deleted)
            """,
            [target.key, id, live_only?]
          ).rows,
        do: {account, id}
  end

  @doc "Processes held manual work for a resource now, waiting for the result."
  def process(module, ids \\ nil) do
    target = Target.new!(module)
    source_ids = ids && Enum.map(List.wrap(ids), &to_string/1)
    process_held(target, source_ids, Pipeline.settings(), 0, %{})
  end

  defp process_held(target, ids, settings, cursor, counts) do
    case Store.claim_held(target.key, ids, settings, cursor) do
      [] ->
        {:ok, counts}

      claims ->
        counts =
          Enum.reduce(claims, counts, fn claim, acc ->
            outcome = Pipeline.process(target, claim, settings)
            Map.update(acc, outcome, 1, &(&1 + 1))
          end)

        process_held(target, ids, settings, Enum.max_by(claims, & &1.id).id, counts)
    end
  end

  @doc "Publishes held work inline and returns the number published. Failures remain held."
  def release(module, ids \\ nil) do
    {:ok, counts} = process(module, ids)
    {:ok, Map.get(counts, :published, 0)}
  end

  @doc """
  Creates or replaces a collection document in the scope's account. Requires
  `can_write?(scope, :create | :replace)`.
  """
  def put(scope, collection, attrs) do
    with {:ok, target} <- collection_target(collection),
         {:ok, account} <- account(scope),
         {:ok, doc} <- document(attrs) do
      in_transaction(fn -> write(scope, target, account, doc) end)
    end
  end

  defp write(scope, target, account, doc) do
    exists? =
      Store.query!(
        """
        SELECT 1 FROM search_collection_originals
        WHERE account_id = $1::text::uuid AND collection = $2 AND external_id = $3 FOR UPDATE
        """,
        [account, target.key, doc.id]
      ).num_rows > 0

    if target.module.can_write?(scope, if(exists?, do: :replace, else: :create)) do
      Store.query!(
        """
        INSERT INTO search_collection_originals AS o
          (account_id, collection, external_id, title, content, format, metadata,
           inserted_at, updated_at)
        VALUES ($1::text::uuid, $2, $3, $4, $5, $6, $7, clock_timestamp(), clock_timestamp())
        ON CONFLICT (account_id, collection, external_id) DO UPDATE SET
          title = EXCLUDED.title, content = EXCLUDED.content, format = EXCLUDED.format,
          metadata = EXCLUDED.metadata, updated_at = clock_timestamp()
        """,
        [account, target.key, doc.id, doc.title, doc.content, doc.format, doc.metadata]
      )

      request(target, [{account, doc.id}], false, nil)
    else
      {:error, :unauthorized}
    end
  end

  @doc "Deletes a collection original and its index entry. Requires `can_write?(scope, :delete)`."
  def remove(scope, collection, id) when is_binary(id) do
    with {:ok, target} <- collection_target(collection),
         {:ok, account} <- account(scope),
         true <- collection.can_write?(scope, :delete) || {:error, :unauthorized} do
      in_transaction(fn -> erase(target, account, id) end)
    end
  end

  defp erase(target, account, id) do
    %{num_rows: count} =
      Store.query!(
        """
        DELETE FROM search_collection_originals
        WHERE account_id = $1::text::uuid AND collection = $2 AND external_id = $3
        """,
        [account, target.key, id]
      )

    if count == 0, do: {:error, :not_found}, else: request(target, [{account, id}], true, nil)
  end

  defp document(attrs) when is_map(attrs) do
    get = fn key -> Map.get(attrs, key, Map.get(attrs, Atom.to_string(key))) end
    format = get.(:format) || :markdown

    with id when is_binary(id) and byte_size(id) in 1..500 <- get.(:id),
         content when is_binary(content) <- get.(:content),
         title when is_nil(title) or is_binary(title) <- get.(:title),
         metadata when is_map(metadata) <- get.(:metadata) || %{},
         true <- Enum.all?([id, content, title || ""], &text?/1),
         format when format in ["markdown", "text"] <- to_string(format),
         {:ok, metadata} <- metadata(metadata) do
      {:ok, %{id: id, content: content, title: title, format: format, metadata: metadata}}
    else
      _ -> {:error, {:validation, %{document: :invalid}}}
    end
  end

  defp document(_), do: {:error, {:validation, %{document: :invalid}}}

  defp text?(value), do: String.valid?(value) and not String.contains?(value, <<0>>)

  defp metadata(map) do
    Enum.reduce_while(map, {:ok, %{}}, fn {key, value}, {:ok, acc} ->
      if (is_atom(key) or is_binary(key)) and
           (is_nil(value) or is_number(value) or is_boolean(value) or
              (is_binary(value) and text?(value))),
         do: {:cont, {:ok, Map.put(acc, to_string(key), value)}},
         else: {:halt, :error}
    end)
  end

  defp account(%{account: %{id: id}}) when is_binary(id), do: {:ok, id}
  defp account(_), do: {:error, :unauthorized}

  defp resource_target(module) do
    case Target.new(module) do
      %{kind: :resource} = target -> {:ok, target}
      _ -> {:error, {:validation, %{resource: :not_indexed}}}
    end
  end

  defp collection_target(module) do
    case Target.new(module) do
      %{kind: :collection} = target -> {:ok, target}
      _ -> {:error, {:validation, %{collection: :invalid}}}
    end
  end

  defp identity(target, %{__struct__: schema} = record) when schema == target.schema do
    {Extract.account(record, target.index), to_string(Map.fetch!(record, target.pk))}
  end

  defp identity(_, _), do: raise(ArgumentError, "expected a record of the indexed schema")

  defp in_transaction(fun), do: Repo.transact(fun)

  defp request(target, identities, deleted?, sync) do
    mode = mode(target, sync)
    results = Enum.map(identities, &request_one(target, &1, deleted?, mode))
    if mode == :async, do: notify_drainer_best_effort()

    case Enum.find(results, &(&1 in [:failed, :stale, :superseded])) do
      nil -> {:ok, %{requested: length(identities), outcomes: Enum.frequencies(results)}}
      outcome -> {:error, outcome}
    end
  end

  defp mode(_target, true), do: :sync
  defp mode(%{sync: :sync}, _), do: :sync
  defp mode(%{sync: :manual}, _), do: :held
  defp mode(_target, _), do: :async

  defp request_one(target, {account, source_id}, deleted?, mode) do
    if match?(%{index: %{track: track}} when track in [:explicit, :scheduled], target) and
         not deleted?,
       do: Store.retire_moved(target.key, account, source_id, mode)

    triggered =
      if match?(%{index: %{track: :automatic}}, target) and mode == :sync,
        do: Store.document(target.key, account, source_id)

    generation =
      case triggered do
        %{requested: requested, satisfied: satisfied} when requested > satisfied -> requested
        _ -> Store.request(target.key, account, source_id, deleted?, mode == :held)
      end

    if mode == :sync, do: publish_now(target, account, source_id, generation), else: :pending
  end

  defp publish_now(target, account, source_id, generation) do
    claim = %{
      id: Store.document(target.key, account, source_id).id,
      key: target.key,
      account: account,
      source_id: source_id,
      token: nil,
      generation: generation
    }

    Pipeline.process(target, claim)
  end

  defp notify_drainer_best_effort do
    if GoodBase.PgFlow.enabled?(), do: Repo.after_commit(fn -> _ = PgFlow.enqueue(Job, %{}) end)
    :ok
  end
end
