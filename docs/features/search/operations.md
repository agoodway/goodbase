# Search operations

Run `bin/goodbase rpc` against a running release so commands use the node's loaded configuration, repo, and workers. Restrict release shell access to trusted operators. The examples below use `MyApp.Search.Articles` with the registered key `articles`.

```sh
bin/goodbase rpc 'IO.inspect(GoodBase.Search.Maintenance.check())'
bin/goodbase rpc 'IO.inspect(GoodBase.Search.Operations.status(), limit: :infinity)'
bin/goodbase rpc 'IO.inspect(GoodBase.Search.Maintenance.reconcile(MyApp.Search.Articles, batch_size: 100))'
bin/goodbase rpc 'IO.inspect(GoodBase.Search.Maintenance.retry(MyApp.Search.Articles, batch_size: 100))'
bin/goodbase rpc 'IO.inspect(GoodBase.Search.Maintenance.reindex(MyApp.Search.Articles, batch_size: 100, max_batches: 1))'
```

## Check the installation before requesting work

1. Apply the core, search, and product source migrations before installing generated tracking triggers. Generate and review product migrations in a development checkout only, and deploy them through `GoodBase.Release.migrate/0`. A keyword deployment needs no vector extension. For embeddings, install compatible vector storage and repo types before enabling a provider.
2. Run `GoodBase.Search.Maintenance.check/0` and fix missing tables, fields, extensions, tracking triggers, or incompatible dimensions before starting a backfill. The compiler rejects unsupported resource declarations. Recommended indexes and worker warnings appear separately. Startup never runs DDL.
3. Read `GoodBase.Search.Operations.status/0` or open **System > Search** at `/admin/search`. Refreshing reads the database without contacting providers. Each superadmin action confirms one batch of up to 100 records across all accounts. Disable the admin page with `config :goodbase_web, :extra_browser_routers, search: false` and `config :goodbase_web, :admin_nav, system: [items: [search: false]]`. Enable GoodBase Audit delivery to retain operator records. The admin page records the operator user, while release calls record the system actor.

`GoodBase.Search.Maintenance.status(MyApp.Search.Articles, account_id: uuid)` limits identity counts to one account. Backfill and dependency enumeration run across the whole resource. Generations are tracked per identity, so their maxima can agree while individual rows lag behind. Check pending age, expired leases, oldest due work, and last publication. The drain reclaims expired leases independently of reconciliation. Manual targets hold requests until `GoodBase.Search.Indexing.process(MyApp.Search.Articles)` runs. Coverage measures ready documents among known live identities, so run reconciliation to discover source records that have no identity yet. A disabled provider differs from an enabled model whose embedded count has stopped advancing.

In a development checkout, use `mix goodbase.search.check`, `status`, `reconcile`, `retry`, or `reindex`. Omitting the resource key processes every registered target. `status` accepts `--account-id UUID`. For a non-sensitive example, run `mix goodbase.search.explain articles acme --user UUID --account SLUG`, or call `GoodBase.Search.Indexed.explain(scope, MyApp.Search.Articles, term)` with a live authorized scope in a release. That command returns the matching fields, weights, ranking function, and planner-selected indexes. Because shell history can retain command arguments, never pass private user questions on the command line.

## Resume the right checkpoint

Apply the standard Search migrations `20261213144931_checkpoint_scheduled_search` and `20261213144932_index_scheduled_search_documents` before deploying the scheduled drain. Vector installations also need `20261213144933_date_search_embedding_changes` and `20261213144934_index_search_embedding_retention` after the earlier vector migrations, plus `20261225090400_paid_embedding_batches` if any configured model uses metered spending with `billing: {:spending, ...}`. Review and copy the optional migrations from `apps/goodbase_search/priv/vector_migrations` into your product migrations before packaging.

Run `bin/goodbase eval 'GoodBase.Release.migrate()'` on one node before starting new nodes. Both index migrations build concurrently outside the migration lock. If an index build stops early, inspect `pg_index.indisvalid` and drop any invalid index from that build before retrying. Roll back in reverse order.

The admin dashboard shows how many source records a scan has requested. A saved checkpoint resumes when you trigger **Reindex**, even after a restart. **Scan complete** marks the end of that scan. Check ready documents and pending work separately before calling publication complete. Release status includes the scan cursor, which can contain an account ID and an external source ID, so keep it out of tickets and logs.

Scheduled reconciliation keeps its own checkpoint. `GoodBase.Search.Maintenance.status(MyApp.Search.Articles).scheduled` returns `phase`, `cursor`, `stop_at`, `requested`, and `finished_at`, or `nil` for unscheduled targets and before the first sweep. The drain advances each registered scheduled target by one page on each tick. After a sweep finishes, `:scheduled_interval` under `GoodBase.Search.Indexing` sets the wait in milliseconds and defaults to 3,600,000. Run the following command to advance one page manually, since `reindex` does not advance the scheduled sweep:

