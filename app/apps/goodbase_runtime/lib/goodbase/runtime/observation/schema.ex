defmodule GoodBase.Runtime.Observation.Schema do
  @moduledoc """
  Closed local-v1 projection. Labels come from trusted boot registrations keyed
  by {kind, attribute}, never from captured metadata. Event names are registered
  per view or component under {kind, "event", module}. The projector replaces
  unknown labels with "other" or omits them and flags redaction before validation.
  """

  @type labels :: %{
          optional({binary(), binary()} | {binary(), binary(), binary()}) => MapSet.t(binary())
        }

  @max 9_223_372_036_854_775_807
  @max_decimal Integer.to_string(@max)
  @common %{
    "event_id" => {:id, "ev_"},
    "span_id" => {:id, "sp_"},
    "emitter_id" => {:id, "em_"},
    "emitter_seq" => :decimal,
    "at" => :utc,
    "mono_us" => :uint,
    "evidence" => ~w(root scoped enqueue_run propagated unlinked)
  }
  @optional %{
    "duration_us" => :uint,
    "view_id" => {:id, "lv_"},
    "run_id" => {:id, "run_"},
    "root_id" => {:id, "root_"},
    "parent_span_id" => {:id, "sp_"},
    "flags" => :flags
  }
  @flags ~w(redacted label_oversize context_lost enqueue_unknown timing_missing equality_unavailable source_stale)
  @lv %{"view" => :label, "component" => :label, "connected" => :boolean}
  @event Map.put(@lv, "event", :label)
  @result ~w(ok error unknown)
  @schemas %{
    "http.request" => %{
      "method" => ~w(GET HEAD POST PUT PATCH DELETE OPTIONS CONNECT TRACE other),
      "route" => :label,
      "status" => 100..599
    },
    "lv.mount" => @lv,
    "lv.params" => @lv,
    "lv.event" => @event,
    "lv.component_event" => @event,
    "lv.render" => Map.merge(@lv, %{"force" => :boolean, "changed" => :boolean}),
    "lv.component_update" => @lv,
    "db.query" => %{
      "repo" => :label,
      "operation" =>
        ~w(SELECT INSERT UPDATE DELETE BEGIN COMMIT ROLLBACK SAVEPOINT RELEASE other),
      "result" => @result,
      "queue_us" => :uint,
      "query_us" => :uint,
      "decode_us" => :uint,
      "idle_us" => :uint
    },
    "domain.event" => %{"name" => :label, "action" => :label, "count" => :uint},
    "job.enqueue" => %{"job" => :label, "result" => @result},
    "job.perform" => %{"job" => :label, "task_index" => :uint, "attempt" => :uint},
    "job.signal" => %{"signal" => ~w(start stop exception), "task_index" => :uint},
    "async.work" => %{},
    "beam.call" => %{
      "trace_id" => {:id, "tr_"},
      "process_id" => {:id, "pr_"},
      "trace_seq" => 1..500,
      "definition_id" => :definition,
      "mfa" => :label
    }
  }
  @points ~w(db.query domain.event job.enqueue job.signal beam.call)
  @typed Map.merge(@common, @optional)
  @fields Map.keys(@typed) ++ ~w(kind phase attrs)

  @doc "Checks an unstamped projection. Commit sequence and read annotations are forbidden."
  @spec valid?(term(), labels()) :: boolean()
  def valid?(%{"kind" => kind, "phase" => phase, "attrs" => attrs} = event, labels)
      when is_map(labels) and map_size(event) <= length(@fields) and map_size(attrs) <= 12 do
    with {:ok, schema} <- Map.fetch(@schemas, kind),
         true <- phase?(kind, phase),
         true <- fields?(event),
         true <- links?(event),
         true <- required?(kind, attrs) do
      attributes?(schema, kind, attrs, labels)
    else
      _ -> false
    end
  end

  def valid?(_, _), do: false

  @doc "Checks the fixed-width lowercase grammar for a single 128-bit handle."
  @spec id?(term(), binary()) :: boolean()
  def id?(id, prefix) when is_binary(id) and byte_size(id) == byte_size(prefix) + 32 do
    case id do
      <<^prefix::binary, hex::binary>> -> hex?(hex)
      _ -> false
    end
  end

  def id?(_, _), do: false

  defp hex?(<<c, rest::binary>>) when c in ?0..?9 or c in ?a..?f, do: hex?(rest)
  defp hex?(rest), do: rest == <<>>

  defp attributes?(schema, kind, attrs, labels) do
    Enum.all?(attrs, fn {key, value} ->
      case Map.get(schema, key) do
        :label -> approved?(labels, kind, attrs, key, value)
        type -> scalar?(type, value)
      end
    end)
  end

  defp fields?(event) do
    common?(event) and Enum.all?(Map.to_list(event), &field?/1) and
      (event["phase"] != "start" or not Map.has_key?(event, "duration_us"))
  end

  defp common?(%{
         "event_id" => _,
         "span_id" => _,
         "emitter_id" => _,
         "emitter_seq" => _,
         "at" => _,
         "mono_us" => _,
         "evidence" => _
       }),
       do: true

  defp common?(_), do: false

  defp field?({key, _}) when key in ["kind", "phase", "attrs"], do: true

  defp field?({key, value}) do
    case @typed do
      %{^key => type} -> scalar?(type, value)
      _ -> false
    end
  end

  defp phase?(kind, phase) when kind in @points, do: phase == "point"
  defp phase?(_, phase), do: phase in ~w(start stop exception)

  defp links?(%{"kind" => "beam.call"} = event)
       when is_map_key(event, "run_id") or is_map_key(event, "duration_us"), do: false

  defp links?(%{"evidence" => "unlinked"} = event),
    do: not Map.has_key?(event, "root_id") and not Map.has_key?(event, "parent_span_id")

  defp links?(%{"kind" => kind}) when kind in ["beam.call", "job.signal"], do: false

  defp links?(%{"kind" => kind, "evidence" => "root", "root_id" => _} = event),
    do: kind not in @points and not Map.has_key?(event, "parent_span_id")

  defp links?(%{"root_id" => _, "parent_span_id" => parent, "span_id" => span} = event)
       when parent != span, do: child?(event)

  defp links?(_), do: false

  defp child?(%{"evidence" => "enqueue_run", "kind" => "job.perform", "run_id" => _}), do: true
  defp child?(%{"evidence" => "propagated", "kind" => "async.work"}), do: true

  defp child?(%{"evidence" => "scoped", "kind" => kind}),
    do: kind not in ["async.work", "job.perform"]

  defp child?(_), do: false

  defp required?("beam.call", attrs), do: map_size(attrs) == 5

  defp required?(kind, attrs) when kind in ["db.query", "job.enqueue"],
    do: Map.has_key?(attrs, "result")

  defp required?("job.signal", attrs), do: Map.has_key?(attrs, "signal")
  defp required?(_, _), do: true

  defp approved?(_, kind, _, _, "other") when kind != "beam.call", do: true

  defp approved?(labels, kind, attrs, key, value) when is_binary(value) do
    slot =
      if key == "event", do: {kind, key, attrs["component"] || attrs["view"]}, else: {kind, key}

    limit = if key == "mfa", do: 256, else: 96

    byte_size(value) in 1..limit and String.valid?(value) and
      MapSet.member?(Map.get(labels, slot, MapSet.new()), value)
  end

  defp approved?(_, _, _, _, _), do: false

  @doc "Checks a canonical UTC timestamp with exactly six fractional digits."
  @spec timestamp?(term()) :: boolean()
  def timestamp?(value), do: scalar?(:utc, value)

  defp scalar?({:id, prefix}, v), do: id?(v, prefix)
  defp scalar?(:boolean, v), do: is_boolean(v)
  defp scalar?(:uint, v), do: is_integer(v) and v in 0..@max

  # Equal-width decimals compare in numeric order.
  defp scalar?(:decimal, <<first, rest::binary>> = v)
       when first in ?1..?9 and byte_size(v) <= byte_size(@max_decimal) do
    digits?(rest) and (byte_size(v) < byte_size(@max_decimal) or v <= @max_decimal)
  end

  # Accepts only the exact form DateTime.to_iso8601/1 emits at microsecond precision.
  defp scalar?(
         :utc,
         <<y1, y2, y3, y4, ?-, m1, m2, ?-, d1, d2, ?T, h1, h2, ?:, min1, min2, ?:, s1, s2, ?.,
           micros::binary-size(6), ?Z>>
       ) do
    digits?(<<y1, y2, y3, y4, m1, m2, d1, d2, h1, h2, min1, min2, s1, s2, micros::binary>>) and
      pair(h1, h2) < 24 and pair(min1, min2) < 60 and pair(s1, s2) < 60 and
      Calendar.ISO.valid_date?(pair(y1, y2) * 100 + pair(y3, y4), pair(m1, m2), pair(d1, d2))
  end

  defp scalar?(:definition, <<?d, n>>), do: n in ?1..?9
  defp scalar?(:definition, <<?d, ?1, n>>), do: n in ?0..?6

  defp scalar?(:flags, v) when is_list(v), do: flags?(v, @flags)
  defp scalar?(%Range{} = range, v), do: is_integer(v) and v in range
  defp scalar?(values, v) when is_list(values), do: v in values
  defp scalar?(_, _), do: false

  defp digits?(<<c, rest::binary>>) when c in ?0..?9, do: digits?(rest)
  defp digits?(rest), do: rest == <<>>

  defp pair(tens, ones), do: (tens - ?0) * 10 + ones - ?0

  defp flags?([], _), do: true

  defp flags?([flag | rest], allowed),
    do: flag in allowed and flags?(rest, List.delete(allowed, flag))

  defp flags?(_, _), do: false
end
