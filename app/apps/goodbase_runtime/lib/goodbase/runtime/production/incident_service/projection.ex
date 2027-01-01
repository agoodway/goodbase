defmodule GoodBase.Runtime.Production.IncidentService.Projection do
  @moduledoc """
  Closed counts-only PRODCLI projection of persisted v1 evidence. Internal
  operation detail is validated, then left out of every incident reply. Only
  example/1 returns it.
  """

  alias GoodBase.Runtime.Production.{Fields, OperationDetail}
  alias GoodBase.Runtime.Production.IncidentService.Links

  @stored ~w(coverage db duration_us events revision threshold_us)

  @gaps ~w(startup eviction sampling attribution_loss collector_overflow node_loss clock_uncertainty source_absent incomplete_scan missing_timing missing_prehistory missing_follow_on event_limit)
  @sources ~w(complete partial unavailable unverified)
  @audit ~w(startup eviction sampling attribution_loss collector_overflow node_loss clock_uncertainty source_absent event_limit expired dropped)a

  @doc "Return the stored cut and live attachment state with the verified detail ID."
  @spec detail(struct(), module() | nil, DateTime.t()) :: map()
  def detail(row, links, now) do
    data = evidence(row, Links.statuses(links, [row]), true)
    reply(data, coverage(row, data), now, nil, %{incident_id: row.id})
  end

  @doc "Validate the whole stored cut, then return its operation example and stored gap codes."
  @spec example(struct()) :: {map(), [binary()]}
  def example(row) do
    data = evidence(row, %{row.id => :off}, true)
    gaps = Enum.map(coverage(row, data)["gaps"], & &1["code"])

    example =
      data
      |> Map.take(~w(incident_id release_id action duration_us))
      |> Map.put("operation", row.evidence["operation"])

    {example, gaps}
  end

  @doc "Wrap selected operation examples with the search's own known gaps."
  @spec examples(map(), [binary()], DateTime.t(), binary() | nil) :: map()
  def examples(data, codes, as_of, next) do
    gaps = Enum.map(codes, &marker(&1, nil, nil))
    reply(data, %{page_coverage(gaps) | "requested" => data["requested"]}, as_of, next, %{})
  end

  @doc "Return sealed summaries without event samples or occurrence identifiers from stale links."
  @spec page([struct()], module() | nil, DateTime.t(), binary() | nil, boolean(), map()) :: map()
  def page(rows, links, as_of, next, expired, suppression) do
    statuses = Links.statuses(links, rows)
    items = Enum.map(rows, &evidence(&1, statuses, false))
    gaps = attachment_gap(items, if(expired, do: [marker("expired", nil, nil)], else: []))

    data = %{
      "incidents" => items,
      "observations" => nil,
      "runtime_id" => nil,
      "suppression" => suppression
    }

    reply(data, page_coverage(gaps), as_of, next, %{})
  end

  defp coverage(row, data) do
    stored = row.evidence["coverage"]
    gaps = Enum.map(stored["gaps"], &gap(&1, stored["omitted"]))
    gaps = attachment_gap([data], gaps)

    %{
      "scope" => "production_incident",
      "complete" => stored["complete"] and gaps == [],
      "truncated" => boolean(stored["truncated"]),
      "requested" => interval(stored["requested"]),
      "observed" => interval(stored["observed"]),
      "intervals" => nil,
      "sources" => sources(stored["sources"]),
      "gaps" => gaps
    }
  end

  defp page_coverage(gaps) do
    %{
      "scope" => "production_incident",
      "complete" => gaps == [],
      "truncated" => false,
      "requested" => nil,
      "observed" => nil,
      "intervals" => nil,
      "sources" => nil,
      "gaps" => gaps
    }
  end

  defp reply(data, coverage, at, next, ids) do
    codes =
      Enum.map(coverage["gaps"], fn gap ->
        Enum.find(@audit, :incomplete, &(Atom.to_string(&1) == gap["code"]))
      end)

    %{
      data: data,
      coverage: coverage,
      as_of: DateTime.to_iso8601(at),
      next_cursor: next,
      omitted: ~w(sql params assigns),
      summary: Map.put(ids, :gap_codes, Enum.uniq(codes))
    }
  end

  defp evidence(row, statuses, detail?) do
    stored = row.evidence
    check(stored?(row.projection, stored))
    "ep_" <> epoch = id(row.epoch, "ep_")
    duration = number(stored["duration_us"])

    %{
      "incident_id" => id(row.id, "inc_"),
      "observation_id" => id(row.observation_id, "obs_" <> epoch <> "_"),
      "epoch" => row.epoch,
      "rule_id" => label(row.rule_id),
      "action" => label(row.action || "other"),
      "runtime_id" => id(row.runtime_id, "ri_"),
      "release_id" => label(row.release_id),
      "revision" => id(stored["revision"], "rev_"),
      "policy_version" => number(row.generation),
      "trigger_event_id" => id(row.trigger_event_id, "ev_"),
      "triggered_at" => DateTime.to_iso8601(row.triggered_at),
      "sealed_at" => DateTime.to_iso8601(row.sealed_at),
      "expires_at" => DateTime.to_iso8601(row.expires_at),
      "started_at" =>
        if(duration,
          do: DateTime.to_iso8601(DateTime.add(row.triggered_at, -duration, :microsecond))
        ),
      "ended_at" => DateTime.to_iso8601(row.triggered_at),
      "threshold_us" => number(stored["threshold_us"]),
      "duration_us" => duration,
      "db" => db(stored["db"]),
      "events" => if(detail?, do: events(row)),
      "attachment" => attachment(Map.fetch!(statuses, row.id))
    }
  end

  defp stored?("prod-v1", stored), do: not is_map_key(stored, "operation")

  defp stored?("prod-operation-v1", stored) do
    {detail, base} = Map.pop(stored, "operation", :lost)

    Enum.sort(Map.keys(base)) == @stored and
      (detail == :lost or OperationDetail.valid?(detail, stored["duration_us"]))
  end

  defp stored?(_, _), do: false

  defp db(db) do
    %{
      "observed_queries" => number(db["observed_queries"]),
      "query_samples" => number(db["timed_queries"]),
      "total_samples" => nil,
      "queue_samples" => nil,
      "decode_samples" => nil,
      "query_time_us" => number(db["query_time_us"]),
      "total_time_us" => nil,
      "decode_time_us" => nil,
      "queue_time_us" => nil,
      "top_shape" => nil,
      "top_count" => nil
    }
  end

  defp events(row) do
    events = row.evidence["events"]
    check(is_list(events) and length(events) in 1..100)
    {data, _} = Enum.map_reduce(events, 0, &event/2)
    check(Enum.uniq_by(data, & &1["event_id"]) == data)

    check(
      Enum.any?(
        data,
        &(&1["event_id"] == row.trigger_event_id and &1["phase"] in ["stop", "exception"])
      )
    )

    data
  end

  defp event(e, last) do
    check(
      {e["kind"], e["phase"]} in [
        {"db.query", "point"},
        {"lv.event", "start"},
        {"lv.event", "stop"},
        {"lv.event", "exception"}
      ]
    )

    seq = String.to_integer(e["seq"])
    check(seq > last and seq <= 9_223_372_036_854_775_807 and Integer.to_string(seq) == e["seq"])

    {%{
       "event_id" => id(e["event_id"], "ev_"),
       "seq" => e["seq"],
       "kind" => e["kind"],
       "phase" => e["phase"],
       "at" => utc(e["at"]),
       "shape" => nil,
       "duration_us" => number(e["duration_us"])
     }, seq}
  end

  defp attachment({:linked, id}), do: %{"state" => "linked", "occurrence_id" => id}
  defp attachment(state), do: %{"state" => Atom.to_string(state), "occurrence_id" => nil}

  defp attachment_gap(items, gaps) do
    if Enum.any?(items, &(&1["attachment"]["state"] in ~w(unavailable failed removed unmatched))) do
      [marker("attachment_unavailable", "attachment", nil) | gaps]
    else
      gaps
    end
  end

  defp gap("event_limit", n), do: marker("event_limit", "detail", number(n))
  defp gap(code, _) when code in @gaps, do: marker(code, nil, nil)
  defp marker(code, source, n), do: %{"code" => code, "source" => source, "omitted" => n}

  defp sources(%{"db" => db, "liveview" => lv, "trace" => "disabled"})
       when db in @sources and lv in @sources,
       do: %{"db" => db, "liveview" => lv, "trace" => "disabled"}

  defp interval([a, b]), do: [utc(a), utc(b)]

  defp utc(value) do
    {:ok, at, 0} = DateTime.from_iso8601(value)
    DateTime.to_iso8601(at)
  end

  defp number(nil), do: nil
  defp number(n) when n in 0..9_007_199_254_740_991, do: n
  defp number(_), do: throw(:incompatible_version)
  defp boolean(value) when is_boolean(value), do: value

  defp label(value) do
    check(Fields.label?(value))
    value
  end

  defp id(value, prefix) do
    check(Fields.id?(value, prefix))
    value
  end

  defp check(true), do: :ok
  defp check(false), do: throw(:incompatible_version)
end