```sh
bin/goodbase rpc 'IO.inspect(GoodBase.Search.Maintenance.scheduled(MyApp.Search.Articles, batch_size: 100))'
```

## Pick the smallest repair

| Symptom | Action |
| --- | --- |
| Changed permissions, display path, or icon | Check a live authorized read. You do not need a backfill. |
| Missing sources, orphaned identities, or outdated definitions | Run `reconcile` for that resource and repeat while `batch_full` is `true`. Recheck after concurrent writes settle because reconciliation skips locked rows. |
| Exhausted attempts | Fix the underlying cause, then run `retry` once to reset a bounded batch of failures. Reconciliation reports failures without resetting their attempt budgets. |
| Changed weights, extraction, or chunking | Bump the index version for callback changes. Reconcile a changed definition or run `reindex --batch-size 100 --max-batches 1` for a source scan. Repeat to resume, or pass `--restart` to discard the checkpoint. A finished scan starts over on the next run. Unchanged content hashes keep the active version. |
| Model or dimensions changed | Stage a compatible model, then backfill embeddings independently. |

The `goodbase.search` metrics track query and index durations, failures, retries, embedding usage, queue age, and coverage. Status snapshots report storage for retained versions, passages, and indexes, excluding collection originals. Never log raw questions, provider credentials, or unsanitized SQL plans.

## Replace a model without changing keyword search

Call `GoodBase.Search.Operations.model/3` over RPC. The equivalent checkout tasks are `mix goodbase.search.stage B`, `mix goodbase.search.reembed B --limit 32`, `mix goodbase.search.activate B --evaluated --rollback-seconds 86400`, and `mix goodbase.search.rollback A --limit 32`.

1. Call `Operations.model(:stage, "B")`, then repeat `Operations.model(:reembed, "B", limit: 32)` while model A keeps serving. Confirm compatible dimensions, complete coverage after live edits and deletes, and evaluation results on a fixed corpus.
2. After approval, call `Operations.model(:activate, "B", evaluated: true, rollback_seconds: 86400)`. Choose a rollback window that covers your product's recovery needs, and record the previous model ID and protection deadline.
3. To revert, repeat `Operations.model(:rollback, "A", limit: 32)` until model A is active. If a provider fails, restore access and resume catch-up while keeping keyword search available. Never force a switch past incomplete coverage or bypass the checkpoint fence.

If activation or rollback returns `:checkpoint_changed`, a write to an eligible source or dependency overlapped verification. Let indexing catch up, check coverage, and retry the operation. To abandon recovery, run `Operations.model(:cancel, "A")` or `mix goodbase.search.cancel A`. Model B keeps serving. Cancellation works without model A's provider and preserves the original deadline. Once that deadline passes, you cannot restart a cancelled recovery.

PgFlow retries provider outages without charging individual chunks. If those retries run out, resume with `reembed`. When a provider accepts the fixed compatibility probe but rejects a batch, Search splits the batch to isolate the failing input. After three isolated failures, Search marks the chunk as `failed` for that model. Other chunks can continue, but the model cannot activate while coverage is incomplete. Fix the input or provider, call `GoodBase.Search.Vectors.Batch.retry_failed("A")` to reset exhausted chunks for model A, and resume `reembed` or `rollback`. The admin dashboard's document retry action does not reset embedding failures.

The dashboard displays the UTC rollback deadline for every retired or recovering model. Start rollback before that deadline. An active recovery stays protected past the deadline. After switching back, check the newly active model's original protection deadline as well, because cleanup can remain blocked even after the newly retired model's window closes. Coverage counts eligible current chunks, so live writes can change the denominator. Full coverage alone does not confirm a switch, so refresh and verify which model is active.

Run an [application-owned evaluation](evaluation.md) before approving a switch. Keep the corpus and authorized scope fixed. Because a staged model does not serve queries, evaluate in an isolated installation where model B is active. Obtain approval to send the evaluation corpus to the provider and incur any fees before running the command. The default guide suite uses keyword search, so select semantic retrieval explicitly:

```sh
bin/goodbase rpc '
  %{active: "B"} = GoodBase.Search.Vectors.status()
  {:ok, model} = GoodBase.Search.Vectors.Model.config("B")
  {scope, opts} = MyApp.GuideEvaluation.suite()
  opts = Keyword.merge(opts, strategy: :semantic, approve_external: true, model: model.id, cutoff: model.cutoff)
  {:ok, %{degraded: false, usage: %{calls: calls}} = report} = GoodBase.Search.Evaluation.run(scope, opts)
  true = calls > 0 and calls == length(opts[:cases])
  IO.inspect(report, limit: :infinity)'
```

