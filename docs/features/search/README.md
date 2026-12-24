# Goodbase search

`goodbase_search` adds search filters to a query you already authorize. Direct search queries your existing tables. The app's migrations install storage for managed indexing, and only registered async targets start background workers. Exclude the app with `GOODBASE_EXCLUDE_APPS=goodbase_search` or your `app/user_apps.exs` selection.

```elixir
alias GoodBase.Search

MyApp.Customers.visible_to(scope)
|> Search.filter("acm", [:name, :email])
|> Repo.all()
```

For repeated use, declare a resource. `query/1` must return the rows the caller may see. Declare association paths only when the caller may also search those related values. Use a scoped named binding and an Ecto dynamic expression for tighter relationships.

```elixir
defmodule MyApp.Search.Customers do
  use GoodBase.Search.Resource, schema: MyApp.Customer

  field :name, weight: :high
  field :email, match: :prefix
  field :company_name, source: [:company, :name]
  filter :status, :enum, values: [:active, :inactive]

  def query(scope), do: MyApp.Customers.visible_to(scope)
end

alias MyApp.Search.Customers

with {:ok, input} <- Search.normalize(Customers, params["q"], filters: Map.get(params, "filters", %{})) do
  Search.query(scope, Customers, input)
  |> Search.order_by_relevance(input, Customers)
  |> Repo.all()
end
```

`normalize/3` returns `{:error, {:validation, errors}}` for invalid text, unknown filters, or invalid values. Terms allow up to 500 Unicode scalar values after trimming. Direct builder calls with invalid terms raise `ArgumentError`. A blank term keeps the scoped listing and its structured filters intact. Pass a resource instead of a field list to `filter/3` to reuse its matching rules on a caller-owned query. That form does not call `query/1`.

The query builders do not change ordering. Apply `order_by_relevance/3` explicitly or keep your own listing sort. Relevance breaks ties by primary key. Use schemas with a single primary key for association paths and relevance ordering.

## Search and resolve visible records

For executed calls, return an unpaginated query with one full record per visible row from `query/1`. Search orders matches by relevance and primary key. A blank term returns no hits. Each call returns `{:ok, response}` or `{:error, reason}`. The `!` variants return the response or raise `ArgumentError`.

You can select the full root record explicitly and use `distinct: true` or `distinct: customer.id` to deduplicate joins before paging. Inside a `GoodBase.Repo` transaction, Search runs queries sequentially on the caller's connection so they see uncommitted changes. Outside a transaction, Search runs up to four resource queries concurrently per request.

```elixir
Search.search(scope, "acme", resource: Customers, limit: 20)
picker = [profile: :typeahead, filters: %{status: :active}]
Search.suggest(scope, "ac", [resource: Customers] ++ picker)
Search.resolve(scope, Customers, selected_ids, picker)
```

Search defaults to 1 character and 20 hits, with a maximum of 100. Suggestions default to 2 characters and 8 hits, with a maximum of 25. Resolve accepts 1 ID or up to 100 IDs, ignores suggestion limits, and preserves request order. Missing, filtered, and inaccessible IDs drop out alike. Pass the same profile and filters to both picker calls.

Each result contains a string ID, the resource key, and display data. The first searchable field supplies the default title. Highlight ranges mark literal matches in the title, subtitle, and description using UTF-8 byte offsets with an inclusive start and exclusive end. Pass `highlight: false` to omit highlights.

Search can match a collection such as `[:notes, :body]`. Display and metadata paths require a single related record at each step, such as `[:featured_note, :body]`, so suggestions never load every note. If your first searchable field traverses a collection, declare a separate display title.

## Choose who can discover a resource

Local calls with explicit modules need no registration. For discovery, add `config :goodbase_search, resources: [MyApp.Search.Customers]` to product configuration. Duplicate resource keys fail at startup. Pin `name: :customers` in `use GoodBase.Search.Resource` if the key must survive a module rename. Run `GoodBase.Search.Catalog.check/0` after migrations to check registered fuzzy fields for `pg_trgm`.

