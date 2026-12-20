defmodule GoodBase.Search.Metrics do
  @moduledoc "Search measurements. Emit only counts, durations and configured identifiers."
  import Telemetry.Metrics

  @doc "Installs event capture and metric definitions at startup."
  def register do
    GoodBase.DebugLog.register(
      capture:
        for(
          kind <- [:index, :retry, :query, :embedding, :coverage, :status, :storage],
          do: [:goodbase, :search, kind, :stop]
        )
    )

    GoodBaseWeb.Telemetry.register_metrics(__MODULE__)
  end

  @doc "Metrics for GoodBase reporters."
  def metrics do
    [
      summary("goodbase.search.query.stop.duration", unit: {:native, :millisecond}),
      sum("goodbase.search.query.stop.failures"),
      last_value("goodbase.search.storage.stop.bytes"),
      summary("goodbase.search.index.stop.duration",
        tags: [:resource],
        unit: {:native, :millisecond}
      ),
      sum("goodbase.search.index.stop.failures", tags: [:resource]),
      sum("goodbase.search.retry.stop.retries", tags: [:resource]),
      summary("goodbase.search.embedding.stop.duration",
        unit: {:native, :millisecond},
        tags: [:model_id, :kind]
      ),
      sum("goodbase.search.embedding.stop.tokens", tags: [:model_id]),
      sum("goodbase.search.embedding.stop.inputs", tags: [:model_id]),
      sum("goodbase.search.embedding.stop.failures", tags: [:model_id]),
      last_value("goodbase.search.coverage.stop.embedded", tags: [:model_id]),
      last_value("goodbase.search.coverage.stop.total", tags: [:model_id]),
      last_value("goodbase.search.status.stop.active_bytes", tags: [:resource]),
      last_value("goodbase.search.status.stop.pending_seconds", tags: [:resource]),
      last_value("goodbase.search.status.stop.coverage", tags: [:resource])
    ]
  end

  @doc "Times a search or publication without capturing inputs or results."
  def measure(kind, metadata, fun) do
    started = System.monotonic_time()
    result = fun.()
    failures = if result == :failed or match?({:error, _}, result), do: 1, else: 0

    :telemetry.execute(
      [:goodbase, :search, kind, :stop],
      %{duration: System.monotonic_time() - started, failures: failures},
      metadata
    )

    result
  end

  @doc "Records the number of exhausted identities explicitly retried."
  def retry(key, count),
    do:
      :telemetry.execute([:goodbase, :search, :retry, :stop], %{retries: count}, %{resource: key})

  @doc "Reports operator snapshots of queue age, coverage and storage."
  def status(key, stats, coverage, account) do
    measurements = %{
      pending_seconds: stats.pending_seconds || 0,
      active_bytes: stats.active_bytes
    }

    measurements = if coverage, do: Map.put(measurements, :coverage, coverage), else: measurements

    :telemetry.execute([:goodbase, :search, :status, :stop], measurements, %{
      resource: key,
      account_id: account
    })
  end
end