Compare that report with the same cases on model A. Require full coverage, zero fallbacks, and acceptable retrieval quality and latency before approving model B. Repeat the comparison with `:hybrid` if the product will serve hybrid queries.

Search ranks authorized chunks with exact vector distance instead of IVFFlat or HNSW indexes, because global approximate indexes drop exact neighbors and let denied rows consume candidate slots under account-scoped filters. To benchmark exact and approximate scans locally on a fresh disposable database with pgvector, run from `app/`:

```sh
export MIX_TEST_PARTITION=_vector_bench MIX_ENV=test GOODBASE_APPS=all
mix ecto.create
mix ecto.migrate
(cd apps/goodbase_search && mix ecto.migrate --migrations-path priv/vector_migrations)
SEARCH_VECTOR_TEST=1 SEARCH_VECTOR_BENCH=1 mix test apps/goodbase_search/test/vector_benchmark_test.exs
```

## Retention requires an explicit policy

Automatic pruning is off by default. The product database operator owns retention, legal holds, backup expiry, deletion replay, and the [isolated restore drill](README.md#collections). Deleting a collection source removes its original row. Publishing a new version detaches retired derived text, which can remain on disk until cleanup runs. Do not treat pruning as an erasure guarantee. Resolve citations by the exact authorized version and passage, and return unavailable when absent instead of substituting current text.

After reviewing those obligations, configure `:goodbase_search, :retention` with a positive `seconds` value and an explicit `protected_versions` list of integer version IDs. An empty list confirms that no extra holds apply. A missing policy or unknown rollback protection state blocks pruning. Keep hold lists consistent across all nodes.

```sh
bin/goodbase rpc 'IO.inspect(GoodBase.Search.Operations.prune(MyApp.Search.Articles))'
bin/goodbase rpc 'IO.inspect(GoodBase.Search.Operations.prune(MyApp.Search.Articles, delete: true))'
```

The checkout equivalent is `mix goodbase.search.prune articles [--delete]`. Review the returned version IDs, passage count, and estimated row bytes first. Deletion rechecks eligibility under the lifecycle lock and locks eligible identities, so concurrent writes can change the batch. Both version creation and the last change to the identity's active version must predate the retention cutoff. An unchanged sweep does not restart the retention timer. Active, leased, pending, and protected versions stay untouched. Rollback protection blocks cleanup through the rollback window and any ongoing recovery. Repeat in bounded batches. PostgreSQL may reuse freed space without shrinking data files.

To preview expired retired embeddings and old change journal rows instead of document versions, run `Operations.prune(MyApp.Search.Articles, vectors: true)` or `mix goodbase.search.prune articles --vectors`. Confirm that the running release supports vector cleanup and that the preview targets vectors before passing `delete: true` or `--delete`, because older releases ignore unknown options and prune versions instead.

## Restore originals before serving reads

1. Record the snapshot boundary, expected account and source IDs, backup expiry, and start time. Stop ingestion and keep the restore database isolated from readers, providers, and production workers. Migrate a fresh database with the same release. For a collection-only drill, dump `search_collection_originals` with `pg_dump -Fc --data-only -t public.search_collection_originals` and load it into the fresh database with `pg_restore --exit-on-error --data-only`. Preserve the rest of the product database and identity history separately. Never replace a live index with this drill database.
2. On the surviving source, call `GoodBase.Search.Maintenance.deleted_since(MyApp.Search.Guides, backup_time)` with the UTC snapshot boundary. Transfer the `{account_id, id}` entries securely. If tombstones could be lost as well, keep an independent deletion log. Replay later writes and deletions in commit order, including account moves and recreations. Stop if the history has gaps.
3. On the isolated release, call `GoodBase.Search.Maintenance.replay_deletions(MyApp.Search.Guides, entries)` before indexing. Compare originals, metadata, and tenant boundaries against the expected state. Reindex in bounded batches, drain pending work, and rebuild embeddings only after approval.
4. Verify authorized hits, deleted misses, cross-account isolation, and unavailable retired citations. Compare coverage and evaluation scores against the expected corpus. Record elapsed recovery time and dispose of the drill database and dump under your backup policy.

In a local PostgreSQL 17 drill, the packaged release restored four synthetic originals across two accounts. Replaying one deletion twice removed one original on the first pass and none on the second, while the same ID stayed searchable in the other account. Restoring through keyword verification took 2.3 seconds on a pre-migrated database, excluding backup creation and embedding work. Measure recovery time again with your own corpus and retention policy.

## Remove tracking before excluding Search

Before excluding Search, pause writers, drain outstanding work, and resolve failures. Drop product tracking triggers and functions in a reviewed migration while the search tables still exist. Verify that no writers depend on those functions, preserve collection originals and any protected recovery history, then exclude the app and resume writes.
