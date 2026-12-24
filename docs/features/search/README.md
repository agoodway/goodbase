# Goodbase Search

`goodbase_search` adds filters to a query you already authorize. Direct search uses your existing tables. The app's migrations install storage for managed indexing, but only registered async targets start background workers. Exclude the app with `GOODBASE_EXCLUDE_APPS=goodbase_search` or the umbrella's `user_apps.exs` selection.

```elixir
alias GoodBase.Search

MyApp.Customers.visible_to(scope)
|> Search.filter("acm", [:name, :email])
|> Repo.all()
```

For repeated use, declare a resource. `query/1` must return the rows the caller may see. Declare association paths only when those related values are also searchable by this caller. Use a scoped named binding and an Ecto dynamic expression for more restrictive relationships.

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

`normalize` returns `{:error, {:validation, errors}}` for invalid text, unknown filters or invalid values. Terms allow 500 Unicode scalar values after trimming. Direct builder calls with invalid terms raise `ArgumentError`. A blank term retains the scoped listing and its structured filters. Use `filter` with a resource instead of fields to reuse its matching rules on a caller-owned query. This does **not** call `query/1`.

The builders leave ordering alone. Request relevance explicitly or apply your usual listing sort. Relevance breaks ties by primary key. Use schemas with a single primary key for association paths and relevance ordering.

## Search and resolve visible records

For executed calls, return an unpaginated query with one full record per visible row from `query/1`. Search orders matches by relevance and primary key. A blank term returns no hits. Each call returns `{:ok, response}` or `{:error, reason}`. The `!` variants return the response or raise.

You can select the full root record explicitly and use `distinct: true` or `distinct: customer.id` to deduplicate joins before paging. Inside a `GoodBase.Repo` transaction, Search runs queries sequentially on the caller's connection so they see uncommitted changes. Outside a transaction, up to four resource queries run concurrently per request.

```elixir
Search.search(scope, "acme", resource: Customers, limit: 20)
picker = [profile: :typeahead, filters: %{status: :active}]
Search.suggest(scope, "ac", [resource: Customers] ++ picker)
Search.resolve(scope, Customers, selected_ids, picker)
```

Search defaults to one character and 20 hits, with a maximum of 100. Suggestions default to two characters and eight hits, with a maximum of 25. Resolve accepts one ID or up to 100 IDs, ignores suggestion limits and preserves order. Missing, filtered and inaccessible IDs all drop out. Use the same profile and filters for both picker calls.

Results contain a string ID, the resource key and display data. The first searchable field supplies the default title. Highlight ranges mark literal matches in the title, subtitle and description using UTF-8 byte offsets, inclusive start and exclusive end. Pass `highlight: false` to skip them.

You can match a collection such as `[:notes, :body]`. Display and metadata paths require a single related record at each step, such as `[:featured_note, :body]`. This keeps a suggestion from loading every note. If your first searchable field uses a collection, declare a separate display title.

## Choose who can discover a resource

Local calls with explicit modules need no registration. For discovery, add `config :goodbase_search, resources: [MyApp.Search.Customers]` to product config. Duplicate resource keys fail at startup. Pin `name: :customers` in `use GoodBase.Search.Resource` if the key must survive a module rename. Run `GoodBase.Search.Catalog.check()` after migrations to check registered fuzzy fields for `pg_trgm`.

Add these declarations inside the resource to narrow suggestions, customize results and grant operations:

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

`Search.resources(scope, :api)` lists allowed operations, equality filters and approved metadata even when no rows match. Declare computed fields with `metadata :price, :number, source: &price/1, nullable: true`. Only local calls get all declared metadata. Set `consumer:` in trusted adapter code. Override `available?(scope, operation)` to deny an operation for the current scope. `query/1` still controls which rows it can return.

`Search.search(scope, "acme")` uses only registered global opt-ins. Pass `consumer: :command_palette` for palette opt-ins and a default of two characters and eight hits per group.

## Continue or retry one direct search group

```elixir
opts = [resources: [Customers, MyApp.Search.Invoices], limit: 10, per_group: 6]
page = Search.search!(scope, "acme", opts)

for %{resource: key, next_after: token} when not is_nil(token) <- page.groups do
  Search.search(scope, "acme", [group: key, after: token] ++ opts)
end
```

