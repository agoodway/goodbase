# Search operations

Run `bin/goodbase rpc` against a running release. It uses the node's loaded configuration, repo and workers. Restrict release shell access to trusted operators. The examples use `MyApp.Search.Articles` with the registered key `articles`.

```sh
bin/goodbase rpc 'IO.inspect(GoodBase.Search.Maintenance.check())'
bin/goodbase rpc 'IO.inspect(GoodBase.Search.Operations.status(), limit: :infinity)'
bin/goodbase rpc 'IO.inspect(GoodBase.Search.Maintenance.reconcile(MyApp.Search.Articles, batch_size: 100))'
bin/goodbase rpc 'IO.inspect(GoodBase.Search.Maintenance.retry(MyApp.Search.Articles, batch_size: 100))'
bin/goodbase rpc 'IO.inspect(GoodBase.Search.Maintenance.reindex(MyApp.Search.Articles, batch_size: 100, max_batches: 1))'
```

## Check the installation before requesting work

1. Apply the core, search and product source migrations before installing the generated tracking triggers. Generate and review product migrations in a development checkout only. Use the existing `GoodBase.Release.migrate/0` deployment step. A keyword deployment needs no vector extension. For embeddings, install compatible vector storage and repo types before enabling a provider.
2. Run `check`. Fix missing tables, fields, extensions, tracking or incompatible dimensions before backfill. The compiler rejects unsupported resource declarations. Recommended indexes and worker warnings appear separately. Startup never installs DDL.
3. Read `Operations.status/0` or open **System → Search** at `/admin/search`. Refresh reads the database without contacting providers. The superadmin page confirms one batch of up to 100 per action, across all accounts. Disable the page with `config :goodbase_web, :extra_browser_routers, search: false` and `config :goodbase_web, :admin_nav, system: [items: [search: false]]`. Enable GoodBase Audit delivery to retain operator records. The page records the user, and release calls use the system actor.

`Maintenance.status(Articles, account_id: uuid)` limits identity counts to an account. Backfill and dependency enumeration are resource-wide. Generations are per identity. Their maxima can agree while other rows are behind. Check pending age, expired leases, oldest due work and last publication. The drain reclaims expired work independently of reconciliation. Manual targets hold requests until `GoodBase.Search.Indexing.process(Articles)` runs. Coverage counts ready documents among known live identities. Run reconciliation to discover sources with no identity. A disabled provider differs from an enabled model whose embedded count stops advancing.

In a checkout, use `mix goodbase.search.check`, `status`, `reconcile`, `retry` or `reindex` with the same prefix. Omitting the key processes every registered target. `status` accepts `--account-id UUID`. For a non-sensitive example use `mix goodbase.search.explain articles acme --user UUID --account SLUG`, or call `GoodBase.Search.Indexed.explain(scope, Articles, term)` with a live authorized scope in the release. It returns the matching fields, weights, ranking function and planner-selected indexes. Shell history can retain command arguments. Never pass private questions in commands.

## Resume the right checkpoint

Apply the standard Search migrations `20261213144931_checkpoint_scheduled_search` and `20261213144932_index_scheduled_search_documents` before deploying the new drain. Vector installations also need `20261213144933_date_search_embedding_changes` and `20261213144934_index_search_embedding_retention` after the earlier vector migrations. Review and copy the optional migrations from `priv/vector_migrations` into the product migrations before packaging.

Run `bin/goodbase eval 'GoodBase.Release.migrate()'` on one node before starting the new nodes. Both indexes build concurrently outside the migration lock. If a build stops early, check `pg_index.indisvalid` and drop any invalid index from that build before retrying. Roll back in reverse order.

The dashboard shows how many sources a scan requested. A saved checkpoint resumes with **Reindex**, even after a restart. **Scan complete** ends that scan. Check ready documents and pending work separately before declaring publication complete. Release status includes the cursor, which can contain an account ID and an external source ID. Keep it out of tickets and logs.

Scheduled reconciliation has its own checkpoint. `Maintenance.status(MyApp.Search.Articles).scheduled` reports `phase`, `cursor`, `stop_at`, `requested` and `finished_at`. It returns `nil` for unscheduled targets and before the first sweep. The drain advances each registered scheduled target by one page per tick. After a sweep finishes, `:scheduled_interval` in `GoodBase.Search.Indexing` controls the wait in milliseconds (default 3,600,000). To advance one page manually, use the following command. Reindex does not advance this sweep.