Add these declarations inside the resource to narrow suggestions, customize results, and grant operations:

```elixir
profile :typeahead do
  fields [:name]
  limit 6
end

display do
  title :name
  subtitle :company_name
end

metadata :status, :string

expose do
  api only: [:suggest, :resolve], metadata: [:status]
  command_palette true
  global_search true
end
```

`Search.resources(scope, :api)` lists allowed operations, equality filters, and approved metadata even when no rows match. Declare computed fields with `metadata :price, :number, source: &price/1, nullable: true`. Only local calls receive all declared metadata. Set `consumer:` only in trusted adapter code. Override `available?(scope, operation)` to deny an operation for the current scope. `query/1` still controls which rows the call can return.

`Search.search(scope, "acme")` searches only registered resources that opt into `global_search true`. Pass `consumer: :command_palette` for palette opt-ins, which default to 2 characters and 8 hits per group.

## Continue or retry one direct search group

```elixir
opts = [resources: [Customers, MyApp.Search.Invoices], limit: 10, per_group: 6]
page = Search.search!(scope, "acme", opts)

for %{resource: key, next_after: token} when not is_nil(token) <- page.groups do
  Search.search(scope, "acme", [group: key, after: token] ++ opts)
end
```

Multiple resources share the total limit one hit per round in request order. Read hits from `page.results` by resource key. A successful group with `next_after: nil` has no more hits. A failed group sets `page.partial?` and supplies `retry_after` instead. Pass that token as `after` with the same group and options. A single resource returns errors directly and puts `next_after` at the top level of the response.

Cursors expire after one hour. Keep the scope, term, targets, filters, and options unchanged across pages. Each page checks current visibility again, so changes to the underlying records can shift page boundaries.

## Search from the API, CLI or React

With `api:read`, call `GET /api/v1/search/resources` to inspect the current account's allowed operations and limits. The example above permits `POST /api/v1/search/suggest` and `POST /api/v1/search/resolve`. Add `:search` to `api only:` to allow `POST /api/v1/search` as well. JSON highlight offsets count UTF-16 code units so JavaScript can call `slice(start, end)`.

The CLI accepts the same JSON body. For example, after enabling indexing on both resources:

```sh
goodbase search query --body '{"q":"acme","resources":["customers","projects"],"mode":"indexed"}'
```

Indexed search returns a single ranked list. Send its `next_after` as `after` with the original request, and omit `group`, `group_by`, `per_group`, and `min_chars`. Direct search remains the default.

Use `ResourceSearch` and `ResourceAutocomplete` from `@agoodway/goodbase-search-react` for ready-made controls. For custom layouts, `@agoodway/goodbase-react` exports `useSearchResources`, `useSuggestions`, `useResolvedRecords`, `useSearch`, and `useInfiniteSearch`. After changing resource declarations, run `just export-client-contract <dir>` here and `just spec-app <dir>` in the web checkout to refresh the app's TypeScript types.

## Use resources in Phoenix pages

Import the components in your app's `html_helpers` and merge Search's hooks into `apps/goodbase_web/assets/js/user_app.js`, which your app owns:

```elixir
import GoodBase.SearchWeb.Components
```

```javascript
import {hooks as search} from "phoenix-colocated/goodbase_search"
export const hooks = {...search}
```

The components use Goodbase's shared form and popover styles. Tailwind already scans every umbrella app's `lib/`, so you add no CSS imports or sources. Without the hooks, pages still render, but suggestions do not open.

### Pick records in a form

```heex
<.autocomplete field={@form[:customer_id]} label="Customer"
  resource={MyApp.Search.Customers} scope={@current_scope} />

<.autocomplete field={@form[:assignee_ids]} label="Assignees" resource={Members}
  scope={@current_scope} multiple clearable max_selected={5} min_chars={1} limit={10}
  placeholder="Search team members" hint="Choose up to five team members." />
```

