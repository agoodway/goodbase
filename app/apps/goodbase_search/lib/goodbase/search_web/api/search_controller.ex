defmodule GoodBase.SearchWeb.Api.SearchController do
  @moduledoc """
  Read-only search over resources exposed with `expose do api ... end`. Every
  call resolves public names through the registered catalog and rechecks
  exposure and `available?/2` for the current scope through `GoodBase.Search`.
  """
  use GoodBaseWeb, :controller
  use OpenApiSpex.ControllerSpecs
  use GoodBaseWeb.ApiAccess

  alias GoodBase.Search
  alias GoodBase.Search.{Catalog, Limits}
  alias GoodBase.SearchWeb.Api.SearchJSON
  alias GoodBase.SearchWeb.Schemas
  alias GoodBaseWeb.Schemas.{ErrorResponse, ValidationErrorResponse}

  action_fallback(GoodBaseWeb.FallbackController)

  tags(["Search"])

  access(:resources, scope: :read, permission: nil)
  access(:search, scope: :read, permission: nil)
  access(:suggest, scope: :read, permission: nil)
  access(:resolve, scope: :read, permission: nil)
  access(:retrieve, scope: :read, permission: nil)
  access(:similar, scope: :read, permission: nil)

  @errors [
    unauthorized: {"Missing or invalid credential", "application/json", ErrorResponse},
    forbidden: {"Missing `api:read` or permission", "application/json", ErrorResponse},
    not_found: {"Unknown or unavailable resource", "application/json", ErrorResponse},
    unprocessable_entity:
      {"Invalid term, filter, limit or cursor", "application/json", ValidationErrorResponse}
  ]

  @retrieval_responses [
                         ok: {"Ranked sources", "application/json", Schemas.RetrievalResponse},
                         too_many_requests:
                           {"Retrieval budget exceeded", "application/json", ErrorResponse},
                         service_unavailable:
                           {"Provider or tokenizer unavailable", "application/json",
                            ErrorResponse}
                       ] ++ @errors

  operation(:retrieve,
    summary: "Retrieve cited passages without generating an answer",
    request_body: {"Question", "application/json", Schemas.RetrievalRequest, required: true},
    responses: @retrieval_responses
  )

  operation(:similar,
    summary: "Find related documents by source ID or text",
    request_body: {"Seed", "application/json", Schemas.SimilarRequest, required: true},
    responses: @retrieval_responses
  )

  operation(:resources,
    summary: "List searchable resources",
    description:
      "Resources this caller may search, suggest or resolve, with their filters, metadata and the server's limits. A resource with no visible rows still appears.",
    responses: [ok: {"Resources", "application/json", Schemas.ResourceListResponse}] ++ @errors
  )

  operation(:search,
    summary: "Search records",
    "x-goodbase": %{kind: "query", resource: "search", cache: %{persist: false, stale_seconds: 0}},
    description: """
    Searches one resource, several, or every eligible resource. In direct mode several
    resources share `limit` one hit per round and return `groups`; continue one
    with the original request plus `group` and its `next_after`, or retry a failed
    group with its `retry_after`. A single resource returns a top-level `next_after`.
    Indexed mode ranks all targets together. Pass its top-level `next_after` as
    `after` without a group. Group options and `min_chars` are direct-only.
    """,
    request_body: {"Search request", "application/json", Schemas.SearchRequest},
    responses:
      [
        ok: {"Hits", "application/json", Schemas.SearchResponse},
        service_unavailable:
          {"The resource timed out or failed", "application/json", ErrorResponse}
      ] ++ @errors
  )

  operation(:suggest,
    summary: "Suggest records",
    description:
      "Bounded typeahead results for one resource, using its `typeahead` profile by default.",
    request_body: {"Suggestion request", "application/json", Schemas.SuggestRequest},
    responses:
      [
        ok: {"Suggestions", "application/json", Schemas.ResultListResponse},
        service_unavailable:
          {"The resource timed out or failed", "application/json", ErrorResponse}
      ] ++ @errors
  )

  operation(:resolve,
    summary: "Resolve selected records",
    description:
      "Returns the visible records among `ids` in request order under the same profile and filters as the picker. Missing and inaccessible IDs are omitted alike.",
    request_body: {"Resolution request", "application/json", Schemas.ResolveRequest},
    responses:
      [
        ok: {"Visible records", "application/json", Schemas.ResultListResponse},
        service_unavailable:
          {"The resource timed out or failed", "application/json", ErrorResponse}
      ] ++ @errors
  )

  @doc "Lists the resources and operations available to the caller."
  def resources(conn, _params) do
    resources = Catalog.resources(conn.assigns.current_scope, :api)
    json(conn, SearchJSON.resources(resources, Limits.all()))
  end

  @doc "Searches one or more resources."
  def search(conn, params) do
    scope = conn.assigns.current_scope

    with {:ok, opts, flat?} <- search_opts(scope, params),
         {:ok, page} <- Search.search(scope, params["q"], opts) do
      json(conn, SearchJSON.page(page, flat?))
    else
      error -> failure(conn, error)
    end
  end

  @doc "Suggests records from one resource."
  def suggest(conn, params) do
    with {:ok, resource} <- registered_resource(params["resource"]),
         {:ok, opts} <- options(params, ~w(profile filters limit min_chars highlight)),
         {:ok, page} <-
           Search.suggest(conn.assigns.current_scope, params["q"], [resource: resource] ++ opts) do
      json(conn, SearchJSON.results(page.results))
    else
      error -> failure(conn, error)
    end
  end

  @doc "Resolves selected IDs in request order."
  def resolve(conn, params) do
    with {:ok, resource} <- registered_resource(params["resource"]),
         {:ok, ids} <- ids(params["ids"]),
         {:ok, opts} <- options(params, ~w(profile filters)),
         {:ok, page} <- Search.resolve(conn.assigns.current_scope, resource, ids, opts) do
      json(conn, SearchJSON.results(page.results))
    else
      error -> failure(conn, error)
    end
  end

  @doc "Returns authorized context for an explicit question."
  def retrieve(conn, params), do: ranked(conn, params, :retrieve)

  @doc "Returns related records without exposing passage content."
  def similar(conn, params), do: ranked(conn, params, :similar)

  defp ranked(conn, params, operation) do
    scope = conn.assigns.current_scope
    account = scope.account.id
    cost = if Map.get(params, "strategy", "keyword") == "keyword", do: 1, else: 10

    with {:allow, _} <-
           GoodBase.RateLimit.check(:search_retrieval, account,
             scale: 60_000,
             limit: 120,
             increment: cost,
             account_id: account
           ),
         {:ok, targets} <- targets(scope, params),
         {:ok, opts} <-
           options(
             params,
             ~w(filters limit strategy format count_mode max_tokens max_per_document surrounding_chunks)
           ),
         {:ok, response} <-
           execute(scope, operation, params, targets, Keyword.put_new(opts, :strategy, :keyword)) do
      conn |> put_resp_header("cache-control", "no-store") |> json(response)
    else
      {:deny, ms} ->
        conn
        |> put_resp_header("retry-after", to_string(GoodBase.RateLimit.retry_after_seconds(ms)))
        |> put_status(429)
        |> json(%{errors: %{detail: "Retrieval limit exceeded"}})

      {:error, reason}
      when reason in [
             :disabled,
             :semantic_unavailable,
             :embedding_provider_unavailable,
             :tokenizer_unavailable,
             :external_embedding_denied
           ] ->
        conn |> put_status(503) |> json(%{errors: %{detail: to_string(reason)}})

      error ->
        failure(conn, error)
    end
  end

  defp execute(scope, :retrieve, %{"q" => q} = params, targets, opts)
       when is_binary(q) and not is_map_key(params, "source_id") do
    opts =
      if params["resource"] || params["resources"], do: [resources: targets] ++ opts, else: opts

    Search.retrieve(scope, q, opts)
  end

  defp execute(scope, :similar, %{"resource" => _} = params, [target], opts) do
    case {Map.fetch(params, "source_id"), Map.fetch(params, "q")} do
      {{:ok, id}, :error} when is_binary(id) ->
        Search.similar(scope, {:id, id}, [resource: target] ++ opts)

      {:error, {:ok, q}} when is_binary(q) ->
        Search.similar(scope, q, [resource: target] ++ opts)

      _ ->
        invalid(:q)
    end
  end

  defp execute(_, _, _, _, _), do: invalid(:q)

  defp search_opts(scope, params) do
    with {:ok, targets} <- targets(scope, params),
         {:ok, opts} <-
           options(params, ~w(profile filters limit per_group min_chars highlight mode group_by)),
         flat? = opts[:mode] == :indexed or match?([_], targets),
         {:ok, continuation} <- continuation(params, targets, flat?) do
      explicit = if params["resource"] || params["resources"], do: [resources: targets], else: []
      {:ok, explicit ++ opts ++ continuation, flat?}
    end
  end

  defp targets(_scope, %{"resource" => name} = params) when not is_map_key(params, "resources"),
    do: with({:ok, resource} <- registered_resource(name), do: {:ok, [resource]})

  defp targets(_scope, %{"resources" => [_ | _] = names} = params)
       when not is_map_key(params, "resource") do
    Enum.reduce_while(Enum.reverse(names), {:ok, []}, fn name, {:ok, acc} ->
      case registered_resource(name) do
        {:ok, resource} -> {:cont, {:ok, [resource | acc]}}
        error -> {:halt, error}
      end
    end)
  end

  defp targets(scope, params)
       when not is_map_key(params, "resource") and not is_map_key(params, "resources"),
       do:
         {:ok,
          Enum.filter(Catalog.registered(), &(:search in Catalog.operations(&1, scope, :api)))}

  defp targets(_scope, _params), do: invalid(:resources)

  defp registered_resource(name) when is_binary(name) do
    case Enum.find(Catalog.registered(), &(Atom.to_string(&1.__search__().name) == name)) do
      nil -> {:error, :not_found}
      resource -> {:ok, resource}
    end
  end

  defp registered_resource(_), do: invalid(:resource)

  defp continuation(%{"after" => token} = params, targets, flat?) when is_binary(token) do
    case {params["group"], flat?} do
      {nil, true} ->
        {:ok, [after: token]}

      {group, false} when is_binary(group) ->
        case Enum.find(targets, &(Atom.to_string(&1.__search__().name) == group)) do
          nil -> invalid(:group)
          resource -> {:ok, [group: resource.__search__().name, after: token]}
        end

      _ ->
        invalid(:group)
    end
  end

  defp continuation(params, _targets, _flat?) do
    if Map.has_key?(params, "after") or Map.has_key?(params, "group"),
      do: invalid(:after),
      else: {:ok, []}
  end

  @enums %{
    "strategy" => %{
      "keyword" => :keyword,
      "auto" => :auto,
      "hybrid" => :hybrid,
      "semantic" => :semantic
    },
    "format" => %{"text" => :text, "markdown" => :markdown, "structured" => :structured},
    "count_mode" => %{"estimated" => :estimated, "exact" => :exact},
    "mode" => %{"direct" => :direct, "indexed" => :indexed},
    "group_by" => %{"resource" => :resource}
  }

  defp options(params, keys) do
    Enum.reduce_while(keys, {:ok, [consumer: :api]}, fn key, {:ok, acc} ->
      case Map.fetch(params, key) do
        :error -> {:cont, {:ok, acc}}
        {:ok, value} -> option(key, value, acc)
      end
    end)
  end

  defp option("profile", value, acc) when is_binary(value),
    do: {:cont, {:ok, [profile: value] ++ acc}}

  defp option("filters", value, acc) when is_map(value),
    do: {:cont, {:ok, [filters: value] ++ acc}}

  defp option("highlight", value, acc) when is_boolean(value),
    do: {:cont, {:ok, [highlight: value] ++ acc}}

  defp option(key, value, acc)
       when key in ~w(limit per_group min_chars max_tokens max_per_document surrounding_chunks) and
              is_integer(value),
       do: {:cont, {:ok, [{String.to_existing_atom(key), value} | acc]}}

  defp option(key, value, acc) when is_map_key(@enums, key) do
    case @enums[key][value] do
      nil -> {:halt, invalid(String.to_existing_atom(key))}
      atom -> {:cont, {:ok, [{String.to_existing_atom(key), atom} | acc]}}
    end
  end

  defp option(key, _value, _acc), do: {:halt, invalid(String.to_existing_atom(key))}

  defp ids(ids) when is_list(ids) do
    if Enum.all?(ids, &is_binary/1), do: {:ok, ids}, else: invalid(:ids)
  end

  defp ids(_), do: invalid(:ids)

  defp invalid(key), do: {:error, {:validation, %{key => :invalid}}}

  defp failure(conn, {:error, {:validation, errors}}) do
    errors = Map.new(errors, fn {key, reason} -> {key, [to_string(reason)]} end)
    conn |> put_status(:unprocessable_entity) |> json(%{errors: errors})
  end

  defp failure(conn, {:error, :invalid_cursor}),
    do: failure(conn, {:error, {:validation, %{after: :invalid}}})

  defp failure(_conn, {:error, :unavailable}), do: {:error, :not_found}

  defp failure(conn, {:error, reason}) when reason in [:timeout, :resource_failed] do
    conn
    |> put_status(:service_unavailable)
    |> json(%{errors: %{detail: "Search is temporarily unavailable"}})
  end

  defp failure(_conn, error), do: error
end
