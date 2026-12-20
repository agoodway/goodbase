defmodule GoodBase.Runtime.Diagnostics.Reducer.Findings do
  @moduledoc false

  alias GoodBase.Runtime.Diagnostics.Reducer.{Database, Evidence}

  @actions %{
    "db.repeat" => "inspect_repeated_reads",
    "db.volume" => "inspect_batching",
    "db.pool_wait" => "inspect_concurrent_demand",
    "live.event_slow" => "inspect_callback",
    "live.render_slow" => "inspect_render",
    "live.render_repeat" => "inspect_repeated_updates"
  }

  @doc "Ranks findings with the focus owner supplied first. Partial evidence lowers confidence in database findings."
  def evaluate(cut, [focus | _] = owners, partial) do
    renders = render_repeats(owners, focus)
    findings = Enum.flat_map(owners, &rules/1) ++ renders
    findings |> Enum.map(&identify(&1, cut, partial)) |> Enum.sort_by(&rank/1)
  end

  defp rules(owner) do
    repeats =
      for group <- owner.groups, group["count"] >= 3, do: finding(owner, "db.repeat", group)

    volume(owner, repeats) ++ waits(owner) ++ slow(owner)
  end

  defp volume(%{db: %{"statements" => n}}, repeats) when n < 20, do: repeats

  defp volume(owner, repeats) do
    count = owner.db["statements"]

    if Enum.any?(repeats, &(&1["count"] * 5 >= count * 4)) do
      Enum.map(repeats, &fold(&1, count))
    else
      rows = Enum.reject(owner.queries, &Database.control?/1)
      groups = Enum.sort_by(owner.groups, &(-&1["count"]))

      [
        finding(owner, "db.volume", %{
          "count" => count,
          "groups" => groups,
          "evidence" => Database.evidence(rows, nil)
        })
        | repeats
      ]
    end
  end

  defp fold(%{"count" => n} = row, count) when n * 5 >= count * 4,
    do: Map.merge(row, %{"suppressed" => "db.volume", "statements" => count})

  defp fold(row, _), do: row

  defp waits(owner) do
    index = Map.new(owner.queries, &{&1["event_id"], &1})

    for repo <- owner.repos,
        queue = repo["queue_us"],
        queue["samples"] > 0,
        queue["max"] >= 10_000 or (repo["repo"] not in [nil, "other"] and queue["sum"] >= 25_000) do
      id = queue["max_event_id"]

      finding(owner, "db.pool_wait", %{
        "queue_us_max" => queue["max"],
        "queue_us_sum" => queue["sum"],
        "samples" => queue["samples"],
        "repo" => repo["repo"],
        "evidence" => [id],
        "operation" => String.downcase(index[id]["attrs"]["operation"] || "other")
      })
    end
  end

  defp slow(%{span: %{start: start, stop: stop}} = owner) do
    duration = stop["duration_us"]
    code = slow_code(start["kind"], duration)

    if code do
      [
        finding(owner, code, %{
          "duration_us" => duration,
          "evidence" => [start["event_id"], stop["event_id"]]
        })
      ]
    else
      []
    end
  end

  defp slow_code(kind, us)
       when kind in ["lv.event", "lv.component_event"] and is_integer(us) and us >= 100_000,
       do: "live.event_slow"

  defp slow_code("lv.render", us) when is_integer(us) and us >= 50_000, do: "live.render_slow"
  defp slow_code(_, _), do: nil

  defp render_repeats(owners, focus) do
    renders =
      for owner <- owners,
          owner.top_render,
          owner.stage == "render",
          owner.id != focus.id,
          event = owner.span.start,
          event["attrs"]["force"] == false,
          do: event

    for {target, rows} <- Enum.group_by(renders, &Evidence.target/1),
        target != nil,
        length(rows) >= 3 do
      finding(focus, "live.render_repeat", %{
        "count" => length(rows),
        "target" => Tuple.to_list(target),
        "evidence" => Database.evidence(rows, nil)
      })
    end
  end

  defp finding(owner, code, values) do
    Map.merge(values, %{
      "code" => code,
      "owner" => owner.id,
      "stage" => owner.stage,
      "rules" => "local-v1",
      "next_action" => Map.fetch!(@actions, code)
    })
  end

  defp identify(row, cut, partial) do
    parts =
      [
        "v1",
        cut.observation_id,
        cut.runtime_id,
        row["owner"],
        "local-v1",
        row["code"],
        row["repo"],
        row["fingerprint"]
      ] ++ List.wrap(row["target"])

    data = for part <- parts, part != nil, do: <<byte_size(part)::32, part::binary>>
    <<id::binary-size(16), _::binary>> = :crypto.hash(:sha256, data)
    incomplete = partial and String.starts_with?(row["code"], "db.")

    Map.merge(row, %{
      "id" => Base.encode16(id, case: :lower),
      "confidence" => if(incomplete, do: "medium", else: "high"),
      "reasons" => if(incomplete, do: ["observed_lower_bound"], else: ["measured"])
    })
  end

  defp rank(row) do
    impact = row["duration_us"] || row["queue_us_sum"] || row["query_us_sum"] || -1
    {row["confidence"], -impact, -(row["count"] || 1), row["id"]}
  end

  @doc "Returns a count and completeness flag for every rule, including rules with zero findings."
  def counts(findings, incomplete) do
    counts = Enum.frequencies_by(findings, & &1["code"])

    Map.new(@actions, fn {code, _} ->
      {code, %{"count" => Map.get(counts, code, 0), "complete" => code not in incomplete}}
    end)
  end
end