The parent LiveView needs no search handlers and owns validation and saving as usual. The field displays titles and submits IDs, using `name[]` and a leading blank value when `multiple` is set. Every change dispatches `input` on the hidden field so the form's `phx-change` runs. Existing values resolve to titles automatically. Defaults are the `:typeahead` profile, 2 characters, 8 results, and a 200 ms debounce. Unknown profiles and invalid filters display an error instead of searching.

Dependent filters narrow both suggestions and the selection:

```heex
<.autocomplete field={@form[:city_id]} label="City" resource={Cities}
  scope={@current_scope} filters={%{country_id: @form[:country_id].value}}
  disabled={is_nil(@form[:country_id].value)} />
```

When the filters, scope, or value change, the component resolves the selection again in batches of up to 100 IDs. It removes only IDs that a complete, successful resolution of the current selection no longer returns, then notifies the form once. Failures and timeouts keep the selected IDs and offer a Retry action. The component drops late replies for older filters. After a scope change, titles stay hidden until the new scope confirms them. Validate the relationship again when saving.

Customize rendering with slots. `:result` receives a `GoodBase.Search.Result`. `:selected` receives `%{id: id, result: result_or_nil}`. `:empty`, `:loading`, and `:footer` receive the trimmed query. Your app owns record creation:

```heex
<.autocomplete field={@form[:customer_id]} resource={Customers} scope={@current_scope}>
  <:result :let={result}><strong>{result.title}</strong> {result.subtitle}</:result>
  <:empty :let={query}>No customers matching "{query}".</:empty>
  <:footer :let={query}>
    <.link patch={~p"/customers/new?#{%{name: query}}"}>Create customer</.link>
  </:footer>
</.autocomplete>
```

`<.highlight text={result.title} matches={result.highlights[:title]} />` marks every UTF-8 byte range in escaped text. `<.search_results>` and `<.search_result>` render a result list. Keep `<.combobox>` for a fixed list of local options.

### Search a listing

`<.search_input>` writes the term to `q`. In URL mode, it keeps your filters and sort, drops `q` when blank, drops `page`, `cursor`, `after`, and `before`, and replaces the history entry. In event mode, it sends the term to your LiveView and leaves the URL unchanged:

```heex
<.search_input id="customer-search" value={@params["q"]} patch={~p"/customers"} params={@params} />
<.search_input id="modal-search" value={@query} on_change="search_customers" />
```

Normalize the term with your typed filters before building the listing query. Render `{:error, {:validation, _}}` as an error and list nothing. Never fall back to an unfiltered listing.

On a page with saved views, declare the term in the page module and send changes to `GoodBaseWeb.ViewsHook`. LiveFilter updates keep the term, and term changes keep the filters:

```elixir
def text_params, do: [{"q", {:text, 500}}]
def save_text?, do: true # store the term in saved views; default false keeps it URL-only
```

```heex
<.search_input id="customer-search" value={@saved_views.state.text["q"]} on_change="view_text" />
<LiveFilter.bar filter={@livefilter} theme={:neutral} variant={:neutral} />
```

### Navigate and use ⌘K

```heex
<.resource_search id="product-search" scope={@current_scope}
  resources={[Products, Categories]} placeholder="Find a product or category" />
```

`resource_search` navigates to a result's internal `path` and omits results without one. Registered resources with `expose do command_palette true end` and a `path/1` callback or `display` path also appear in the ⌘K palette, grouped by label, up to 8 results each or the resource's `:command_palette` profile limit if lower.

Search contributes `search.palette` through the `command_palette.providers` installation hook. The `search: {:hook, "search.palette"}` entry in `:extra_command_palette_providers` keeps the original ordering among named extras. Set `config :goodbase_web, :extra_command_palette_providers, search: false` to remove it. Provider reads still use the current palette scope and resource permissions.

