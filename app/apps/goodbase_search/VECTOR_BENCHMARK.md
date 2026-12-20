# Exact vector search on 20,000 chunks

Keep exact ranking and the existing indexes. Sharing the authorized chunk set between coverage and Torus reduced median hybrid latency from 321 to 201 ms for the larger account. Both approximate indexes missed exact neighbors even before account filters.

## Latency includes coverage

PostgreSQL 17.12, pgvector 0.8.0, one local client. Each document has one short chunk and a deterministic 384-dimensional vector. Every 101st document matches `needle`. The two accounts own 19,900 and 100 documents. Both request ten results with a cosine distance cutoff of 1.0.

| Eligible chunks | Strategy | Master `02282655` p50 / p95 (ms) | Shared query p50 / p95 (ms) |
| ---: | --- | ---: | ---: |
| 19,900 | semantic | 227.8 / 248.7 | 163.6 / 172.2 |
| 19,900 | hybrid | 320.6 / 347.9 | 200.8 / 221.7 |
| 100 | semantic | 9.6 / 10.3 | 3.7 / 11.0 |
| 100 | hybrid | 11.6 / 13.7 | 3.7 / 11.1 |

Each pair comes from 20 warm calls to `Vectors.retrieve/5`, including the local query provider. The test compares semantic IDs in order with a separate exact SQL query and checks repeated results and coverage. The small account's semantic p95 rose by 0.7 ms. These short runs measure one workload, not a latency guarantee.

`EXPLAIN (ANALYZE, BUFFERS, TIMING OFF)` showed repeated document and version joins in the original Torus query, in addition to a separate coverage query. The new plan builds `eligible_chunks` once. It scans documents for the large account and uses `search_documents_identity` for the small one. Both use `search_embeddings_chunk` and sort exact distances before assigning ranks. For the large account, 10,062 vectors passed the cutoff. The combined hybrid statement took 194 ms and hit 298,922 shared buffers. The original ranking statement alone took 149 ms and excluded coverage. Compare whole calls above, not those two statements in isolation.

`Batch.run/2` filled 20,000 chunks in 40 batches of 500 at 828 chunks/s in the shared-query run and 869 chunks/s on master. The batch code did not change. This measures selection, local SHAKE256 vector generation, validation and writes inside the sandbox transaction. It excludes job scheduling, commit time and model inference.

## Approximate scans lost results

The benchmark also ran 20 different unfiltered top-ten queries against the same vectors. It built one partial cosine index at a time on `embedding::vector(384)` for the benchmark model. PostgreSQL chose a sequential scan and top-N sort without an index and an ordered index scan for each alternative.

| Plan | Mean per query (ms) | Exact neighbors recovered |
| --- | ---: | ---: |
| Exact | 14.44 | 200/200 |
| IVFFlat, default settings | 0.50 | 8/200 |
| HNSW, default settings | 1.56 | 54/200 |

These numbers isolate distance lookup. They exclude permissions, coverage and fusion. Random vectors do not predict recall for a trained model. Reranking a candidate list cannot recover omitted rows, and filtering a global list would let denied rows consume slots. Neither index belongs in the migration.

## Repeat on a fresh disposable database

From `app/`, with pgvector available locally, run the benchmark by itself. It holds the model lifecycle lock and builds temporary test indexes inside a transaction. Use a new partition for each comparison so rolled-back rows do not affect later scans. To compare master, run the same test file with only `vectors/ranking.ex` restored to `02282655`.

```sh
export MIX_TEST_PARTITION=_vector_bench MIX_ENV=test GOODBASE_APPS=all
mix ecto.create
mix ecto.migrate
(cd apps/goodbase_search && mix ecto.migrate --migrations-path priv/vector_migrations)
SEARCH_VECTOR_TEST=1 SEARCH_VECTOR_BENCH=1 mix test apps/goodbase_search/test/vector_benchmark_test.exs
```