Multiple resources share the total limit one hit per round, in request order. Read hits from `page.results` by resource key. A successful group with `next_after: nil` has no more hits. A failed group sets `page.partial?` and supplies `retry_after` instead. Pass that token as `after` with the same group and options. A single resource returns errors directly and keeps `next_after` on the response.

Cursors expire after one hour. Keep the scope, term, targets, filters and options unchanged. Each page checks current visibility again, so changes to the underlying records can affect page boundaries.

## Search from the API, CLI or React

With `api:read`, call `GET /api/v1/search/resources` to see the current account's allowed operations and limits. The example above allows `POST /api/v1/search/suggest` and `POST /api/v1/search/resolve`. Add `:search` to `api only:` to allow `POST /api/v1/search` too. JSON highlight offsets count UTF-16 code units so JavaScript can use `slice(start, end)`.

The CLI accepts the same JSON body. For example, after enabling indexing on both resources:

```sh
goodbase search query --body '{"q":"acme","resources":["customers","projects"],"mode":"indexed"}'
```

Indexed search returns a single ranked list. Send its `next_after` as `after` with the original request. Omit `group`, `group_by`, `per_group` and `min_chars`. Direct search remains the default.

Use `ResourceSearch` and `ResourceAutocomplete` from `@agoodway/goodbase-search-react` for ready-made controls. For custom layouts, `@agoodway/goodbase-react` exports `useSearchResources`, `useSuggestions`, `useResolvedRecords`, `useSearch` and `useInfiniteSearch`. Run `just export-client-contract <dir>` here and `just spec-app <dir>` in the web checkout after changing resource declarations to refresh the app's TypeScript types.

## Use resources in Phoenix pages

Import the components in your app's `html_helpers` and merge Search's hooks into `apps/goodbase_web/assets/js/user_app.js`, which your app owns:

```elixir
import GoodBase.SearchWeb.Components
```

```javascript
import {hooks as search} from "phoenix-colocated/goodbase_search"
export const hooks = {...search}
```

The components use Goodbase's shared form and popover styles. Tailwind already scans every umbrella app's `lib/`, so you add no CSS imports or sources. Without the hooks, pages still render, but suggestions don't open.

### Pick records in a form

```heex
<.autocomplete field={@form[:customer_id]} label="Customer"
  resource={MyApp.Search.Customers} scope={@current_scope} />

<.autocomplete field={@form[:assignee_ids]} label="Assignees" resource={Members}
  scope={@current_scope} multiple clearable max_selected={5} min_chars={1} limit={10}
  placeholder="Search team members" hint="Choose up to five team members." />
```

The parent LiveView adds no search handlers. It owns validation and saving as usual. The field shows titles and submits IDs, with `name[]` and a leading blank for `multiple`. Every change dispatches `input` on the hidden field, so the form's `phx-change` runs. Existing values resolve to titles automatically. The defaults are the `:typeahead` profile, two characters, eight results and 200 ms. Unknown profiles and invalid filters show an error instead of searching.

Dependent filters narrow both suggestions and the selection:

```heex
<.autocomplete field={@form[:city_id]} label="City" resource={Cities}
  scope={@current_scope} filters={%{country_id: @form[:country_id].value}}
  disabled={is_nil(@form[:country_id].value)} />
```

When the filters, scope or value change, the component resolves the selection again in batches of up to 100 IDs. It removes only IDs that a complete, successful resolution of the current selection no longer returns, and then notifies the form once. Failures and timeouts keep the IDs and offer Retry. Late replies for older filters are dropped. After a scope change, titles stay hidden until the new scope confirms them. Validate the relationship again when saving.

Customize rendering with slots. `:result` gets a `GoodBase.Search.Result`. `:selected` gets `%{id: id, result: result_or_nil}`. `:empty`, `:loading` and `:footer` get the trimmed query. Your app owns record creation:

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

`<.search_input>` writes the term to `q`. In URL mode, it keeps your filters and sort, drops `q` when blank, drops `page`, `cursor`, `after` and `before`, and replaces the history entry. In event mode, it sends the term to your LiveView and leaves the URL alone:

```heex
<.search_input id="customer-search" value={@params["q"]} patch={~p"/customers"} params={@params} />
<.search_input id="modal-search" value={@query} on_change="search_customers" />
```

Normalize the term with your typed filters before building the listing query. Show `{:error, {:validation, _}}` as an error and list nothing. Never fall back to the unfiltered listing.