`apps/goodbase_search/test/support/example/` contains working examples of a form with a single picker, multiple chips, custom slots, a dependent country and city pair, a listing with saved views and navigation, and a palette resource.

## Picker client test cases

Use the `Customers` and `Picker` resources in `apps/goodbase_search/test/search_test.exs` for PostgreSQL examples. For clients that confirm selected IDs asynchronously, exercise these response sequences:

| Input | Completion order | Expected selection |
| --- | --- | --- |
| City `7`, country changes from US to Canada and back to US | The third request returns `7`. The second and first then return empty results. | Keep `7`. Only the latest request can confirm absence, even when an earlier request had the same filters. |
| IDs `1` through `101` | The first batch returns `2` through `100`. The request for `101` times out. | Keep all 101 pending confirmation. If both batches later succeed for the current selection and only `1` is absent, keep `2` through `101` in order. |

Never infer absence from suggestions. Confirm absence only after every resolution batch succeeds for the same scope, filters, profile, and selection.

## Choose indexes by matching strategy

The default `:text` strategy uses Torus `to_tsquery` with PostgreSQL's `simple` dictionary and plain text parsing. Only the final token acts as a prefix, and empty token streams match nothing. `:exact`, `:prefix`, and `:contains` compare case-insensitively and treat pattern characters literally. `:fuzzy` requires `pg_trgm` from Goodbase's extension migration. Setting `fuzzy: true` keeps the primary strategy and adds fuzzy matches.

Add only the indexes your product needs in a product migration. For a `customers.name` text column:

```sql
CREATE INDEX customers_search_name ON customers USING gin (to_tsvector('simple', name));
CREATE INDEX customers_lower_name ON customers (lower(name));
CREATE INDEX customers_trgm_name ON customers USING gin (name gin_trgm_ops);
```

On PostgreSQL 17 with 50,000 generated names built from `'customer ' || md5(i::text)`, `EXPLAIN` chose a bitmap index scan for the `c4ca4` full-text prefix, an index scan for lowercase equality, and a bitmap index scan for `ILIKE '%c4ca4%'`. The fuzzy predicate `word_similarity(term, name) >= 0.4` ran a sequential scan even with the trigram index. Check query plans on your own data before enabling fuzzy matching on large listings.

## Torus compatibility

Torus 0.7.0 installs the Elixir `pgvector` dependency, while direct search needs no PostgreSQL vector extension or embedding provider. Runtime field lists wrap Torus's single-column predicate in Ecto dynamics so the caller keeps its projection and ordering.

Torus 0.7 requires a literal hybrid `pre_filter` and otherwise ranks missing vectors. Search binds the model cutoff inside the embedding left join and sets `pre_filter: 1.0e308` only to exclude null distances from the semantic branch. The regression test in `apps/goodbase_search/test/vectors_test.exs` verifies the keyword-only score of `1/61` before and after switching dimensions.

## Optional embeddings

Review and copy all migrations from `apps/goodbase_search/priv/vector_migrations` into your application's `priv/repo/migrations` after the keyword migrations, then run your normal release migrations. The database needs `pgvector`. Configure the Repo codec, or add `Pgvector.extensions()` to your custom types module, and configure a Torus provider:

```elixir
config :goodbase, GoodBase.Repo, types: GoodBase.Search.VectorTypes
config :goodbase_search, :embedding_models, %{
  "v1" => [provider: MyApp.LocalEncoder, model: "example", dimensions: 384,
           distance: :cosine_distance, cutoff: 0.2, external: false]
}
```

Choose the cutoff by evaluating your model. Search supports `:cosine_distance` and `:l2_distance`. Give each new provider, model, or encoding configuration a new ID. Keep credentials in the provider's own configuration. Providers default to external processing, so mark an encoder local only if it processes all content locally.

Register the source. In a resource's `index` block, declare `retrieval true`, `embeddings true`, and `retrieval_content(& &1.body)` or a custom `content` callback. Search prefers `retrieval_content` and never prepends a resource's display title. In a collection's `retrieval` block, declare `embeddings true` to embed the submitted title and passages. Both blocks accept `external_embedding true`. Every source must allow external embedding before a shared question goes to an external provider.

