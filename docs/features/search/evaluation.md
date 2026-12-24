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

## Reproduce the provider comparison offline

`test/provider_comparison_test.exs` runs the synthetic [handbook-v1](../../../app/apps/goodbase_search/test/support/evaluation/handbook.ex) fixture across keyword, semantic, and hybrid strategies. The deterministic `word-buckets-v1` provider checks integration only and has no learned semantics; do not use it to choose a model.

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

## Regression evaluation tests

Run `mix test test/evaluation_test.exs test/membership_test.exs test/restore_test.exs` from `app/apps/goodbase_search` against a disposable test database. The membership and recovery tests commit writes outside the sandbox. Treat the built-in `guides-v1` fixture as a regression check, not a production threshold.

## Track article tags before serving strict reads

For a plain Ecto `many_to_many :tags, Tag, join_through: "article_tags"`, declare `field :tag, source: [:tags, :name]` after the title and `depends_on(:tags)` inside `index`. The generator infers `:name`. Declare extra callback inputs with `depends_on(:tags, fields: [:description])` and preload the association if no field path loads it. Only index tag values every reader of the article may see.

1. Install the Search migrations and the application's tables. Index the join in both directions, for example `(article_id, tag_id)` and `(tag_id, article_id)`.
2. Generate and review the product migration with `mix goodbase.search.gen.migration --path apps/my_app/priv/repo/migrations articles`. Check both join keys, watched tag columns and the source trigger. Apply it, run `mix goodbase.search.check`, then `mix goodbase.search.reindex articles`. Drain all batches before enabling strict reads over a previously untracked corpus. Stop old workers first so they cannot publish versions without membership epochs.
3. A join write invalidates the old and new article memberships. A tag write invalidates its shared epoch. Strict reads check both before enumeration. The drain walks the reverse join in primary-key order. A publisher locks all captured epochs, including previously absent ones, through the pointer change. Never truncate tracked tables or disable triggers during live writes. For filtered joins, custom ordering, prefixes or alternate keys, use `track :explicit` and refresh every affected article in the write transaction. Before excluding Search, remove product triggers with a reviewed migration while writes are paused, drain pending work, then stop workers.
