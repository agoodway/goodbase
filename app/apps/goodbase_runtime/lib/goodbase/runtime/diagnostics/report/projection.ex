defmodule GoodBase.Runtime.Diagnostics.Report.Projection do
  @moduledoc false

  alias GoodBase.Runtime.Diagnostics.{Enrichment, Reducer}
  alias GoodBase.Runtime.Diagnostics.Report.{Coverage, Index, Limits, Terminal}
  alias GoodBase.Runtime.Observation.Emitter

  @doc "Build a report from a pinned snapshot using the trusted recorder or standalone options."
  def build(%{revision: %{cut: %{coverage: %{policy: policy}}}}, _, _, _)
      when policy != "local-v1",
      do: {:error, :unsupported_version}

  def build(snapshot, params, anchor, opts) do
    if opts[:standalone] do
      project(snapshot, params, anchor, opts, Reducer)
    else
      capture = Emitter.enrichment(snapshot.revision.cut.epoch, opts)
      opts = Keyword.put(opts, :equality, is_function(capture.fingerprint, 2))
      project(snapshot, params, anchor, opts, Enrichment)
    end
  end

  defp project(snapshot, params, anchor, opts, reducer) do
    revision = snapshot.revision
    opts = Keyword.put(opts, :scan_limit, snapshot.scan_limit)

    with {:ok, body, unassigned, issues} <- analyze(snapshot, params["focus"], opts, reducer) do
      coverage = Coverage.build(snapshot, body, unassigned, issues, opts[:equality])

      revision
      |> header(anchor, opts[:build_id])
      |> Map.merge(body)
      |> Map.put("coverage", coverage)
      |> Limits.fit(params["limit"])
    end
  end

  defp header(%{cut: cut, id: revision}, anchor, build_id) do
    %{
      "schema" => "diagnostics.v1",
      "rules" => "local-v1",
      "runtime_id" => cut.runtime_id,
      "epoch" => cut.epoch,
      "build_id" => build_id,
      "observation_id" => cut.observation_id,
      "revision" => revision,
      "watermark" => Integer.to_string(cut.bounds.through_seq),
      "window" => %{
        "from" => utc(anchor, cut.bounds.open_us),
        "to" => utc(anchor, cut.bounds.seal_us)
      }
    }
  end

  defp utc(anchor, offset) do
    anchor |> DateTime.add(offset, :microsecond) |> DateTime.to_iso8601()
  end

  defp analyze(snapshot, nil, opts, reducer),
    do: Index.build(snapshot, opts, reducer == Enrichment)

  defp analyze(snapshot, id, opts, reducer) do
    case root_start(snapshot.rows, id) do
      nil ->
        Terminal.build(snapshot, id, opts)

      start ->
        with {:ok, result} <- reducer.reduce(snapshot.revision, snapshot.rows, start, opts) do
          {:ok, Map.delete(result, "coverage"), result["coverage"]["unattributed_queries"],
           Map.get(result["coverage"], "location_gaps", [])}
        end
    end
  end

  defp root_start(rows, id) do
    root =
      Enum.find_value(rows, fn %{payload: e} ->
        if e["phase"] != "point" and id in [e["event_id"], e["root_id"]], do: e["root_id"]
      end)

    Enum.find_value(rows, fn %{payload: e} ->
      if root && e["root_id"] == root && e["evidence"] == "root" && e["phase"] == "start",
        do: e["event_id"]
    end)
  end
end