`chunk_by :auto, max_tokens: 512, overlap: 64` splits by Markdown sections or grouped paragraphs. Windows estimate tokens and record byte offsets. Use `:tokens` for fixed windows, `:none` for short records, or a `GoodBase.Search.Chunker` module for custom formats. Bump the resource version after changing callback internals, and reindex changed definitions before backfilling.

Call `GoodBase.Search.Vectors.stage("v1")`, then repeat `reembed("v1", limit: 32)` until coverage is complete. After evaluation, call `activate("v1", evaluated: true, rollback_seconds: 86_400)`. Activation and rollback send a fixed compatibility probe. PgFlow fills missing active embeddings after publication. If the queue is unavailable, resume with `reembed`. Keep both providers configured through the rollback window. Repeat `rollback(previous_id)` until the previous ID is active, including after `:checkpoint_changed`. Recovery reconciles current chunks even when journal entries are missing. Pruning must call `protected?()` inside its deletion transaction.

To preview vector cleanup after setting the [retention policy](operations.md), run `mix goodbase.search.prune articles --vectors` or `GoodBase.Search.Operations.prune(MyApp.Search.Articles, vectors: true)`. Review the model and chunk pairs, journal IDs, and estimated bytes. Add `--delete` or `delete: true` to recheck and remove one batch, and repeat until empty. If a writer holds the journal lock, retry after `:checkpoint_changed`.

Cleanup stays off by default, and a rollback window or ongoing recovery blocks it across all resources. The retention period starts at the rollback deadline for retired vectors and at recording time for journal entries. Existing entries begin aging when you apply the timestamp migration. Cleanup keeps held versions and their vectors and changes, the active checkpoint, the latest entry per resource, model configurations, and collection originals. Without `--vectors`, pruning targets obsolete document versions.

To run the deterministic provider and ranking tests, start in `app/` with a fresh disposable database partition:

```sh
export MIX_TEST_PARTITION=_vectors MIX_ENV=test GOODBASE_APPS=all
mix ecto.create
mix ecto.migrate
(cd apps/goodbase_search && mix ecto.migrate --migrations-path priv/vector_migrations)
SEARCH_VECTOR_TEST=1 mix test apps/goodbase_search/test
```

The OpenAI smoke test sends synthetic passages and a question to a paid provider. It runs only when you also set `SEARCH_REAL_PROVIDER_TEST=1` and supply `OPENAI_API_KEY`. See [Search operations](operations.md) for failed inputs and rollback cancellation.

## Managed keyword indexing

Direct search needs none of this. Indexing adds globally ranked keyword search with `mode: :indexed` and passage retrieval without embeddings or a vector extension. The app's migrations create its tables, and both `mix ecto.migrate` and `GoodBase.Release.migrate/0` run them.

```elixir
defmodule MyApp.Search.Articles do
  use GoodBase.Search.Resource, schema: MyApp.Article
  field :title, weight: :high
  field :body

  index do
    track :automatic      # :automatic | :explicit
    sync :async           # :async | :sync | :manual
    freshness :strict     # :strict | :eventual
    metadata [:status]
    depends_on :author, fields: [:name]
    retrieval true
    chunk_by :markdown
  end

  def query(scope), do: MyApp.Articles.visible_to(scope)
end
```

Automatic and scheduled tracking run asynchronously, so `sync :sync` and `sync :manual` require `track :explicit`. Strict automatic tracking requires a `depends_on` declaration for every preloaded association. If you cannot declare one, use `freshness :eventual` or call `Search.refresh/2` yourself.

### Refresh without triggers

For a registered resource that can serve older text, set `track :scheduled` and `freshness :eventual` in the `index` block. Reads still check live visibility and account membership, and deletions and account moves hide old results immediately. Never reuse a source ID for different content within the same account while old passages remain visible.