On a page with saved views, declare the term in the page type and send changes to `GoodBaseWeb.ViewsHook`. LiveFilter updates keep the term, and term changes keep the filters:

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

`resource_search` navigates to a result's internal `path` and omits results without one. Registered resources with `expose do command_palette true end` and a `path/1` also appear in the existing ⌘K palette, grouped by label, up to eight each or the resource's `:command_palette` profile limit if lower.

Search contributes `search.palette` through the `command_palette.providers` installation hook.
The `search: {:hook, "search.palette"}` entry in `:extra_command_palette_providers`
keeps the original ordering among named extras. Set
`config :goodbase_web, :extra_command_palette_providers, search: false` to remove it.
Provider reads still use the current palette scope and resource permissions.

`test/support/example/` contains working examples: a form with a single picker, multiple chips, custom slots and a dependent country/city pair, a listing with saved views and navigation, and a palette resource.

## Picker client test cases

Use the `Customer` and `Picker` resources in `test/search_test.exs` for PostgreSQL examples. For clients that confirm selected IDs asynchronously, exercise these response sequences:

| Input | Completion order | Expected selection |
| --- | --- | --- |
| City `7`, country changes US → Canada → US | The third request returns `7`. The second and first then return empty results. | Keep `7`. Only the latest request can confirm absence, even when an earlier request had the same filters. |
| IDs `1` through `101` | The first batch returns `2` through `100`. The request for `101` times out. | Keep all 101 pending confirmation. If both batches later succeed for the current selection and only `1` is absent, keep `2` through `101` in order. |

Never infer absence from suggestions. Confirm only after all resolution batches succeed for the same scope, filters, profile and selection.

## Choose indexes by matching strategy

The default `:text` strategy uses Torus `to_tsquery` with PostgreSQL's `simple` dictionary and plain text parsing. Only the final token is a prefix. Empty token streams don't match. `:exact`, `:prefix` and `:contains` compare case-insensitively and treat pattern characters literally. `:fuzzy` requires `pg_trgm` from Goodbase's extension migration. `fuzzy: true` keeps the primary strategy and adds fuzzy matches.

Choose only the indexes your product needs in a product migration. For a `customers.name` text column:

```sql
CREATE INDEX customers_search_name ON customers USING gin (to_tsvector('simple', name));
CREATE INDEX customers_lower_name ON customers (lower(name));
CREATE INDEX customers_trgm_name ON customers USING gin (name gin_trgm_ops);
```

On PostgreSQL 17 with 50,000 generated names (`'customer ' || md5(i::text)`), `EXPLAIN` showed a bitmap index scan for the `c4ca4` full-text prefix, an index scan for lowercase equality, and a bitmap index scan for `ILIKE '%c4ca4%'`. The fuzzy predicate `word_similarity(term, name) >= 0.4` used a sequential scan even with the trigram index. Check plans on your own data before enabling fuzzy matching on large listings.

## Torus compatibility

Torus 0.7.0 installs the Elixir `pgvector` dependency. Direct search needs no PostgreSQL vector extension or embedding provider. Runtime field lists use Ecto dynamics around Torus's single-column predicate so the caller retains its projection and ordering.

Torus 0.7 requires a literal hybrid `pre_filter` and otherwise ranks missing vectors. Search binds the model cutoff in the embedding left join and uses `pre_filter: 1.0e308` only to exclude null distances from the semantic branch. The regression in `test/vectors_test.exs` checks the keyword-only score of 1/61 before and after switching dimensions.

## Optional embeddings

Review and copy all migrations from `priv/vector_migrations` into your application's `priv/repo/migrations` after the keyword migrations. Run your normal release migrations. The database needs pgvector. Configure the Repo codec (or add `Pgvector.extensions()` to your custom types) and a Torus provider:

```elixir
config :goodbase, GoodBase.Repo, types: GoodBase.Search.VectorTypes
config :goodbase_search, :embedding_models, %{
  "v1" => [provider: MyApp.LocalEncoder, model: "example", dimensions: 384,
           distance: :cosine_distance, cutoff: 0.2, external: false]
}
```

Choose the cutoff by evaluating your model. Search supports `:cosine_distance` and `:l2_distance`. Give each new provider, model or encoding configuration a new ID. Keep credentials in the provider's own configuration. Providers default to external. Only mark an encoder local if it processes all content locally.