```sh
bin/goodbase rpc 'IO.inspect(GoodBase.Search.Maintenance.scheduled(MyApp.Search.Articles, batch_size: 100))'
```

## Pick the smallest repair

| Symptom | Action |
| --- | --- |
| Changed permissions, display path or icon | Check a live authorized read. No backfill. |
| Missing sources, orphaned identities or outdated definitions | Run `reconcile` for that resource. Repeat while `batch_full` is true. Recheck after concurrent writes settle because locked rows can be skipped. |
| Exhausted attempts | Fix the cause, then run `retry` once. It resets a bounded batch of failures. Reconciliation reports failures without resetting their budgets. |
| Changed weights, extraction or chunking | Bump the index version for callback changes. Reconcile a changed definition or run `reindex --batch-size 100 --max-batches 1` for a source scan. Repeat to resume. `--restart` discards the checkpoint. A finished scan starts over on the next invocation. Unchanged hashes keep the active version. |
| Model or dimensions changed | Stage a compatible model, then backfill embeddings independently. |

The `goodbase.search` metrics cover query and index times, failures, retries, embedding usage, queue age and coverage. Status snapshots report storage including retained versions, passages and indexes, excluding originals. Do not log raw questions, provider credentials or the unsanitized SQL plan.

## Replace a model without changing keyword search

Use `GoodBase.Search.Operations.model/3` through RPC. The equivalent checkout tasks are `mix goodbase.search.stage B`, `reembed B --limit 32`, `activate B --evaluated --rollback-seconds 86400` and `rollback A --limit 32`, each with the same prefix.

1. Call `Operations.model(:stage, "B")`, then repeat `Operations.model(:reembed, "B", limit: 32)`. Leave A serving. Verify compatible dimensions, complete coverage after live edits and deletes, and evaluation on a fixed corpus.
2. After approval, call `Operations.model(:activate, "B", evaluated: true, rollback_seconds: 86400)`. Choose a rollback window that covers the product's recovery needs. Record the previous model and protection deadline.
3. To revert, repeat `Operations.model(:rollback, "A", limit: 32)` until A is active. If a provider fails, restore access and resume catch-up. Keep keyword search available. Never force a switch past incomplete coverage or bypass the checkpoint fence.

If activation or rollback returns `:checkpoint_changed`, a write to an eligible source or dependency overlapped verification. Let indexing catch up, check coverage and retry the operation. To abandon recovery, run `Operations.model(:cancel, "A")` or `mix goodbase.search.cancel A`. B keeps serving. Cancellation works without A's provider and preserves the original deadline. After that deadline, you cannot restart a cancelled recovery.

PgFlow retries provider outages without charging individual chunks. If those retries run out, resume with `reembed`. When the provider accepts a fixed probe but rejects a batch, Search splits the batch to isolate a bad input. After three isolated failures, the chunk counts as `failed` for that model. Other chunks can proceed, but the model cannot take over with missing coverage. Fix the input or provider, call `GoodBase.Search.Vectors.Batch.retry_failed("A")` to reset exhausted chunks for A, then resume `reembed` or `rollback`. The dashboard's document retry action does not reset embedding failures.

The dashboard shows the UTC rollback deadline for a retired or recovering model. Start rollback before that deadline. An ongoing recovery stays protected past it. After switching back, check the active model's original protection deadline too. Cleanup can remain blocked even after the newly retired model's window closes. Coverage counts eligible current chunks, so writes can change the denominator. Full coverage alone does not confirm a switch. Refresh and check which model is active.

Run an [application-owned evaluation](evaluation.md) before approval. Keep the corpus and authorized scope fixed. A staged model does not serve queries, so use an isolated installation where B is active. Get approval to send this corpus to the provider and incur any fees before running the command. The default guide suite uses keyword search, so select semantic retrieval explicitly.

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

Compare the report with the same cases on A. Require full coverage, no fallback and acceptable retrieval quality and latency before approving B. Repeat with `:hybrid` if that is how the product will serve queries.