Each drainer tick advances one page per scheduled resource. The first pass requests extraction in primary key order, and the second checks existing identities for deletions and moves. Each pass stops at the highest ID observed at the start. A restart resumes at the committed cursor. Locked rows and edits behind the cursor wait for the next sweep. Pending work keeps its lease and retry budget. Use `retry` for exhausted failures.

`GoodBase.Search.Maintenance.status(MyApp.Search.Articles).scheduled` reports sweep progress independently of reindexing. `GoodBase.Search.Maintenance.scheduled(MyApp.Search.Articles, batch_size: 100)` advances one page immediately, even during the wait between sweeps. A competing pass returns `{:ok, :busy}`. Completion means requests are queued, so check pending and failed counts for publication progress.

### Generate and install tracking

Automatic tracking uses triggers that live in your app's migrations. Those triggers record identities, generations, and invalidations without doing indexing work themselves. They capture every write path, including direct SQL, bulk updates, and account moves. A write that modifies only unwatched columns, such as `last_viewed_at`, creates no work.

```sh
mix goodbase.search.gen.migration --path apps/my_app/priv/repo/migrations   # development checkout only
mix ecto.migrate
mix goodbase.search.check
mix goodbase.search.reindex articles
```

Review the watched columns and dependencies in the generated migration. `mix goodbase.search.check` reports missing or outdated tracking. Regenerate tracking after changing inferred watches, including when you add a custom `retrieval_content` callback. Against a running release, call `bin/goodbase rpc 'IO.inspect(GoodBase.Search.Maintenance.check())'`. The same module provides `status`, `reindex`, and `reconcile`. Before excluding `goodbase_search` from a tracked database, drop the triggers in a reviewed migration and drain pending work. Never delete collection originals as a shortcut for uninstalling.

### Request indexing inside the write

```elixir
Repo.transact(fn ->
  with {:ok, article} <- Repo.insert(changeset),
       {:ok, _} <- Search.index(Articles, article) do
    {:ok, article}
  end
end)
```

Rolling back the transaction discards the indexing request as well. `index_many/3`, `delete/2`, and `refresh/2` also compose with `Ecto.Multi.run/3`. Passing `sync: true` publishes inside the caller's transaction and satisfies only the trigger's current generation. Manual targets hold their work until `GoodBase.Search.Indexing.process/2` or `release/2` runs. Both execute inline in bounded batches. `process/2` returns counts by outcome, and `release/2` returns the number published. Failed items stay held.

### Background drain

When an async resource or collection is registered, the app supervises `GoodBase.Search.Indexing.Drainer`. It drains at boot and then on a timer without needing `pg_cron`, notifications, or application callbacks. It also starts a PgFlow worker that a committed request enqueues to shorten the wait. Installations that use only direct, sync, or manual targets start neither.

Workers claim bounded batches with `SKIP LOCKED`. Each claim carries a lease token, the claimed generation, and an expiry, and another worker can reclaim an expired lease. Publication locks the identity and compares the generation, lease, and dependency epochs before activating a version, so a superseded or stale worker cannot overwrite or clear newer work. Failures retry with backoff up to `max_attempts`, then stay `failed` for repair.

```elixir
config :goodbase_search, GoodBase.Search.Indexing,
  drain_interval: 5_000, batch_size: 100, lease_seconds: 300, max_attempts: 5,
  scheduled_interval: 3_600_000 # milliseconds between a completed sweep and the next start
```

### Search and retrieve

```elixir
Search.search(scope, "INV-1042", mode: :indexed, resources: [Articles, MyApp.Search.Docs])
Search.retrieve(scope, "how long do refunds take", resource: MyApp.Search.Docs, limit: 8)
```

