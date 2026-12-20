defmodule GoodBase.Runtime.Diagnostics.Report.Schema do
  @moduledoc false

  alias GoodBase.Runtime.Contract.Fields
  alias GoodBase.Runtime.Observation.Schema
  alias GoodBase.Runtime.Verification.Fact

  @families ~w(lv http domain job async render db equality)
  @metrics ~w(db.queries db.total db.repeat live_view.handler)
  @actions %{
    "db.repeat" => "inspect_repeated_reads",
    "db.volume" => "inspect_batching",
    "db.pool_wait" => "inspect_concurrent_demand",
    "live.event_slow" => "inspect_callback",
    "live.render_slow" => "inspect_render",
    "live.render_repeat" => "inspect_repeated_updates"
  }
  @flags ~w(redacted label_oversize context_lost enqueue_unknown timing_missing equality_unavailable source_stale)
  @codes ~w(ingress_busy oversize projection context_lost mapping_lost handler_down pending_ingress
    root_start_missing open_span parent_missing reconciliation_incomplete enqueue_unknown source_disabled
    prehistory_unknown scan_limit evicted ambiguous_attribution unknown_coverage dropped untracked_child
    capture_disabled missing_duration equality_denied unsupported_metric missing_start missing_stop
    exceptional_root trace_active trace_unknown interaction_link_missing source_unavailable)
  @invocation %{
    "root_id" => {:id, "root_"},
    "event_id" => {:id, "ev_"},
    "span_id" => {:id, "sp_"},
    "terminal_id" => {:maybe, {:id, "ev_"}},
    "missing_start" => :bool,
    "at" => :utc,
    "kind" =>
      ~w(http.request lv.event lv.component_event lv.mount lv.params lv.render lv.component_update async.work job.perform),
    "module" => {:maybe, :label},
    "event" => {:maybe, :label},
    "connected" => {:maybe, :bool},
    "outcome" => ~w(stop exception open),
    "duration_us" => {:maybe, :count}
  }
  @span Map.merge(@invocation, %{
          "emitter_id" => {:id, "em_"},
          "view_id" => {:maybe, {:id, "lv_"}},
          "seq" => :decimal,
          "late" => :bool,
          "ended_at" => {:maybe, :utc},
          "flags" => {:list, 7, @flags}
        })
  @timing %{
    "sum" => {:maybe, :count},
    "max" => {:maybe, :count},
    "max_event_id" => {:maybe, {:id, "ev_"}},
    "samples" => :count,
    "population" => :count,
    "missing" => :count
  }
  @db %{
    "completions" => :count,
    "controls" => :count,
    "statements" => :count,
    "errors" => :count,
    "unknown" => :count,
    "other" => :count,
    "query_us" => @timing,
    "queue_us" => @timing,
    "decode_us" => @timing,
    "total_us" => @timing
  }
  @focus Map.merge(@span, %{
           "db" => @db,
           "by_repo" => {:list, 50, Map.put(@db, "repo", {:maybe, :label})},
           "omitted_by_repo" => :count
         })
  @source_gaps ~w(source_unavailable source_stale source_limit)
  @source %{"kind" => ["definition"], "path" => :path, "line" => :positive}
  @query %{
    "event_id" => {:id, "ev_"},
    "repo" => {:maybe, :label},
    "operation" =>
      {:maybe, ~w(SELECT INSERT UPDATE DELETE BEGIN COMMIT ROLLBACK SAVEPOINT RELEASE other)},
    "result" => ~w(ok error unknown),
    "query_us" => {:maybe, :count},
    "queue_us" => {:maybe, :count}
  }
  @site %{@source | "kind" => ["callsite"]} |> Map.put("count", :positive)
  @group %{
    "fingerprint" => :fingerprint,
    "repo" => :label,
    "count" => :count,
    "query_us_sum" => {:maybe, :count},
    "samples" => :count,
    "method" => ["enclosed"],
    "sites" => {:list, 3, @site},
    "missing_sites" => :count,
    "evidence" => {:list, 3, {:id, "ev_"}}
  }
  @stage ~w(sync async render adjacent)
  @owner Map.merge(@focus, %{
           "stage" => @stage,
           "groups" => {:list, 50, :group},
           "omitted_groups" => :count,
           "successful_selects" => :count,
           "grouped_selects" => :count,
           "group_limit" => :bool
         })
  @finding %{
    "id" => {:id, ""},
    "owner" => {:id, "sp_"},
    "stage" => @stage,
    "rules" => ["local-v1"],
    "confidence" => ~w(high medium),
    "reasons" => {:list, 1, ~w(measured observed_lower_bound)},
    "evidence" => {:list, 3, {:id, "ev_"}}
  }
  @gap %{
    "code" => @codes,
    "scope" => ~w(node cut root),
    "count" => {:maybe, :count},
    "impact" => ~w(known unknown possible),
    "interval_us" => {:maybe, {:pair, :count}},
    "affects" =>
      {:list, 1, @families ++ @metrics ++ ~w(all invocations render_attribution source)}
  }
  @coverage %{
    "status" => ~w(complete partial unavailable),
    "examined" => :count,
    "scan_limit" => :bool,
    "unattributed_queries" => :count,
    "enabled" => {:list, 8, @families},
    "disabled" => {:list, 8, @families},
    "limitations" =>
      {:list, 8,
       ~w(matched_dispatch_only callback_only registered_domain_only wrapped_jobs_only finite_horizon in_flight_producers)},
    "missing" => {:maybe, {:pair, :decimal}},
    "gaps" => {:list, 50, :gap},
    "omitted_gaps" => :count
  }
  @header %{
    "schema" => ["diagnostics.v1"],
    "rules" => ["local-v1"],
    "runtime_id" => {:id, "ri_"},
    "epoch" => {:id, "ep_"},
    "observation_id" => :observation,
    "revision" => {:id, "rev_"},
    "build_id" => {:maybe, {:id, "build_"}},
    "watermark" => :decimal,
    "window" => %{"from" => :utc, "to" => :utc},
    "coverage" => @coverage,
    "truncated" => :bool
  }
  @index Map.merge(@header, %{
           "invocations" =>
             {:list, 50,
              Map.merge(
                @invocation,
                %{
                  "statements" => {:maybe, :count},
                  "finding_ids" => {:list, 50, {:id, ""}},
                  "omitted_finding_ids" => :count
                }
              )},
           "omitted_invocations" => :count
         })
  @focused Map.merge(@header, %{
             "root_id" => {:id, "root_"},
             "root_event_id" => {:id, "ev_"},
             "focus" => @focus,
             "repos" => {:list, 50, :label},
             "omitted_repos" => :count,
             "owners" => {:list, 50, :owner},
             "omitted_owners" => :count,
             "renders" => {:list, 50, :owner},
             "omitted_renders" => :count,
             "render_status" => ~w(observed unknown none_observed),
             "findings" => {:list, 50, :finding},
             "omitted_findings" => :count,
             "suppressed" => :count,
             "finding_counts" =>
               Map.new(@actions, fn {code, _} ->
                 {code, %{"count" => :count, "complete" => :bool}}
               end),
             "metrics" => Map.new(@metrics, &{&1, {:metric, &1}}),
             "orphaned" => {:list, 50, @span},
             "omitted_orphaned" => :count,
             "unattributed" => @db
           })

  @doc "Check the observation ID and both fixed-width components before lookup."
  def observation?(<<"obs_", epoch::binary-size(32), "_", id::binary-size(32)>>),
    do: Schema.id?(epoch, "") and Schema.id?(id, "")

  def observation?(_), do: false

  @doc "Validate the closed report shape and the epoch embedded in the observation ID."
  def valid?(%{"epoch" => "ep_" <> epoch, "observation_id" => obs} = data)
      when byte_size(epoch) == 32 do
    Schema.id?(obs, "obs_" <> epoch <> "_") and
      matches?(shape(data), data)
  end

  def valid?(_), do: false

  defp shape(%{"focus" => %{"missing_start" => true} = focus}) do
    %{@focused | "root_event_id" => [nil], "focus" => localized(%{@focus | "db" => [nil]}, focus)}
  end

  defp shape(%{"focus" => %{"queries" => _} = focus}) do
    schema = Map.merge(@focus, %{"queries" => {:list, 50, :query}, "omitted_queries" => :count})
    %{@focused | "focus" => localized(schema, focus)}
  end

  defp shape(%{"focus" => focus}), do: %{@focused | "focus" => localized(@focus, focus)}
  defp shape(_), do: @index

  defp localized(schema, %{"source" => _}), do: Map.put(schema, "source", @source)
  defp localized(schema, %{"source_gap" => _}), do: Map.put(schema, "source_gap", @source_gaps)
  defp localized(schema, _), do: schema

  defp matches?(:positive, v), do: Fields.count?(v) and v > 0

  defp matches?(:path, v) when is_binary(v) and byte_size(v) <= 256 do
    Regex.match?(
      ~r|\Aapp/apps/[a-z][a-z0-9_]*/lib/(?:[A-Za-z0-9_-][A-Za-z0-9_.-]*/)*[A-Za-z0-9_-][A-Za-z0-9_.-]*\.ex\z|,
      v
    )
  end

  defp matches?(:observation, v), do: observation?(v)
  defp matches?(:count, v), do: Fields.count?(v)
  defp matches?(:bool, v), do: is_boolean(v)

  defp matches?(:decimal, v),
    do: is_binary(v) and byte_size(v) <= 19 and Regex.match?(~r/\A(0|[1-9][0-9]*)\z/, v)

  defp matches?(:label, v),
    do:
      is_binary(v) and byte_size(v) in 1..96 and String.valid?(v) and
        not Regex.match?(~r/[\x00-\x1f\x7f]/, v)

  defp matches?(:fingerprint, "q_" <> _ = v), do: Schema.id?(v, "q_")

  defp matches?(:fingerprint, v),
    do: is_binary(v) and byte_size(v) <= 5 and Regex.match?(~r/\Aq[1-9][0-9]*\z/, v)

  defp matches?(:utc, v) when byte_size(v) == 27 do
    case DateTime.from_iso8601(v) do
      {:ok, dt, 0} -> DateTime.to_iso8601(dt) == v
      _ -> false
    end
  end

  defp matches?({:maybe, type}, v), do: is_nil(v) or matches?(type, v)
  defp matches?({:pair, type}, [a, b]), do: matches?(type, a) and matches?(type, b)
  defp matches?({:id, prefix}, v), do: Schema.id?(v, prefix)
  defp matches?({:metric, name}, v), do: Fact.validate(name, v) == :ok
  defp matches?({:list, max, type}, v), do: Fields.list?(v, max, &matches?(type, &1))

  defp matches?(:query, %{"source" => _} = row),
    do: matches?(Map.put(@query, "source", %{@source | "kind" => ["callsite"]}), row)

  defp matches?(:query, row), do: matches?(Map.put(@query, "source_gap", @source_gaps), row)
  defp matches?(:group, row), do: matches?(group(row), row)

  defp matches?(:gap, %{"code" => code} = row) when code in @source_gaps do
    matches?(%{@gap | "code" => @source_gaps, "affects" => [["source"]]}, row)
  end

  defp matches?(:gap, row), do: matches?(@gap, row)
  defp matches?(:owner, %{"stage" => "adjacent"} = row), do: link?(row, "adjacent", "low")
  defp matches?(:owner, %{"stage" => "render"} = row), do: link?(row, "parent", "high")
  defp matches?(:owner, row), do: matches?(localized(@owner, row), row)

  defp matches?(:finding, %{"code" => code} = row) when is_map_key(@actions, code) do
    base = Map.merge(@finding, %{"code" => [code], "next_action" => [@actions[code]]})
    matches?(Map.merge(base, details(code, row)), row)
  end

  defp matches?(options, v) when is_list(options), do: v in options

  defp matches?(schema, v) when is_map(schema) and map_size(schema) == map_size(v) do
    Enum.all?(schema, fn {k, type} -> Map.has_key?(v, k) and matches?(type, v[k]) end)
  end

  defp matches?(_, _), do: false

  defp link?(row, relation, confidence) do
    matches?(
      Map.merge(localized(@owner, row), %{
        "relation" => [relation],
        "link_confidence" => [confidence]
      }),
      row
    )
  end

  defp group(%{"omitted_sites" => _}), do: Map.put(@group, "omitted_sites", :count)
  defp group(_), do: @group

  defp details("db.repeat", row) do
    schema = group(row)

    schema =
      if Map.has_key?(row, "hypothesis"),
        do: Map.put(schema, "hypothesis", ["possible_loop"]),
        else: schema

    if Map.has_key?(row, "suppressed"),
      do: Map.merge(schema, %{"suppressed" => ["db.volume"], "statements" => :count}),
      else: schema
  end

  defp details("db.volume", _),
    do: %{"count" => :count, "groups" => {:list, 50, :group}, "omitted_groups" => :count}

  defp details("db.pool_wait", _),
    do: %{
      "queue_us_max" => :count,
      "queue_us_sum" => :count,
      "samples" => :count,
      "repo" => {:maybe, :label},
      "operation" => ~w(select insert update delete begin commit rollback savepoint release other)
    }

  defp details("live.render_repeat", _),
    do: %{"count" => :count, "target" => {:list, 3, {:maybe, :label}}}

  defp details(_, _), do: %{"duration_us" => :count}
end
