# Evaluate retrieval before changing the index

Keep cases in your application. Run them with the same authorized reader, frozen corpus, judgments, scoring unit, candidate limit and K. Use `denied` to check a known access boundary independently of the application's live scope query. A denied source anywhere in the returned candidates fails the run, even below K.

```elixir
defmodule MyApp.GuideEvaluation do
  def suite do
    {MyApp.Fixtures.guide_reader_scope!(),
     [resource: MyApp.Search.Guides, corpus_version: "guides-v1", scope_version: "reader-v1",
      unit: :source, k: 5, candidate_limit: 30,
      cases: [
        %{query: "INV1042", expected: ["invoice"], denied: ["staff-only"]},
        %{query: "Can I get my money back?", expected: ["refunds"]},
        %{query: "parental leave", expected: []}
      ]]}
  end
end
```

Register `config :goodbase_search, :evaluations, %{"guides" => MyApp.GuideEvaluation}`. Run `mix goodbase.search.evaluate guides` from `app/` and save the JSON report. In a release, call `{scope, opts} = MyApp.GuideEvaluation.suite()` then `GoodBase.Search.Evaluation.run(scope, opts)`. Keep scope labels and version strings free of personal data. The report identifies cases by their one-based position.

Omit `strategy` for the original keyword list. To compare rendered contexts, explicitly set `strategy` to `:keyword`, `:hybrid` or `:semantic` for every run. These runs require the public context API. Record the deployed `model` and `cutoff` as suite metadata. They do not select or change the serving model. Approve sending this specific corpus of questions before setting `approve_external: true` for a non-keyword run.

Context tokens are estimates against `max_tokens` (default 4,000). Provider usage counts query embedding events on the calling process only. Search estimates input tokens by dividing each input's byte length by four and rounding up. These counts include failed attempts and cannot tell you what the provider billed. Keep failed and degraded runs separate from comparisons. Check each case's actual strategy, warnings and coverage.

Use distinct string source IDs or set `unit: :passage` and judge public versioned passage IDs. Legacy keyword passage judgments use `{source_id, version, position}`. Rejudge passages after a version change. The evaluator takes the first K distinct IDs from at most `candidate_limit` returned passages (maximum 30). Missing slots lower precision. Negative cases contribute only to the empty-result rate and false positives. Errors never count as successful abstentions. A metric with no applicable cases is `nil`.

## Local MiniLM found two more answers than keyword

On [handbook-v1](test/support/evaluation/handbook.ex), semantic and hybrid both retrieved the refund timing and teammate invitation guides that keyword missed. Both still missed the package tracking and cancellation questions. Hybrid ranked both invoice IDs first. Semantic put INV1043 second but ranked the archive answer first where hybrid put it second. All three returned material for the unsupported dental insurance question. This sample gives no overall quality advantage to hybrid over semantic.

| Strategy | Recall@5 | Precision@5 | MRR@5 | Positive misses | Empty negatives | Mean ms | Mean context used |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Keyword | .714 | .171 | .571 | 4/14 | 2/3 | 1.01 | 2.38% |
| Semantic, MiniLM | .857 | .200 | .821 | 2/14 | 2/3 | 11.41 | 0.81% |
| Hybrid, MiniLM | .857 | .200 | .821 | 2/14 | 2/3 | 12.20 | 2.53% |

The [comparison](test/provider_comparison_test.exs) indexes 16 synthetic support articles and a high-scoring article in another account. The same `reader-v1` scope runs 14 positive judgments (two with multiple answers) and three negatives through `Evaluation.run/2` and `Search.retrieve/3`. Each strategy gets up to 30 passages, a 4,000 estimated token context and five distinct sources. The 24-token windows overlap by eight tokens in the refund guide. Every vector response covered 17/17 visible passages. No run fell back, failed or returned the denied article.

Each vector strategy made 17 local query calls (96 estimated input tokens). Keyword made none. The provider fee was $0, excluding compute. Setup separately embeds 18 passages in one batch and sends one activation probe per provider. The test activates only inside the SQL sandbox because retrieval uses the active model. Never attest to a production cutover on this fixture alone.

These are single sequential passes on base `02282655`, four Xeon vCPUs at 2.60 GHz, PostgreSQL 17.12 and pgvector 0.8.0. Latency includes local inference and context packing, excludes scoring and setup, and depends on warm caches. `mean_context_utilization` averages successful contexts including empty ones. Legacy lists have no context budget. MiniLM uses 384 dimensions, masked mean pooling, L2 normalization and cosine distance below 0.65. Rejudge on product traffic before choosing a cutoff or latency target.

### The deterministic provider checks integration only

`word-buckets-v1` hashes word counts into 384 buckets with cosine distance below 0.8. It has no learned semantics. On the same cases the keyword, semantic and hybrid paths scored .714/.500/.643 recall, .171/.129/.157 precision and .571/.452/.571 MRR respectively. They averaged 5.08/4.84/4.36 ms and used 2.38/1.08/2.43% of the context budget. Both vector paths returned two false positives. Coverage, calls and fees matched the local run. Do not use these numbers to choose a model.

