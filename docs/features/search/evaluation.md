# Evaluate retrieval before changing the index

Keep evaluation cases in your application. Run them with the same authorized reader, frozen corpus, judgments, scoring unit, candidate limit, and K. Use `denied` to verify a known access boundary independently of the application's live scope query. A denied source anywhere in the returned candidates fails the run, even when it ranks below K.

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

Register the suite with `config :goodbase_search, :evaluations, %{"guides" => MyApp.GuideEvaluation}`. Run `mix goodbase.search.evaluate guides` from `app/` and save the JSON report. In a running release, call `{scope, opts} = MyApp.GuideEvaluation.suite()` and then `GoodBase.Search.Evaluation.run(scope, opts)`. Keep scope labels and version strings free of personal data. The report identifies each case by its one-based position.

Omit `strategy` to evaluate the original keyword list. To compare rendered contexts, pass `strategy` as `:keyword`, `:hybrid`, or `:semantic` on every run so the evaluator uses the public context API. Record the deployed `model` and `cutoff` as suite metadata; they do not select or change the serving model. Obtain approval to send the suite's questions externally before setting `approve_external: true` on a non-keyword run.

Context tokens are estimated against `max_tokens`, which defaults to 4,000. Provider usage counts query embedding events on the calling process only. Search estimates input tokens by dividing each input's byte length by four and rounding up. Those counts include failed attempts and do not reflect provider billing. Keep failed and degraded runs out of comparisons, and check each case's actual strategy, warnings, and coverage.

Use distinct string source IDs, or set `unit: :passage` and judge public versioned passage IDs. Legacy keyword passage judgments use `{source_id, version, position}`. Rejudge passages after a version change. The evaluator takes the first K distinct IDs from at most `candidate_limit` returned passages, up to 30. Missing slots lower precision. Negative cases contribute only to the empty-result rate and false positives. Errors never count as successful abstentions. Any metric with no applicable cases reports `nil`.

## Reproduce the provider comparison offline

`apps/goodbase_search/test/provider_comparison_test.exs` runs the synthetic [handbook-v1](../../../app/apps/goodbase_search/test/support/evaluation/handbook.ex) fixture across keyword, semantic, and hybrid strategies. The deterministic `word-buckets-v1` provider checks integration only and has no learned semantics, so do not use it to choose a model.

From `app/`, follow the [vector test setup](README.md) through the vector migrations on a fresh disposable partition. Keep `MIX_ENV=test`, `GOODBASE_APPS=all`, and that `MIX_TEST_PARTITION` exported. The first test run needs no model weights or Python. The second run adds offline inference. The optional downloads fetch Python packages and model files only, and the Python helper verifies both SHA-256 digests before loading them.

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

Save the six JSON objects from the second run, one for each provider and strategy pair. The keyword report records the active configuration label for comparison while ignoring its cutoff. The separate `apps/goodbase_search/test/real_provider_test.exs` smoke test sends synthetic text to OpenAI. Obtain approval for that data and spend before setting `OPENAI_API_KEY` and `SEARCH_REAL_PROVIDER_TEST=1`. The local comparison needs neither. Unknown provider fees stay `nil` in application reports.

## Regression evaluation tests

Run `mix test test/evaluation_test.exs test/membership_test.exs test/restore_test.exs` from `app/apps/goodbase_search` against a disposable test database. The membership and recovery tests commit writes outside the sandbox. Treat the built-in `guides-v1` fixture as a regression check rather than a production quality threshold.

## Track article tags before serving strict reads

For a plain Ecto `many_to_many :tags, Tag, join_through: "article_tags"`, declare `field :tag, source: [:tags, :name]` after the title and `depends_on(:tags)` inside `index`. The generator infers `:name`. Declare extra callback inputs with `depends_on(:tags, fields: [:description])`, and preload the association if no field path loads it. Index only tag values that every reader of the article may see.

1. Install the Search migrations and your application's tables. Index the join table in both directions, for example `(article_id, tag_id)` and `(tag_id, article_id)`.
2. Generate and review the product migration with `mix goodbase.search.gen.migration --path apps/my_app/priv/repo/migrations articles`. Check both join keys, watched tag columns, and the source trigger. Apply the migration, run `mix goodbase.search.check`, and run `mix goodbase.search.reindex articles`. Drain all batches before enabling strict reads over a previously untracked corpus. Stop old workers first so they cannot publish versions without membership epochs.
3. A join write invalidates the old and new article memberships, and a tag write invalidates its shared epoch. Strict reads check both before enumeration. The drain walks the reverse join in primary-key order. A publisher locks all captured epochs, including previously absent ones, through the pointer change. Never truncate tracked tables or disable triggers during live writes. For filtered joins, custom ordering, prefixes, or alternate keys, use `track :explicit` and refresh every affected article inside the write transaction. Before excluding Search, remove product triggers in a reviewed migration while writes are paused, drain pending work, and stop workers.
