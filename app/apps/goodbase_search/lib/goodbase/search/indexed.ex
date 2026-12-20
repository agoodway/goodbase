defmodule GoodBase.Search.Indexed do
  @moduledoc """
  Flat keyword ranking and passage retrieval over the managed index.

  Every call reauthorizes: Ecto resources intersect live `query(scope)` IDs
  (and the identity's current account) before ranking and limiting, and
  collections apply the scope's account and `authorized?/1`. Strict targets
  hide versions with pending generations or changed dependency epochs.
  Queries bind terms, IDs and content, so none are logged.
  """
  import Ecto.Query
  alias GoodBase.{Repo, Search}
  alias GoodBase.Search.{Catalog, Input, Limits, Passages, Response, Result}
  alias GoodBase.Search.Indexing.{Store, Target}
  alias GoodBaseWeb.Endpoint

  @passages_default 8
  @passages_max 30
  @question_max 8000
  @salt "goodbase search: indexed relevance v1"
  @search_options [
    :resource,
    :resources,
    :filters,
    :profile,
    :consumer,
    :limit,
    :after,
    :mode,
    :highlight
  ]
  @retrieve_options [:resource, :resources, :filters, :consumer, :limit]

  @doc "Runs a flat indexed search with one response-wide limit and top-level `next_after`."
  def search(scope, term, opts) do
    with :ok <- options(opts, @search_options),
         :ok <- bound(opts[:limit], Limits.get(:search_max)),
         {:ok, text} <- Input.text(term),
         {:ok, targets, consumer} <- targets(scope, :search, opts),
         opts =
           Keyword.put_new(
             opts,
             :profile,
             if(consumer == :command_palette, do: :command_palette, else: :listing)
           ),
         {:ok, inputs} <- inputs(targets, text, opts),
         :ok <- validate_profiles(inputs, opts[:limit]),
         request = request(scope, consumer, text, inputs, opts),
         {:ok, position} <- resume(request, opts[:after]) do
      size = length(String.codepoints(text))
      eligible = Enum.filter(inputs, fn {_, input} -> size >= minimum(input) end)
      page(request, eligible, position, Keyword.get(opts, :highlight, true))
    end
  end

  defp validate_profiles(inputs, limit) do
    # A single stored vector cannot exclude individual searchable fields.
    narrowed? =
      Enum.any?(inputs, fn {target, input} ->
        input != nil and
          Keyword.keys(target.module.__search__().fields) -- input.profile.fields != []
      end)

    cond do
      narrowed? ->
        invalid(:profile)

      length(inputs) == 1 and limit != nil ->
        [{_, input}] = inputs
        bound(limit, ceiling(input, limit))

      true ->
        :ok
    end
  end

  defp minimum(nil), do: 1

  defp minimum(%{profile: profile}),
    do: profile.min_chars || if(profile.name == :listing, do: 1, else: 2)

  defp ceiling(nil, limit), do: limit

  defp ceiling(%{profile: profile}, limit),
    do: profile.limit || if(profile.name == :command_palette, do: 8, else: limit)

  defp request(scope, consumer, text, inputs, opts) do
    %{
      mode: :indexed,
      scope: scope,
      consumer: consumer,
      term: text,
      limit: Keyword.get(opts, :limit, Limits.get(:search_default)),
      targets:
        Enum.map(inputs, fn {target, input} ->
          {target.key, input && input.filters, input && input.profile}
        end)
    }
  end

  defp page(%{term: ""}, _inputs, _position, _highlight), do: {:ok, %Response{}}
  defp page(_request, [], _position, _highlight), do: {:ok, %Response{}}

  defp page(request, inputs, position, highlight) do
    %{scope: scope, term: text, limit: limit, consumer: consumer} = request
    rows = ranked(scope, inputs, text, position, limit)
    caps = Map.new(inputs, fn {target, input} -> {target.key, ceiling(input, limit)} end)
    selected = take_page(Enum.take(rows, limit), caps)

    hits =
      present(scope, selected, inputs, consumer, if(highlight, do: text, else: ""))

    next = if length(rows) > length(selected), do: cursor(request, position(selected))
    {:ok, %Response{results: hits, next_after: next, has_more?: next != nil}}
  end

  # Stop at the first overflow: skipping it would move the flat cursor past an unseen hit.
  defp take_page([], _caps), do: []

  defp take_page([%{resource: key} = row | rest], caps) do
    case Map.fetch!(caps, key) do
      0 -> []
      remaining -> [row | take_page(rest, Map.put(caps, key, remaining - 1))]
    end
  end

  @doc """
  Returns the highest-ranked authorized passages for a question, keyword only.
  Blank questions return no passages.
  """
  def retrieve(scope, question, opts) do
    with {:ok, text, inputs} <- prepare(scope, question, opts) do
      targets = Map.new(inputs, fn {target, _} -> {target.key, target} end)
      rows = keyword(scope, inputs, text, Keyword.get(opts, :limit, @passages_default))

      {:ok,
       Enum.map(rows, &Passages.public_offsets(&1, Map.fetch!(targets, to_string(&1.resource))))}
    end
  end

  @doc "Validates a local retrieval request and resolves every source before ranking."
  def prepare(scope, question, opts) do
    with :ok <- options(opts, @retrieve_options),
         :ok <- bound(opts[:limit], @passages_max),
         {:ok, text} <- question(question),
         {:ok, targets, :local} <- targets(scope, :retrieve, opts),
         {:ok, inputs} <- inputs(targets, text, opts) do
      {:ok, text, inputs}
    end
  end

  @doc false
  def keyword(scope, inputs, text, limit), do: passages(scope, inputs, text, :local, limit)

  defp passages(_scope, _inputs, "", _consumer, _limit), do: []
  defp passages(_scope, [], _text, _consumer, _limit), do: []

  defp passages(scope, inputs, text, consumer, limit) do
    approved = Map.new(inputs, fn {target, _} -> {target.key, approved(target, consumer)} end)

    from(c in subquery(authorized_chunks(scope, inputs)),
      where:
        fragment(
          "? @@ (CASE WHEN trim(plainto_tsquery('simple', ?)::text) = '' THEN NULL ELSE replace(plainto_tsquery('simple', ?)::text, ' & ', ' | ')::tsquery END)",
          c.vector,
          ^text,
          ^text
        ),
      select: %{
        resource: c.resource,
        id: c.id,
        version: c.version_id,
        position: c.position,
        section: c.section,
        text: c.text,
        start: c.start_offset,
        end: c.end_offset,
        title: c.title,
        metadata: c.metadata,
        score:
          selected_as(
            fragment(
              "ts_rank_cd(?, replace(plainto_tsquery('simple', ?)::text, ' & ', ' | ')::tsquery)::float8",
              c.vector,
              ^text
            ),
            :score
          )
      },
      order_by: [desc: selected_as(:score), asc: c.resource, asc: c.id, asc: c.position],
      limit: ^limit
    )
    |> Repo.all(log: false)
    |> Enum.map(fn row ->
      %{
        row
        | resource: String.to_existing_atom(row.resource),
          metadata: Map.take(row.metadata, Map.fetch!(approved, row.resource))
      }
    end)
  end

  @doc """
  One row per active chunk of every authorized, visible document, before any
  ranking.
  """
  def authorized_chunks(scope, inputs) do
    inputs
    |> Enum.map(fn {target, input} ->
      candidates = documents(scope, target, input)

      candidates =
        if target.excluded_source_id,
          do: where(candidates, [doc: d], d.source_id != ^target.excluded_source_id),
          else: candidates

      from([doc: d, version: v] in candidates,
        join: c in "search_chunks",
        on: c.version_id == v.id,
        where: v.retrievable,
        where: not (^target.embeddings) or v.definition_version == ^target.definition_version,
        select: %{
          resource: d.resource,
          id: d.source_id,
          version_id: v.id,
          chunk_id: c.id,
          position: c.position,
          section: c.section,
          text: c.text,
          start_offset: c.start_offset,
          end_offset: c.end_offset,
          title: v.title,
          metadata: v.metadata,
          vector: c.search_vector
        }
      )
    end)
    |> combine()
  end

  defp combine([first | rest]), do: Enum.reduce(rest, first, &union_all(&2, ^&1))

  defp ranked(scope, inputs, text, position, limit) do
    rank_query(scope, inputs, text, position, limit) |> Repo.all(log: false)
  end

  @doc "Plans the authorized indexed query without returning SQL, terms, predicates or rows."
  def explain(scope, module, term) do
    opts = [resource: module, profile: :listing]

    with {:ok, text} <- Input.text(term),
         {:ok, [target], _} <- targets(scope, :search, opts),
         {:ok, [{_, input}] = inputs} <- inputs([target], text, opts),
         :ok <- validate_profiles(inputs, nil),
         true <- String.length(text) >= minimum(input) do
      query = rank_query(scope, inputs, text, nil, Limits.get(:search_default))
      {sql, params} = Repo.to_sql(:all, query)

      [[[%{"Plan" => plan}]]] =
        Store.query!("EXPLAIN (FORMAT JSON) " <> sql, params).rows

      fields =
        if target.index && !target.index.custom_content,
          do: [{target.index.title, "A"} | target.index.weighted],
          else: [{:title, "A"}, {:content, "C"}]

      {:ok,
       %{
         resource: target.key,
         strategy: :keyword_prefix,
         ranking: :ts_rank,
         fields: fields,
         indexes: indexes(plan)
       }}
    else
      false -> {:error, :too_short}
      error -> error
    end
  end

  defp indexes(plan) do
    List.wrap(plan["Index Name"]) ++ Enum.flat_map(Map.get(plan, "Plans", []), &indexes/1)
  end

  defp rank_query(scope, inputs, text, position, limit) do
    branches =
      Enum.map(inputs, fn {target, input} ->
        from([doc: d, version: v] in documents(scope, target, input),
          where:
            fragment(
              "? @@ (CASE WHEN trim(plainto_tsquery('simple', ?)::text) = '' THEN NULL ELSE (plainto_tsquery('simple', ?)::text || ':*')::tsquery END)",
              v.search_vector,
              ^text,
              ^text
            ),
          select: %{
            resource: d.resource,
            id: d.source_id,
            title: v.title,
            metadata: v.metadata,
            score:
              fragment(
                "ts_rank(?, (plainto_tsquery('simple', ?)::text || ':*')::tsquery)::float8",
                v.search_vector,
                ^text
              )
          }
        )
      end)

    from(u in subquery(combine(branches)),
      order_by: [desc: u.score, asc: u.resource, asc: u.id],
      limit: ^(limit + 1)
    )
    |> seek(position)
  end

  defp seek(query, nil), do: query

  defp seek(query, {score, key, id}) do
    where(
      query,
      [u],
      u.score < ^score or
        (u.score == ^score and (u.resource > ^key or (u.resource == ^key and u.id > ^id)))
    )
  end

  # Visible documents joined to their active version, as named bindings.
  defp documents(scope, %{kind: :collection} = target, _input) do
    account = scope.account.id

    from(d in "search_documents",
      as: :doc,
      join: v in "search_document_versions",
      as: :version,
      on: v.id == d.active_version_id,
      where:
        d.resource == ^target.key and d.account_id == type(^account, Ecto.UUID) and
          not d.deleted
    )
    |> fresh(target)
  end

  defp documents(scope, target, input) do
    from(l in subquery(live_ids(scope, target, input)),
      join: d in "search_documents",
      as: :doc,
      on:
        d.resource == ^target.key and d.source_id == l.id and
          fragment("? IS NOT DISTINCT FROM ?::uuid", d.account_id, l.account),
      join: v in "search_document_versions",
      as: :version,
      on: v.id == d.active_version_id,
      where: not d.deleted
    )
    |> fresh(target)
  end

  defp fresh(query, %{freshness: :eventual}), do: query

  defp fresh(query, _) do
    where(
      query,
      [doc: d, version: v],
      d.requested_generation == d.satisfied_generation and
        fragment(
          "NOT EXISTS (SELECT 1 FROM jsonb_each_text(?) e LEFT JOIN search_dependency_epochs x ON x.key = e.key WHERE coalesce(x.epoch, 0) <> e.value::bigint)",
          v.dependencies
        )
    )
  end

  defp live_ids(scope, target, input) do
    %{module: module, pk: pk, index: index} = target
    live = Search.query(scope, module, %{input | term: ""})

    if live.limit || live.offset,
      do: raise(ArgumentError, "#{inspect(module)}.query/1 must not limit or offset rows")

    live = live |> exclude(:select) |> exclude(:order_by) |> exclude(:preload)
    live = if live.distinct, do: live, else: distinct(live, true)

    case index.account do
      nil ->
        select(live, [r], %{
          id: fragment("?::text", field(r, ^pk)),
          account: fragment("NULL::text")
        })

      account ->
        select(live, [r], %{
          id: fragment("?::text", field(r, ^pk)),
          account: fragment("?::text", field(r, ^account))
        })
    end
  end

  defp present(scope, rows, inputs, consumer, term) do
    by_key = Map.new(inputs, fn {target, input} -> {target.key, {target, input}} end)

    presented =
      rows
      |> Enum.group_by(& &1.resource)
      |> Enum.flat_map(fn {key, group} ->
        {target, input} = Map.fetch!(by_key, key)
        present_group(scope, target, input, group, consumer, term)
      end)
      |> Map.new(&{{Atom.to_string(&1.resource), &1.id}, &1})

    for row <- rows, hit = presented[{row.resource, row.id}], do: hit
  end

  defp present_group(_scope, %{kind: :collection} = target, _input, rows, consumer, _term) do
    allowed = approved(target, consumer)
    name = String.to_existing_atom(target.key)

    Enum.map(rows, fn row ->
      %Result{
        resource: name,
        id: row.id,
        title: row.title,
        path: row.metadata["url"],
        score: row.score,
        metadata: Map.take(row.metadata, allowed)
      }
    end)
  end

  defp present_group(scope, target, input, rows, consumer, term) do
    scope
    |> reload_visible_records(target, input, rows)
    |> Result.present(target.module, consumer, term)
  end

  defp reload_visible_records(scope, target, input, rows) do
    %{module: module, pk: pk, schema: schema} = target
    type = schema.__schema__(:type, pk)
    ids = for row <- rows, {:ok, id} <- [Ecto.Type.cast(type, row.id)], do: id
    scores = Map.new(rows, &{&1.id, &1.score})

    scope
    |> Search.query(module, %{input | term: ""})
    |> exclude(:select)
    |> exclude(:order_by)
    |> exclude(:preload)
    |> where([r], field(r, ^pk) in ^ids)
    |> Repo.all(log: false)
    |> Enum.uniq_by(&Map.fetch!(&1, pk))
    |> Enum.map(&%{record: &1, score: Map.fetch!(scores, to_string(Map.fetch!(&1, pk)))})
  end

  defp approved(%{kind: :collection} = target, _consumer),
    do: Enum.map(target.metadata, &Atom.to_string/1)

  defp approved(target, consumer) do
    declared = target.module.__search__() |> Catalog.metadata(consumer) |> Map.keys()
    for key <- target.metadata, key in declared, do: Atom.to_string(key)
  end

  defp options(opts, allowed) do
    cond do
      not Keyword.keyword?(opts) -> invalid(:options)
      Keyword.keys(opts) -- allowed != [] -> invalid(:options)
      not is_boolean(Keyword.get(opts, :highlight, true)) -> invalid(:highlight)
      true -> :ok
    end
  end

  defp bound(nil, _), do: :ok
  defp bound(limit, max) when is_integer(limit) and limit >= 1 and limit <= max, do: :ok
  defp bound(_, _), do: invalid(:limit)

  defp question(nil), do: {:ok, ""}

  defp question(text) when is_binary(text) do
    if String.valid?(text) and not String.contains?(text, <<0>>) do
      text = String.trim(text)

      if length(String.codepoints(text)) <= @question_max,
        do: {:ok, text},
        else: invalid(:question)
    else
      invalid(:question)
    end
  end

  defp question(_), do: invalid(:question)

  defp targets(scope, operation, opts) do
    if operation == :retrieve and Keyword.get(opts, :consumer, :local) != :local,
      do: {:error, :unavailable},
      else: select_targets(scope, operation, opts)
  end

  defp select_targets(scope, operation, opts) do
    case {Keyword.fetch(opts, :resource), Keyword.fetch(opts, :resources)} do
      {:error, :error} ->
        consumer =
          Keyword.get(opts, :consumer, if(operation == :search, do: :global_search, else: :local))

        registered = Target.registered()

        targets =
          for target <- registered,
              operation == :search or target.retrieval,
              permitted?(target, scope, operation, consumer, operation == :search),
              do: target

        {:ok, targets, consumer}

      {{:ok, module}, :error} ->
        explicit([module], scope, operation, opts)

      {:error, {:ok, [_ | _] = modules}} ->
        explicit(modules, scope, operation, opts)

      _ ->
        invalid(:resources)
    end
  end

  defp explicit(modules, scope, operation, opts) do
    consumer = Keyword.get(opts, :consumer, :local)
    targets = Enum.map(modules, &(is_atom(&1) && Target.new(&1)))

    cond do
      Enum.any?(targets, &(&1 in [nil, false])) ->
        invalid(:resources)

      operation == :retrieve and not Enum.all?(targets, & &1.retrieval) ->
        invalid(:resources)

      length(Enum.uniq_by(targets, & &1.key)) != length(targets) ->
        invalid(:resources)

      Enum.all?(targets, &permitted?(&1, scope, operation, consumer, false)) ->
        {:ok, targets, consumer}

      true ->
        {:error, :unavailable}
    end
  end

  defp permitted?(%{kind: :collection} = target, scope, _operation, consumer, global?) do
    module = target.module

    account?(scope) and module.authorized?(scope) and
      ((consumer == :local and not global?) or
         (module in Application.get_env(:goodbase_search, :collections, []) and
            Map.get(target.exposure, consumer, false)))
  end

  defp permitted?(target, scope, operation, :local, _global?),
    do: target.module.available?(scope, operation)

  defp permitted?(target, scope, operation, consumer, _global?) do
    operation == :search and target.module in Catalog.registered() and
      :search in Catalog.operations(target.module, scope, consumer)
  end

  defp account?(%{account: %{id: id}}) when is_binary(id), do: true
  defp account?(_), do: false

  defp inputs(targets, text, opts) do
    filters = Keyword.get(opts, :filters, %{})

    Enum.reduce_while(Enum.reverse(targets), {:ok, []}, fn
      %{kind: :collection} = target, {:ok, acc} ->
        if filters in [%{}, nil],
          do: {:cont, {:ok, [{target, nil} | acc]}},
          else: {:halt, invalid(:filters)}

      target, {:ok, acc} ->
        case Input.from_text(target.module, text, Keyword.take(opts, [:filters, :profile])) do
          {:ok, input} -> {:cont, {:ok, [{target, input} | acc]}}
          error -> {:halt, error}
        end
    end)
    |> compatible()
  end

  defp compatible({:ok, inputs}) do
    types =
      for {target, input} <- inputs, input != nil do
        Map.new(Map.keys(input.filters), &{&1, elem(target.module.__search__().filters[&1], 0)})
      end

    if length(Enum.uniq(types)) > 1, do: invalid(:filters), else: {:ok, inputs}
  end

  defp compatible(error), do: error

  defp fingerprint(request),
    do: :crypto.hash(:sha256, :erlang.term_to_binary(request, [:deterministic]))

  defp resume(_request, nil), do: {:ok, nil}

  defp resume(request, token) when is_binary(token) do
    digest = fingerprint(request)

    case Phoenix.Token.decrypt(Endpoint, @salt, token, max_age: 3600) do
      {:ok, {^digest, position}} -> {:ok, position}
      _ -> {:error, :invalid_cursor}
    end
  end

  defp resume(_, _), do: {:error, :invalid_cursor}

  defp position(rows) do
    row = List.last(rows)
    {row.score, row.resource, row.id}
  end

  defp cursor(request, position),
    do: Phoenix.Token.encrypt(Endpoint, @salt, {fingerprint(request), position})

  defp invalid(key), do: {:error, {:validation, %{key => :invalid}}}
end
