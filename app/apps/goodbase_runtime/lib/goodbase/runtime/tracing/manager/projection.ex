defmodule GoodBase.Runtime.Tracing.Manager.Projection do
  @moduledoc false
  alias GoodBase.Runtime.Tracing.Manager.{Correlation, Selector, Writer}

  @clean [:requested, :deadline, :observation_closed]
  @limits [:event_limit, :byte_limit, :rate_limit, :mailbox_pressure, :sink_backpressure]

  @doc "Adds selected function labels to the plan and reports a gap for missing source locations."
  @spec plan(map()) :: map()
  def plan(header), do: decorate(header, [])

  @doc "Returns current trace status and committed counts with coverage and cleanup still pending."
  @spec live(map()) :: map()
  def live(run) do
    run.record.header
    |> Map.merge(timing(run, run.armed))
    |> Map.merge(%{
      "state" => run.state,
      "coverage" => "pending",
      "counts" => counts(run, nil, nil),
      "reason" => nil,
      "cleanup" => "pending",
      "cutoff_mono_us" => nil,
      "disarmed_mono_us" => nil,
      "stopped_at" => nil,
      "last_verified_mono_us" => nil,
      "peak_mailbox" => nil
    })
    |> decorate([])
  end

  defp timing(run, armed) do
    us = Writer.offset(run.lease, armed)

    %{
      "trace_id" => run.lease.trace_id,
      "armed_mono_us" => us,
      "armed_at" => utc(run.lease, us),
      "deadline_mono_us" => Writer.offset(run.lease, run.deadline)
    }
  end

  defp utc(_, nil), do: nil

  defp utc(lease, us) do
    lease.anchor_utc |> DateTime.add(us, :microsecond) |> DateTime.to_iso8601()
  end

  @doc "Builds the sink’s final summary and flags unknown loss when accepted and committed counts differ."
  @spec terminal(map(), map()) :: map()
  def terminal(run, result) do
    counts = counts(run, result.accepted, result.unknown_loss)
    reason = result.reason
    state = if result.armed && reason in (@clean ++ @limits), do: :stopped, else: :failed
    cutoff = Writer.offset(run.lease, result.cutoff)
    disarmed = Writer.offset(run.lease, result.disarmed)

    summary =
      Map.merge(timing(run, result.armed), %{
        "state" => Atom.to_string(state),
        "reason" => Atom.to_string(reason),
        "coverage" => coverage(result, counts),
        "cleanup" => Atom.to_string(result.cleanup),
        "counts" => counts,
        "cutoff_mono_us" => cutoff,
        "disarmed_mono_us" => disarmed,
        "last_verified_mono_us" => Writer.offset(run.lease, result.last_verified),
        "stopped_at" => utc(run.lease, disarmed),
        "peak_mailbox" => result.peak_mailbox
      })

    %{
      state: state,
      cutoff_us: cutoff,
      disarmed_us: disarmed,
      unknown_tail: counts["unknown_loss"],
      summary: Jason.encode!(summary)
    }
  end

  defp coverage(%{armed: nil}, _), do: "unavailable"

  defp coverage(%{reason: reason}, %{"unknown_loss" => false}) when reason in @clean,
    do: "complete_in_scope"

  defp coverage(_, _), do: "partial"

  defp counts(run, accepted, loss) do
    by_id =
      run.record.defs
      |> Enum.with_index(1)
      |> Map.new(fn {d, i} ->
        {d.public["id"], :atomics.get(run.writer.counts, i)}
      end)

    committed = Enum.sum(Map.values(by_id))

    %{
      "accepted" => accepted,
      "committed" => committed,
      "by_definition" => by_id,
      "evicted" => nil,
      "known_dropped" => 0,
      "unknown_loss" => loss || accepted != committed
    }
  end

  @doc "Verifies the stored header and returns trace status, adding an ordered event page for `trace.read`."
  @spec read(map(), map(), map(), map(), {binary(), map()}, map()) ::
          {:ok, map()} | {:error, atom()}
  def read(config, cut, record, live, {op, params}, ctx) do
    query = %{limit: Map.get(params, "limit", 1), cursor: params["cursor"]}
    h = record.header

    with {:ok, page} <- config.sink.read(cut, h["observation_id"], record.id, query),
         true <- Jason.decode!(page.header) == h,
         {:ok, data} <- summary(page.terminal, live, record) do
      defs = definitions(config.index, record.defs, data["reason"])
      data = decorate(%{data | "definitions" => defs}, capture_gaps(data))
      {:ok, page(data, op, page, ctx)}
    else
      false -> {:error, :not_found}
      {:error, {:history_evicted, _}} -> {:error, :history_evicted}
      error -> error
    end
  end

  defp definitions(_, defs, "code_changed"),
    do: Enum.map(defs, &Map.put(&1.public, "source", nil))

  defp definitions(index, defs, _), do: Selector.refresh(index, defs)

  defp summary(nil, nil, _), do: {:error, :observation_sink_unavailable}
  defp summary(nil, data, _), do: {:ok, data}

  defp summary(%{state: :interrupted}, _, record) do
    {:ok,
     Map.merge(record.header, %{
       "trace_id" => record.id,
       "state" => "failed",
       "coverage" => "unavailable",
       "reason" => "owner_down",
       "cleanup" => "cleanup_unconfirmed",
       "armed_at" => nil,
       "armed_mono_us" => nil,
       "deadline_mono_us" => nil,
       "cutoff_mono_us" => nil,
       "disarmed_mono_us" => nil,
       "last_verified_mono_us" => nil,
       "stopped_at" => nil,
       "peak_mailbox" => nil,
       "counts" => %{
         "accepted" => nil,
         "committed" => nil,
         "by_definition" => nil,
         "unknown_loss" => true,
         "evicted" => nil,
         "known_dropped" => nil
       }
     })}
  end

  defp summary(%{summary: binary}, _, record) do
    %{"trace_id" => id} = terminal = Jason.decode!(binary)
    if id == record.id, do: {:ok, Map.merge(record.header, terminal)}, else: {:error, :not_found}
  end

  defp capture_gaps(%{"coverage" => coverage}) when coverage in ["pending", "complete_in_scope"],
    do: []

  defp capture_gaps(data),
    do: [gap("capture", data["reason"], data["last_verified_mono_us"], data["cutoff_mono_us"])]

  defp decorate(data, gaps) do
    defs = data["definitions"]

    gaps =
      if Enum.any?(defs, &is_nil(&1["source"])),
        do: [gap("source", "source_unavailable") | gaps],
        else: gaps

    Map.merge(data, %{"gaps" => gaps, "mfas" => Enum.map(defs, & &1["mfa"])})
  end

  defp gap(dimension, reason, first \\ nil, last \\ nil),
    do: %{
      "dimension" => dimension,
      "reason" => reason,
      "first_mono_us" => first,
      "last_mono_us" => last
    }

  defp page(data, "trace.read", page, ctx) do
    interval = if page.events != [], do: Correlation.interval(ctx, data)

    events =
      Enum.map(page.events, &event(&1, data, interval))
      |> Enum.sort_by(&{&1["mono_us"], &1["trace_seq"]})

    gaps =
      if Enum.all?(events, & &1["overlap_span_id"]),
        do: data["gaps"],
        else: [gap("correlation", "correlation_unavailable") | data["gaps"]]

    Map.merge(data, %{"events" => events, "next_cursor" => page.next_cursor, "gaps" => gaps})
  end

  defp page(data, _, _, _), do: data

  defp event(%{"attrs" => attrs} = row, data, interval) do
    true = attrs["trace_id"] == data["trace_id"] and attrs["process_id"] == data["process_id"]

    true =
      Enum.any?(
        data["definitions"],
        &(&1["id"] == attrs["definition_id"] and &1["mfa"] == attrs["mfa"])
      )

    row
    |> Map.take(~w(event_id seq kind phase mono_us at evidence))
    |> Map.merge(Map.take(attrs, ~w(trace_seq definition_id)))
    |> Map.put("overlap_span_id", Correlation.overlap(interval, row["mono_us"]))
  end
end