Indexed search returns one flat list ranked by score, then resource key, then source ID. It returns 20 results by default and up to 100, with a top-level `next_after` cursor bound to the request. Every page checks visibility again. For Ecto resources, Search intersects live IDs from `query(scope)` before ranking and limiting. Collections check the scope's account and `authorized?/1`. Strict freshness hides a version while newer work is pending or a dependency has changed. Eventual freshness serves the previous version until a new one publishes. Neither mode returns deleted, moved, or revoked rows.

The local keyword call above still returns `{:ok, rows}`. Passing `strategy:` or a context option requests a cited response instead. Put only approved text in `retrieval_content` or a custom `content` callback. Search rejects resources with only inferred fields for cited retrieval and similarity operations. Rebuild the index whenever you change what a source may disclose.

### Retrieve cited passages

```elixir
# Inside the resource
index do
  retrieval true
  retrieval_content & &1.public_body
end

expose do
  api only: [:retrieve, :similar]
  mcp only: [:retrieve, :get_passage, :get_document, :similar]
  support only: [:retrieve]
end

# In the caller
{:ok, response} = Search.retrieve(scope, question,
  resources: [Guides], strategy: :keyword, format: :markdown,
  count_mode: :estimated, max_tokens: 4000, max_per_document: 3,
  surrounding_chunks: 1)

Search.similar(scope, article, resource: Guides, limit: 5)
Search.similar(scope, draft, resource: Guides, filters: %{status: :published})
```

`response.context` contains untrusted source material, and Search never generates an answer. Each entry in `response.data` has a stable `id` built from version and position, plus a display `citation`. `Search.get_passage(scope, passage, resource: Guides)` checks live access and rejects retired versions. `Search.get_document(scope, Guides, source_id)` returns the current approved passages. Similarity uses the current indexed seed, excludes that seed from results, and returns one reference per document. Specify `:resource` when one schema has multiple retrieval definitions.

Choose `:text`, `:markdown`, or `:structured` JSON text before packing. Exact token counting is the default. Supply `tokenizer: &MyModel.count_tokens/1` or configure `:goodbase_search, :tokenizer` with a local function that counts tokens in the rendered string for your target model. Without a tokenizer, exact mode returns `:tokenizer_unavailable`. Estimated mode divides byte length by four, rounded up, and does not enforce a hard limit. Search stops at the first whole passage that exceeds the budget and reports `omitted_count` and `omission_reason` outside the context. Repack with `Search.Context.to_markdown(response, opts)` to recount the returned passages, or run retrieval again in the new format to reconsider omitted passages.

`:keyword` never calls a provider. `:auto` tries hybrid and falls back quietly to keyword when vectors are disabled. Both `:auto` and `:hybrid` report fallbacks in `warnings` along with the actual `strategy`, `partial`, and `coverage`. `:semantic` returns an error instead. Benchmark the provider before opting in.

### Grant each destination separately

```elixir
config :goodbase_search,
  resources: [Guides],
  transmission: %{Guides => [:retrieval_title, :hosted_llm]},
  tool_sources: [mcp: [Guides], member: [Guides], public: []]

config :goodbase, GoodBase.MCP, components: [GoodBase.Search.Tools]
```

Resource titles can come from human-only fields, so exposing them in retrieval requires `:retrieval_title`. Collections use their submitted title and content. Set `hosted: true` before sending material to a hosted model, and grant `:hosted_llm` on every included source. The tool adapters require `:hosted_llm` automatically. A `reranker:` function receives the question and passages after vector ranking only if every source grants `:external_rerank`, and must return `{:ok, ordered_passage_ids}` or `{:error, reason}`. Neither grant permits external embeddings; configure `external_embedding true` separately on each index.

The MCP component exposes six read-only tools: `list_sources`, `search`, `retrieve`, `get_document`, `get_passage`, and `find_similar`. To add keyword retrieval to Support, return `GoodBase.Search.Tools.support(fn -> current_scope() end)` from your product's `extra_tools/3` callback. Reload the caller's scope on each invocation, returning `nil` for revoked access and a separate public scope for visitors. For agent memory, index preferences in an account-scoped collection. Your product owns user and agent isolation, expiry, and corrections.