Search uses exact vector distance ranking over authorized chunks without IVFFlat or HNSW indexes, because global approximate indexes drop exact neighbors and let denied rows consume candidate slots under account-scoped filters. To benchmark exact vs. approximate scans on a fresh disposable database with pgvector available locally, run from `app/`:

```sh
export MIX_TEST_PARTITION=_vector_bench MIX_ENV=test GOODBASE_APPS=all
mix ecto.create
mix ecto.migrate
(cd apps/goodbase_search && mix ecto.migrate --migrations-path priv/vector_migrations)
SEARCH_VECTOR_TEST=1 SEARCH_VECTOR_BENCH=1 mix test apps/goodbase_search/test/vector_benchmark_test.exs
```

## Retention requires an explicit policy

Automatic pruning is off. The product database operator owns retention, legal holds, backup expiry, deletion replay and the [isolated restore drill](README.md#collections). Deleting a collection source removes its original. Publication detaches retired derived text, which can remain in storage until cleanup. Do not use this as an erasure guarantee. Resolve citations by the exact authorized version and passage. Return unavailable when absent, never substitute current text.

After reviewing those obligations, configure `:goodbase_search, :retention` with positive `seconds` and an explicit `protected_versions` list of integer version IDs. An empty list means the operator confirmed no additional holds. Missing policy or unknown rollback protection blocks pruning. Keep holds consistent across nodes.

```sh
bin/goodbase rpc 'IO.inspect(GoodBase.Search.Operations.prune(MyApp.Search.Articles))'
bin/goodbase rpc 'IO.inspect(GoodBase.Search.Operations.prune(MyApp.Search.Articles, delete: true))'
```

The checkout equivalent is `mix goodbase.search.prune articles [--delete]`. Review the IDs, passage count and estimated row bytes first. Deletion checks again under the lifecycle lock and locks eligible identities. Concurrent work can change the set. Both version creation and the last change to the identity's active version must predate the cutoff. An unchanged sweep does not restart the retention period. Active, leased, pending and protected versions stay. Rollback protection blocks cleanup through the window or ongoing recovery. Repeat in bounded batches. PostgreSQL may reuse space without shrinking files.

To preview expired retired embeddings and old change journal rows instead of versions, use `Operations.prune(MyApp.Search.Articles, vectors: true)` or `mix goodbase.search.prune articles --vectors`. Confirm the running release supports vector cleanup and the preview targets vectors before adding `delete: true` or `--delete`. Older releases can ignore an unknown option and prune versions instead.

## Restore originals before serving reads

1. Record the snapshot boundary, expected account and source IDs, backup expiry and start time. Stop ingestion and keep the restore database isolated from readers, providers and production workers. Migrate a fresh database with the same release. For a collection-only drill, dump `search_collection_originals` with `pg_dump -Fc --data-only -t public.search_collection_originals` and load it with `pg_restore --exit-on-error --data-only` against the fresh database. Preserve the rest of the product database and identity history separately. Never replace a live index with this drill database.
2. On the surviving source, call `GoodBase.Search.Maintenance.deleted_since(MyApp.Search.Guides, backup_time)` with the UTC snapshot boundary. Transfer the `{account_id, id}` entries securely. If tombstones could be lost, use an independent deletion log. Replay later writes and deletions in commit order, including moves and recreations. Stop if the history has gaps.
3. On the isolated release, call `GoodBase.Search.Maintenance.replay_deletions(MyApp.Search.Guides, entries)` before indexing. Compare originals, metadata and tenant boundaries with the expected state. Reindex in bounded batches, drain pending work and rebuild embeddings only after approval.
4. Verify authorized hits, deleted misses, cross-account isolation and unavailable retired citations. Compare coverage and evaluation with the expected corpus. Record elapsed recovery time and dispose of the drill database and dump under the backup policy.

In the local PostgreSQL 17 drill, the packaged release restored four synthetic originals across two accounts. Replaying one deletion twice removed one original on the first pass and none on the second. The same ID stayed searchable in the other account. Restore through keyword verification took 2.3 seconds on a pre-migrated database, excluding backup creation and embedding work. Measure again with your own corpus and retention policy.

## Remove tracking before excluding Search

Before excluding Search, pause writers, drain outstanding work and resolve failures. Remove product tracking triggers and functions with a reviewed migration while the search tables still exist. Verify no writers depend on those functions, preserve originals and any protected recovery history, then exclude the app and resume writes.
