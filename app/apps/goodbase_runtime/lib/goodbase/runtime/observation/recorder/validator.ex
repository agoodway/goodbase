defmodule GoodBase.Runtime.Observation.Recorder.Validator do
  @moduledoc "Closed observation.v1 response schemas, reusing the original event label registry."

  import GoodBase.Runtime.Contract.Fields, only: [list?: 3, object?: 2, count?: 1]
  alias GoodBase.Runtime.Observation.Recorder.{Params, Service}
  alias GoodBase.Runtime.Observation.Schema
  alias GoodBase.Runtime.Observation.Views.Ingress

  @families ~w(http lv domain job db async render equality)
  @reasons ~w(ingress_busy oversize projection context_lost mapping_lost handler_down pending_ingress
    root_start_missing open_span parent_missing reconciliation_incomplete enqueue_unknown source_disabled prehistory_unknown)
  @limitations ~w(matched_dispatch_only callback_only registered_domain_only wrapped_jobs_only finite_horizon in_flight_producers)

  @doc "Checks response fields and session consistency, using registered labels for views and events."
  @spec valid?(term(), term()) :: boolean()
  def valid?("observe.status", data) do
    object?(data, %{
      "schema" => &(&1 == "observation.v1"),
      "epoch" => &Schema.id?(&1, "ep_"),
      "anchor_utc" => &utc?/1,
      "enabled" => &families?/1,
      "oldest_seq" => &optional_seq?/1,
      "latest_seq" => &seq?/1,
      "oldest_us" => &optional_time?/1,
      "losses" => &list?(&1, 126, fn g -> gap?(g) end),
      "intervals" => &intervals?/1,
      "limits" =>
        &counts?(
          &1,
          ~w(records bytes age_us ingress event_bytes active sessions bindings page examined response_bytes controls)
        ),
      "occupancy" =>
        &counts?(
          &1,
          ~w(records bytes ingress sessions active bindings staged_bindings rejected_bindings)
        )
    })
  end

  def valid?(op, data)
      when op in ~w(observe.start observe.stop observe.get observe.events observe.recent) do
    common = %{
      "schema" => &(&1 == "observation.v1"),
      "epoch" => &Schema.id?(&1, "ep_"),
      "bounds" => &bounds?/1,
      "coverage" => &coverage?/1,
      "missing" => &missing?/1
    }

    fields = if op == "observe.recent", do: %{"since_ms" => &(&1 in 1..300_000)}, else: session()
    schema = Map.merge(common, fields)

    schema =
      if op in ~w(observe.events observe.recent), do: Map.merge(schema, page()), else: schema

    object?(data, schema) and consistent?(data)
  end

  def valid?(_, _), do: false

  defp session do
    %{
      "observation_id" => &Params.id?/1,
      "state" => &(&1 in ~w(open draining sealed)),
      "selector" => &selector?/1,
      "match" => &(&1 in ~w(window armed claimed target_lost no_match)),
      "root_id" => &(is_nil(&1) or Schema.id?(&1, "root_")),
      "root_event_id" => &(is_nil(&1) or Schema.id?(&1, "ev_")),
      "revision" => &(is_nil(&1) or Schema.id?(&1, "rev_")),
      "expires_us" => &count?/1,
      "grace_ms" => &(&1 in 0..5000)
    }
  end

  defp consistent?(%{"observation_id" => id, "epoch" => "ep_" <> epoch} = d) do
    claimed = d["match"] == "claimed"

    String.starts_with?(id, "obs_" <> epoch <> "_") and
      d["selector"]["mode"] == "window" == (d["match"] == "window") and
      claimed == is_binary(d["root_id"]) and claimed == is_binary(d["root_event_id"]) and
      d["state"] == "sealed" == is_binary(d["revision"])
  end

  defp consistent?(_), do: true

  defp selector?(%{"mode" => "window"} = s), do: map_size(s) == 1

  defp selector?(%{"mode" => "next_event", "view_id" => id, "view" => view, "event" => event} = s)
       when map_size(s) == 4 do
    with {:ok, service} <- Service.current() do
      Schema.id?(id, "lv_") and Ingress.approved?(service.labels, view, event)
    else
      _ -> false
    end
  end

  defp selector?(_), do: false

  defp page do
    %{
      "events" => &events?/1,
      "examined" => &(&1 in 0..2000),
      "snapshot" => &Params.token?/1,
      "next_cursor" => &(is_nil(&1) or Params.token?(&1))
    }
  end

  defp events?([]), do: true

  defp events?(events) do
    case Service.current() do
      {:ok, service} -> list?(events, 200, &event?(&1, service.labels))
      _ -> false
    end
  end

  defp event?(%{"kind" => kind, "seq" => seq, "late" => late} = e, labels)
       when kind != "beam.call" and is_boolean(late) and map_size(e) <= 22 do
    seq != "0" and seq?(seq) and Schema.valid?(Map.drop(e, ~w(seq late)), labels)
  end

  defp event?(_, _), do: false

  defp coverage?(c) do
    object?(c, %{
      "state" => &(&1 in ~w(pending partial unknown covered)),
      "policy" => &(&1 == "local-v1"),
      "trace" => &(&1 in ~w(clear active unknown)),
      "enabled" => &families?/1,
      "disabled" => &families?/1,
      "limitations" => &list?(&1, 6, fn x -> x in @limitations end),
      "gaps" => &list?(&1, 200, fn g -> gap?(g) end)
    })
  end

  defp gap?(%{"interval_us" => interval} = gap),
    do: interval?(interval) and gap?(Map.delete(gap, "interval_us"))

  defp gap?(
         %{
           "family" => family,
           "reason" => reason,
           "scope" => scope,
           "impact" => impact,
           "count" => n
         } = gap
       ) do
    map_size(gap) == 5 and family in ["all" | @families] and reason in @reasons and
      scope in ~w(node cut root) and impact in ~w(known possible unknown) and
      (is_nil(n) or n in 0..9_223_372_036_854_775_807)
  end

  defp gap?(_), do: false

  defp intervals?(m) when map_size(m) <= 8,
    do: Enum.all?(m, fn {k, v} -> k in @families and interval?(v) end)

  defp intervals?(_), do: false
  defp interval?([a, b]), do: count?(a) and count?(b) and a <= b
  defp interval?(_), do: false
  defp families?(l), do: list?(l, 8, &(&1 in @families))
  defp counts?(m, keys), do: object?(m, Map.new(keys, &{&1, fn n -> count?(n) end}))

  defp bounds?(b) do
    object?(b, %{
      "open_us" => &count?/1,
      "close_us" => &optional_time?/1,
      "seal_us" => &optional_time?/1,
      "after_seq" => &seq?/1,
      "stop_seq" => &optional_seq?/1,
      "through_seq" => &seq?/1
    })
  end

  defp missing?(nil), do: true
  defp missing?([a, b]), do: seq?(a) and seq?(b)
  defp missing?(_), do: false
  defp optional_time?(n), do: is_nil(n) or count?(n)
  defp optional_seq?(n), do: is_nil(n) or seq?(n)

  defp seq?(n),
    do:
      is_binary(n) and byte_size(n) in 1..19 and Regex.match?(~r/\A(?:0|[1-9][0-9]*)\z/, n) and
        String.to_integer(n) <= 9_223_372_036_854_775_807

  defp utc?(v) when is_binary(v) and byte_size(v) == 27 do
    case DateTime.from_iso8601(v) do
      {:ok, dt, 0} -> DateTime.to_iso8601(dt) == v
      _ -> false
    end
  end

  defp utc?(_), do: false
end