### Call the API and controls explicitly

`POST /api/v1/search/retrieve` accepts `q` and an optional `resource` or `resources`. `POST /api/v1/search/similar` accepts `resource` and either `q` or `source_id`. Both endpoints require `api:read` and the matching `api only:` entry; `api true` grants neither. The CLI commands `search retrieve` and `search similar` accept the same JSON through `--body`. Each account shares 120 rate-limit units per minute by default. Keyword queries cost 1 unit, and other strategies cost 10.

Questions allow up to 8,000 trimmed Unicode scalars, and blank questions return no hits. Retrieval defaults to 8 passages, with a maximum of 30, and 4,000 tokens, with a maximum of 16,000. Similarity excludes the seed before ranking and defaults to 5 records, with a maximum of 25. Both rank up to 30 candidate passages before deduplication, so multiple matches from one document can yield fewer results than requested.

In Phoenix, render `<.related_records id="duplicates" query={@draft} event="check" response={@result} />`, call `Search.similar/3` in the event handler, and clear `@result` when the draft changes. Omit `query` for related records. Use `passage_citation/1` and `passage_sources/1` for source links.

In React, call `useRetrieval({accountSlug})` or `useSimilar({accountSlug})` from `@agoodway/goodbase-react` and invoke `.mutate(body)` on an explicit user action. `RelatedRecords` from `@agoodway/goodbase-search-react` takes `accountSlug`, `resource`, and either `sourceId` or `query`. Typing never sends a request. Render citations with `<Citation source={passage} />` and `<CitationList sources={response.data} />` from `@agoodway/goodbase-ui`. After a 401 response, the client can refresh credentials, and the user must trigger the action again to resubmit.

### Collections

A collection stores documents that have no Ecto schema. Its originals in `search_collection_originals` are the source of truth. `Search.index(scope, Docs, %{id:, title:, content:, format:, metadata:})` creates or replaces a document within the scope's account, and `Search.delete(scope, Docs, id)` removes it. Both `authorized?/1` for reads and `can_write?/2` for writes deny access by default. `GoodBase.Search.Maintenance.rebuild/1` detaches active versions before rebuilding them, so reserve it for offline recovery and use `reindex` for live scans.

Your database operator owns backups. Before ingesting production data, document backup frequency, retention, deletion replay, and recovery targets. To recover, block ingestion and follow these steps:

1. Restore `search_collection_originals` into an isolated database.
2. Read deletions made after the backup with `GoodBase.Search.Maintenance.deleted_since(Docs, backup_time)` from the database that recorded them. Because tombstones are derived rows, keep your own deletion log in the same `{account_id, id}` shape if tombstones could also be lost.
3. Apply those deletions with `GoodBase.Search.Maintenance.replay_deletions(Docs, entries)` before serving any reads.
4. Compare tenant IDs, content, and metadata against expected records.
5. Run `GoodBase.Search.Maintenance.reindex(Docs)` and let the drain rebuild the index.

`apps/goodbase_search/test/restore_test.exs` rehearses these steps on a disposable database. Writes made after the backup are lost unless you replay them. Retired search text cannot replace a backup. Record the elapsed restore time and backup expiry before resuming ingestion. See the [operator guide](operations.md) for repair, model replacement, and retention.

### Measured on PostgreSQL 17

These measurements used 50,000 documents and 150,000 passages.

- Claiming 100 due rows out of 2,000 used the partial `due_at` index and took 1 ms.
- An identity lookup used its index and took 0.05 ms.
- At this size, the planner chose a sequential scan over the document GIN index in 13 ms. Forcing the index took 2.6 ms.
- A dependency rename with 1 child and with 100,000 children took about 0.5 ms in both cases because enumeration runs in the background.
- Coalescing pending work on the document row ran at about 14,000 requests per second across 16 clients. A separate pending table ran at about 20,000 requests per second. Search keeps the single row so leases and generations stay atomic.