Register the source. In a resource's `index` block declare `retrieval true`, `embeddings true` and `retrieval_content(& &1.body)` or a custom `content` callback. Search prefers `retrieval_content` and never prepends a resource's display title. In a collection's `retrieval` block declare `embeddings true` to embed the submitted title and passages. Both blocks accept `external_embedding true`. Every source must allow external embedding before a shared question goes to an external provider.

`chunk_by :auto, max_tokens: 512, overlap: 64` uses Markdown sections or grouped paragraphs. Windows estimate tokens and keep byte offsets. Use `:tokens` for fixed windows, `:none` for short records or a `GoodBase.Search.Chunker` module for custom formats. Bump the resource version after changing callback internals and reindex changed definitions before backfilling.

Call `GoodBase.Search.Vectors.stage("v1")`, then repeat `reembed("v1", limit: 32)` until coverage is complete. After evaluation, call `activate("v1", evaluated: true, rollback_seconds: 86_400)`. Activation and rollback send a fixed compatibility probe. PgFlow fills missing active embeddings after publication. If the queue is unavailable, resume with `reembed`. Keep both providers configured through the rollback window. Repeat `rollback(previous_id)` until the previous ID is active, including after `:checkpoint_changed`. Recovery reconciles current chunks even if journal entries are missing. Pruning must check `protected?()` inside its deletion transaction.

To preview vector cleanup after setting the [retention policy](operations.md), run `mix goodbase.search.prune articles --vectors` or `GoodBase.Search.Operations.prune(MyApp.Search.Articles, vectors: true)`. Review the model/chunk pairs, journal IDs and estimated bytes. Add `--delete` or `delete: true` to recheck and remove one batch. Repeat until empty. If a writer holds the journal lock, retry after `:checkpoint_changed`.

Cleanup stays off by default. A rollback window or ongoing recovery blocks it across all resources. The retention period starts at the rollback deadline for retired vectors and at recording time for journal entries. Existing entries start aging when you apply the timestamp migration. Cleanup keeps held versions and their vectors and changes, the active checkpoint, the latest entry per resource, model configurations and collection originals. Without `--vectors`, pruning still targets obsolete document versions.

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

Direct search needs none of this. Indexing adds globally ranked keyword search (`mode: :indexed`) and passage retrieval without embeddings or a vector extension. Its tables come from this app's migrations, which the umbrella `mix ecto.migrate` and `GoodBase.Release.migrate/0` run.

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

Automatic and scheduled tracking run asynchronously, so `sync :sync` and `sync :manual` require `track :explicit`. Strict automatic tracking needs a `depends_on` for every preloaded association. If you can't declare one, use eventual freshness or call `Search.refresh/2` yourself.

### Refresh without triggers

For a registered resource that can serve older text, set `track :scheduled` and `freshness :eventual` in the `index` block. Reads still check live visibility and account membership. Deletions and account moves hide old results immediately. Never reuse a source ID for different content within the same account while old passages may still be visible.

Each drainer tick advances one page per scheduled resource. The first pass requests extraction in primary key order. The second checks existing identities for deletions and moves. Each pass stops at the highest ID it saw at the start. A restart resumes at the committed cursor. Locked rows and edits behind the cursor wait for another sweep. Pending work keeps its lease and retry budget. Use `retry` for exhausted failures.

`GoodBase.Search.Maintenance.status(MyApp.Search.Articles).scheduled` reports progress independently of reindexing. `GoodBase.Search.Maintenance.scheduled(MyApp.Search.Articles, batch_size: 100)` advances one page immediately, even during the wait between sweeps. A competing pass returns `{:ok, :busy}`. Completion means requests are queued. Check pending and failed counts for publication progress.

### Generate and install tracking

Automatic tracking uses triggers that live in your app's migrations. These triggers record identities, generations and invalidations, and do no indexing work themselves. They catch every write path, including direct SQL, bulk updates and account moves. A change that touches only unwatched columns, such as `last_viewed_at`, creates no work.

```sh
mix goodbase.search.gen.migration --path apps/my_app/priv/repo/migrations   # development checkout only
mix ecto.migrate
mix goodbase.search.check
mix goodbase.search.reindex articles
```

