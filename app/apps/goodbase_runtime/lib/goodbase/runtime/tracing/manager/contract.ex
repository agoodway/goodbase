defmodule GoodBase.Runtime.Tracing.Manager.Contract do
  @moduledoc false

  alias GoodBase.Runtime.Contract.Fields
  alias GoodBase.Runtime.Observation.Schema
  alias GoodBase.Runtime.Tracing.Manager.{Request, Writer}

  @reasons ~w(requested deadline observation_closed event_limit byte_limit rate_limit mailbox_pressure
    sink_backpressure target_exit target_gone code_changed collector_down writer_down owner_down
    protocol_error drain_timeout recorder_reset cleanup_unconfirmed tracer_conflict unsupported_otp invalid_selector)

  @doc "Checks the operation’s response schema and consistency across definitions, counts and lifecycle state."
  @spec valid?(term(), term()) :: boolean()
  def valid?(op, data) when op in ~w(trace.plan trace.start trace.status trace.stop trace.read) do
    Fields.object?(data, Map.merge(header(), extra(op))) and consistent?(data) and
      valid_overlaps?(data)
  end

  def valid?(_, _), do: false

  defp header do
    %{
      "schema" => &(&1 == "beam_trace.v1"),
      "capture" => &(&1 == "call_arity"),
      "redaction" => &(&1 == "metadata_only"),
      "backend" => &(&1 == "otp_session"),
      "observation_id" => &Request.observation?/1,
      "epoch" => &Schema.id?(&1, "ep_"),
      "runtime_id" => &Fields.id?(:runtime, &1),
      "view_id" => &(is_nil(&1) or Schema.id?(&1, "lv_")),
      "process_id" => &Fields.id?(:process, &1),
      "duration_ms" => &(&1 in 100..15_000),
      "event_bytes" => &(&1 === 1024),
      "max_bytes" => &(&1 === 262_144),
      "effective_max_events" => &(&1 in 1..256),
      "max_events" => &(&1 in 1..500),
      "excluded" => &excluded?/1,
      "definitions" => &Fields.list?(&1, 16, fn d -> definition?(d) end),
      "mfas" => &Fields.list?(&1, 16, fn m -> Request.mfa?(m) end),
      "gaps" => &Fields.list?(&1, 4, fn g -> gap?(g) end)
    }
  end

  defp extra("trace.plan"), do: %{"request_id" => &is_nil/1}

  defp extra("trace.read"),
    do:
      Map.merge(status(), %{
        "events" => &Fields.list?(&1, 100, fn e -> event?(e) end),
        "next_cursor" => &Request.cursor?/1
      })

  defp extra(_), do: status()

  defp status do
    %{
      "trace_id" => &Schema.id?(&1, "tr_"),
      "request_id" => &Request.key?/1,
      "state" => &(&1 in ~w(starting active stopping stopped failed)),
      "cleanup" => &(&1 in ~w(pending confirmed cleanup_unconfirmed)),
      "reason" => &(is_nil(&1) or &1 in @reasons),
      "armed_at" => &optional_time?/1,
      "armed_mono_us" => &optional_count?/1,
      "deadline_mono_us" => &optional_count?/1,
      "cutoff_mono_us" => &optional_count?/1,
      "disarmed_mono_us" => &optional_count?/1,
      "last_verified_mono_us" => &optional_count?/1,
      "peak_mailbox" => &optional_count?/1,
      "stopped_at" => &optional_time?/1,
      "counts" => &counts?/1,
      "coverage" => &(&1 in ~w(pending complete_in_scope partial unavailable))
    }
  end

  defp consistent?(data) do
    defs = data["definitions"]
    ids = Enum.map(defs, & &1["id"])
    labels = data["mfas"]

    data["effective_max_events"] == min(data["max_events"], Writer.capacity()) and defs != [] and
      labels == Enum.map(defs, & &1["mfa"]) and
      labels == Enum.sort(Enum.uniq(labels)) and ids == Enum.map(1..length(ids), &"d#{&1}") and
      String.starts_with?(data["observation_id"], "obs_" <> binary_part(data["epoch"], 3, 32)) and
      Enum.all?(Map.get(data, "events", []), &(&1["definition_id"] in ids)) and
      counters?(data, ids) and lifecycle?(data)
  end

  defp valid_overlaps?(data) do
    (is_binary(data["view_id"]) and data["coverage"] == "complete_in_scope") or
      Enum.all?(Map.get(data, "events", []), &is_nil(&1["overlap_span_id"]))
  end

  defp counters?(%{"counts" => %{"by_definition" => nil} = counts}, _),
    do: is_nil(counts["committed"]) and counts["unknown_loss"]

  defp counters?(%{"counts" => counts} = data, ids) do
    by_id = counts["by_definition"]

    Enum.all?(ids, &Map.has_key?(by_id, &1)) and map_size(by_id) == length(ids) and
      counts["committed"] == Enum.sum(Map.values(by_id)) and
      counts["committed"] <= data["effective_max_events"]
  end

  defp counters?(_, _), do: true

  defp lifecycle?(%{"state" => state} = data) when state in ~w(starting active stopping),
    do: data["coverage"] == "pending" and data["cleanup"] == "pending" and is_nil(data["reason"])

  defp lifecycle?(%{"coverage" => "complete_in_scope"} = data) do
    data["state"] == "stopped" and data["cleanup"] == "confirmed" and
      data["reason"] in ~w(deadline requested observation_closed) and
      not data["counts"]["unknown_loss"] and
      data["counts"]["accepted"] == data["counts"]["committed"]
  end

  defp lifecycle?(%{"state" => _} = data),
    do:
      data["coverage"] in ~w(partial unavailable) and data["cleanup"] != "pending" and
        data["reason"] != nil

  defp lifecycle?(_), do: true

  defp excluded?(counts) when is_map(counts) and map_size(counts) <= 5 do
    Enum.all?(counts, fn {k, v} ->
      k in ~w(native macro compiler unsupported generated) and Fields.count?(v)
    end)
  end

  defp excluded?(_), do: false

  defp definition?(d),
    do:
      Fields.object?(d, %{
        "id" => &definition_id?/1,
        "mfa" => &Request.mfa?/1,
        "code_id" => &Schema.id?(&1, "code_"),
        "source" => &source?/1
      })

  defp definition_id?(id),
    do: is_binary(id) and byte_size(id) in 2..3 and Regex.match?(~r/\Ad([1-9]|1[0-6])\z/, id)

  defp source?(nil), do: true

  defp source?(d),
    do:
      Fields.object?(d, %{
        "kind" => &(&1 in ~w(definition compiled_definition)),
        "line" => &(&1 in 1..2_147_483_647),
        "workspace" => &(&1 in ~w(verified workspace_unverified)),
        "path" => &path?/1
      })

  defp path?(p),
    do:
      is_binary(p) and byte_size(p) <= 256 and not String.contains?(p, "..") and
        Regex.match?(~r{\Aapp/apps/[a-zA-Z0-9_]+/lib/[a-zA-Z0-9_./-]+\.ex\z}, p)

  defp counts?(c),
    do:
      Fields.object?(c, %{
        "accepted" => &amount?/1,
        "committed" => &amount?/1,
        "known_dropped" => &amount?/1,
        "evicted" => &amount?/1,
        "unknown_loss" => &is_boolean/1,
        "by_definition" => &by_definition?/1
      })

  defp amount?(value), do: is_nil(value) or value in 0..500
  defp by_definition?(nil), do: true

  defp by_definition?(m) when is_map(m) and map_size(m) in 1..16,
    do: Enum.all?(m, fn {k, v} -> definition_id?(k) and v in 0..500 end)

  defp by_definition?(_), do: false

  defp gap?(g),
    do:
      Fields.object?(g, %{
        "dimension" => &(&1 in ~w(capture retention source correlation)),
        "reason" =>
          &(&1 in ["source_unavailable", "correlation_unavailable", "history_evicted" | @reasons]),
        "first_mono_us" => &optional_count?/1,
        "last_mono_us" => &optional_count?/1
      })

  defp event?(e),
    do:
      Fields.object?(e, %{
        "event_id" => &Schema.id?(&1, "ev_"),
        "seq" => &decimal?/1,
        "kind" => &(&1 == "beam.call"),
        "phase" => &(&1 == "point"),
        "evidence" => &(&1 == "unlinked"),
        "overlap_span_id" => &(is_nil(&1) or Schema.id?(&1, "sp_")),
        "trace_seq" => &(&1 in 1..500),
        "definition_id" => &definition_id?/1,
        "mono_us" => &Fields.count?/1,
        "at" => &time?/1
      })

  defp decimal?(v),
    do: is_binary(v) and byte_size(v) in 1..19 and Regex.match?(~r/\A[1-9][0-9]*\z/, v)

  defp optional_count?(v), do: is_nil(v) or Fields.count?(v)
  defp optional_time?(v), do: is_nil(v) or time?(v)

  defp time?(v) when is_binary(v) and byte_size(v) == 27 do
    case DateTime.from_iso8601(v) do
      {:ok, dt, 0} -> DateTime.to_iso8601(dt) == v
      _ -> false
    end
  end

  defp time?(_), do: false
end