### Reproduce the comparison without sending text off host

From `app/`, follow the [vector test setup](README.md) through the vector migrations on a fresh disposable partition. Keep `MIX_ENV=test`, `GOODBASE_APPS=all` and that `MIX_TEST_PARTITION` exported. The first command needs no weights or Python. The second run adds offline inference. The optional downloads fetch packages and model files only. The Python helper verifies both SHA-256 digests before loading them.

```sh
export SEARCH_VECTOR_TEST=1 SEARCH_EVALUATION_REPORT=1
mix test apps/goodbase_search/test/provider_comparison_test.exs --seed 0

export SEARCH_MINILM_DIR="$(mktemp -d)"
uv venv --python 3.13 "$SEARCH_MINILM_DIR/venv"
. "$SEARCH_MINILM_DIR/venv/bin/activate"
uv pip install onnxruntime==1.32.0 tokenizers==0.23.3 numpy==2.5.5
base=https://huggingface.co/Xenova/all-MiniLM-L6-v2/resolve/751bff37182d3f1213fa05d7196b954e230abad9
curl -fLsS "$base/tokenizer.json" -o "$SEARCH_MINILM_DIR/tokenizer.json"
curl -fLsS "$base/onnx/model.onnx" -o "$SEARCH_MINILM_DIR/model.onnx"
mix test apps/goodbase_search/test/provider_comparison_test.exs --seed 0
```

Save the six JSON objects from the second run, one per provider and strategy. The keyword report labels the active configuration for comparison but ignores its cutoff. The separate `real_provider_test.exs` smoke test sends synthetic text to OpenAI. Obtain approval for that data and spend before supplying `OPENAI_API_KEY` and enabling `SEARCH_REAL_PROVIDER_TEST=1`. The local comparison never needs either. Unknown provider fees stay `nil` in application reports.

## The keyword baseline misses the paraphrase

Run `mix test test/evaluation_test.exs test/membership_test.exs test/restore_test.exs` from `app/apps/goodbase_search` against a disposable test database. The membership and recovery tests commit writes outside the sandbox. The `guides-v1` fixture has three visible guides, two overlapping refund passages and a higher-scoring guide in another account. At K = 5, the identifier ranked first, the paraphrase missed, and one of two refund judgments ranked second. Mean recall and MRR were 0.50, precision was 0.1333, and the irrelevant question returned no hits (1/1). No provider calls ran. Treat these results as a regression fixture, not a production threshold.

## Track article tags before serving strict reads

For a plain Ecto `many_to_many :tags, Tag, join_through: "article_tags"`, declare `field :tag, source: [:tags, :name]` after the title and `depends_on(:tags)` inside `index`. The generator infers `:name`. Declare extra callback inputs with `depends_on(:tags, fields: [:description])` and preload the association if no field path loads it. Only index tag values every reader of the article may see.

1. Install the Search migrations and the application's tables. Index the join in both directions, for example `(article_id, tag_id)` and `(tag_id, article_id)`.
2. Generate and review the product migration with `mix goodbase.search.gen.migration --path apps/my_app/priv/repo/migrations articles`. Check both join keys, watched tag columns and the source trigger. Apply it, run `mix goodbase.search.check`, then `mix goodbase.search.reindex articles`. Drain all batches before enabling strict reads over a previously untracked corpus. Stop old workers first so they cannot publish versions without membership epochs.
3. A join write invalidates the old and new article memberships. A tag write invalidates its shared epoch. Strict reads check both before enumeration. The drain walks the reverse join in primary-key order. A publisher locks all captured epochs, including previously absent ones, through the pointer change. Never truncate tracked tables or disable triggers during live writes. For filtered joins, custom ordering, prefixes or alternate keys, use `track :explicit` and refresh every affected article in the write transaction. Before excluding Search, remove product triggers with a reviewed migration while writes are paused, drain pending work, then stop workers.

On a four-vCPU Intel Xeon 2.60 GHz orb with 7.8 GiB RAM and PostgreSQL 17.12, requesting 400 one-passage articles took 22 ms. Four simultaneous drains published 100 each in 557 ms total. The default retry cap was five. The SQL trigger path has no debounce. Median keyword retrieval over 21 calls took 4.24, 4.20 and 4.41 ms at limits 1, 8 and 30. The API rejected 31. With 100,001 links, median tag update time over 51 commits was 0.47 ms for one article and 0.39 ms for 100,000. The two indexes used 6,340,608 bytes. PostgreSQL used an index-only scan for the single-member reverse lookup. These timings exclude background enumeration after the rename.

The drills cover a killed backfill, edits and deletions across restart, worker exits before and after publication, expired document and fanout claims without notifications, rollback of a join edit and isolated restoration with deletion replay. Repeat restore with the database operator's backup, deletion log, retention window and recovery clock. Vector outage, cutover, rollback and protected pruning require the integrated vector lifecycle. Test operator access and packaged release commands separately.