Review the watched columns and dependencies in the generated migration. `check` reports missing or outdated tracking. Regenerate tracking after changing inferred watches, including when adding a custom `retrieval_content` callback. For a running release, use `bin/goodbase rpc 'IO.inspect(GoodBase.Search.Maintenance.check())'`. The same module provides `status`, `reindex` and `reconcile`. Before excluding this app from a database that is already tracked, drop the triggers in a reviewed migration and drain pending work. Never delete collection originals as a shortcut for uninstalling.

### Request indexing inside the write

```elixir
Repo.transact(fn ->
  with {:ok, article} <- Repo.insert(changeset),
       {:ok, _} <- Search.index(Articles, article) do
    {:ok, article}
  end
end)
```

Rolling back the transaction discards the request too. `index_many`, `delete` and `refresh` also compose with `Ecto.Multi.run/3`. Passing `sync: true` publishes inside the caller's transaction and satisfies only the trigger's current generation. Manual targets hold their work until `GoodBase.Search.Indexing.process/2` or `release/2`. Both run inline in bounded batches. `process` returns counts by outcome and `release` returns the number published. Failures remain held.

### Background drain

When an async resource or collection is registered, the app supervises `GoodBase.Search.Indexing.Drainer`. It drains at boot and then on a timer, with no dependency on pg_cron, notifications or callbacks. It also starts a PgFlow worker that a committed request enqueues to shorten the wait. Installations that are direct-only, sync-only or manual-only start neither.

Workers claim bounded batches with `SKIP LOCKED`. Each claim carries a lease token, the claimed generation and an expiry, and an expired lease can be reclaimed. Publication locks the identity and compares the generation, lease and dependency epochs before activating a version. A superseded or stale worker can neither overwrite nor clear newer work. Failures retry with backoff up to `max_attempts`, then stay `failed` for repair.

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

Indexed search returns one flat list ranked by score, then resource key, then source ID. It returns 20 results by default (100 maximum) with a top-level `next_after` bound to the request. Every page checks visibility again. For Ecto resources, the live IDs from `query(scope)` are intersected before ranking and limiting. Collections use the scope's account and `authorized?/1`. Strict freshness hides a version while newer work is pending or a dependency changed. Eventual freshness serves the previous version until a new one is published. Neither mode shows deleted, moved or revoked rows.

The local keyword call above still returns `{:ok, rows}`. Adding `strategy:` or a context option requests a cited response. Only use approved text in `retrieval_content` or custom `content`. Search rejects a resource with only inferred fields for the new operations. Rebuild the index when you change what a source may disclose.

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

`response.context` contains untrusted source material. Search never generates an answer. Each entry in `response.data` has a stable `id` made from version and position, plus a display `citation`. `Search.get_passage(scope, passage, resource: Guides)` checks live access and rejects retired versions. `Search.get_document(scope, Guides, source_id)` returns the current approved passages. Similarity uses the current indexed seed, excludes it from results and returns one reference per document. Specify the resource when a schema has several retrieval definitions.

Choose `:text`, `:markdown` or `:structured` (JSON text) before packing. Exact counting is the default. Supply `tokenizer: &MyModel.count_tokens/1` or configure `:goodbase_search, :tokenizer` with a local function that counts the rendered string for the target model. Without it exact mode returns `:tokenizer_unavailable`. Estimates use bytes divided by four, rounded up. They do not enforce a hard limit. Search stops at the first whole passage that does not fit and reports `omitted_count` and `omission_reason` outside the context. Repack with `Search.Context.to_markdown(response, opts)` to recount the returned passages, or repeat retrieval in the new format to reconsider omitted passages.

`:keyword` never calls a provider. `:auto` tries hybrid and quietly uses keyword when vectors are disabled. Both `:auto` and `:hybrid` report failures in `warnings` with the actual `strategy`, `partial` and `coverage`. `:semantic` returns an error instead. Benchmark the provider before opting in.

### Grant each destination separately

```elixir
config :goodbase_search,
  resources: [Guides],
  transmission: %{Guides => [:retrieval_title, :hosted_llm]},
  tool_sources: [mcp: [Guides], member: [Guides], public: []]

config :goodbase, GoodBase.MCP, components: [GoodBase.Search.Tools]
```

Resource titles can come from human-only fields, so they require `:retrieval_title`. Collections use their submitted title and content. Set `hosted: true` before passing material to a hosted model. Every source must grant `:hosted_llm`. The tool adapters require that grant automatically. A `reranker:` function receives the question and passages after vector ranking only if every source grants `:external_rerank`. Return `{:ok, ordered_passage_ids}` or `{:error, reason}`. Neither grant permits external embeddings. Configure `external_embedding` separately on each index.

The MCP component exposes six read-only tools: `list_sources`, `search`, `retrieve`, `get_document`, `get_passage` and `find_similar`. To add keyword retrieval to Support, return `GoodBase.Search.Tools.support(fn -> current_scope() end)` from your product's `extra_tools/3`. Reload the caller's scope on each invocation. Return `nil` for revoked access and a separate public scope for visitors. For agent memory, index preferences in an account-scoped collection. The product owns user and agent isolation, expiry and corrections.

### Call the API and controls explicitly

`POST /api/v1/search/retrieve` accepts `q` and optional `resource` or `resources`. `POST /api/v1/search/similar` takes `resource` and either `q` or `source_id`. Both need `api:read` and the corresponding `api only:` entry. `api true` grants neither. The CLI commands `search retrieve` and `search similar` take the same JSON via `--body`. The account shares 120 units per minute by default. Keyword costs one unit, other strategies cost ten.

Questions allow 8,000 trimmed Unicode scalars. Blank questions return no hits. Retrieval defaults to 8 passages (maximum 30) and 4,000 tokens (maximum 16,000). Similarity excludes the seed before ranking and defaults to 5 records (maximum 25). Both rank up to 30 candidate passages before deduplication, so several matches from one document can leave fewer results than requested.

In Phoenix, use `<.related_records id="duplicates" query={@draft} event="check" response={@result} />`. Call `Search.similar` in the event handler and clear `@result` on edits. Omit `query` for related records. Use `passage_citation/1` and `passage_sources/1` for source links.

In React, call `useRetrieval({accountSlug})` or `useSimilar({accountSlug})` from `@agoodway/goodbase-react` and invoke `.mutate(body)` on explicit action. `RelatedRecords` from `@agoodway/goodbase-search-react` takes `accountSlug`, `resource` and either `sourceId` or `query`. Typing never sends a request. Use `<Citation source={passage} />` and `<CitationList sources={response.data} />` from `@agoodway/goodbase-ui`. After a 401, the client can refresh credentials but requires another action to submit these requests again.

### Collections

A collection stores documents that have no Ecto schema. Its originals in `search_collection_originals` are the source of truth. `Search.index(scope, Docs, %{id:, title:, content:, format:, metadata:})` creates or replaces a document within the scope's account, and `Search.delete(scope, Docs, id)` removes it. Both reads (`authorized?/1`) and writes (`can_write?/2`) are denied by default. `GoodBase.Search.Maintenance.rebuild/1` detaches active versions before rebuilding them. Reserve this for offline recovery. Use `reindex` for a live scan.

Your database operator owns backups. Before ingesting production data, record backup frequency, retention, deletion replay and recovery targets. To recover, block ingestion and follow these steps:

1. Restore originals into an isolated database.
2. Read the deletions made after the backup with `Maintenance.deleted_since(Docs, backup_time)` from the database that saw them. Tombstones are derived rows, so if you could lose them too, keep your own deletion log in the same `{account_id, id}` shape.
3. Apply those deletions with `Maintenance.replay_deletions(Docs, entries)` before anything is served.
4. Compare tenant IDs, content and metadata against what you expect.
5. Run `Maintenance.reindex(Docs)` and let the drain rebuild the index.

`test/restore_test.exs` rehearses these steps on a disposable database. Writes made after the backup are lost unless you replay them. Retired search text cannot replace a backup. Record the elapsed restore time and backup expiry before resuming ingestion. See the [operator guide](operations.md) for repair, model replacement and retention.

### Measured on PostgreSQL 17

The test data had 50,000 documents and 150,000 passages.

- Claiming 100 due rows out of 2,000 used the partial `due_at` index and took 1 ms.
- An identity lookup used its index and took 0.05 ms.
- At this size the planner chose a sequential scan over the document GIN index (13 ms). Forcing the index took 2.6 ms.
- A dependency rename with 1 child and with 100,000 children took the same time, about 0.5 ms, because enumeration happens in the background.
- Coalescing pending work on the document row ran at about 14k requests/s across 16 clients. A separate pending table ran at about 20k/s. The design keeps the single row so leases and generations stay atomic.
