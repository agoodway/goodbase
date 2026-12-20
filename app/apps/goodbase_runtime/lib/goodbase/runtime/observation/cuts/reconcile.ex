defmodule GoodBase.Runtime.Observation.Cuts.Reconcile do
  @moduledoc "Single shared seal scan. Pair spans only after the last batch, in any arrival order."

  alias GoodBase.Runtime.Observation.{Cut, Revision, StoreContract}
  alias GoodBase.Runtime.Observation.Cuts.Coverage

  @kinds %{
    "http.request" => :http,
    "lv.event" => :lv,
    "lv.mount" => :lv,
    "lv.params" => :lv,
    "lv.component_event" => :lv,
    "lv.render" => :render,
    "lv.component_update" => :render,
    "domain.event" => :domain,
    "async.work" => :async,
    "job.enqueue" => :job,
    "job.perform" => :job,
    "job.signal" => :job,
    "db.query" => :db
  }

  @doc "Checks whether the recorder recognizes an event kind for filtering and reconciliation."
  @spec kind?(term()) :: boolean()
  def kind?(kind), do: is_map_key(@kinds, kind)

  @doc "Starts a seal scan just after the cut’s exclusive lower sequence bound."
  @spec start(Cut.t()) :: map()
  def start(cut) do
    %{
      id: cut.observation_id,
      position: cut.bounds.after_seq,
      spans: %{},
      missing: nil,
      root_seen: false,
      flags: %{}
    }
  end

  @doc "Scans up to 512 rows. Pass the work returned with `:more` to the next call."
  @spec step(map(), Cut.t(), StoreContract.checkpoint(), function()) ::
          {:more, map()} | {:done, [Cut.gap()]} | {:error, :recorder_restarted}
  def step(work, cut, now, scan) do
    upper = cut.bounds.through_seq
    prefix = Revision.missing(cut.bounds, now.evicted_through)
    position = max(work.position, now.evicted_through)

    cond do
      work.position > cut.bounds.after_seq and prefix != work.missing ->
        incomplete()

      upper - position > 10_000 ->
        incomplete()

      position >= upper ->
        finish(work, cut)

      true ->
        request = %{epoch: cut.epoch, after_seq: position, through_seq: upper, limit: 512}

        with {:ok, batch} <- scan.(request) do
          advance(%{work | missing: prefix}, cut, batch, position)
        end
    end
  end

  defp advance(work, cut, batch, position) do
    if batch.evicted_through > position or batch.examined_through <= position do
      incomplete()
    else
      next = Enum.reduce(batch.rows, work, &collect(&1, cut, &2))

      if batch.examined_through == cut.bounds.through_seq do
        finish(next, cut)
      else
        {:more, %{next | position: batch.examined_through}}
      end
    end
  end

  @doc "Reports `:reconciliation_incomplete` if eviction changed the cut during the last batch."
  @spec check_retention(Cut.t(), map(), map(), list()) :: list()
  def check_retention(cut, before, final, gaps) do
    if Revision.missing(cut.bounds, before.evicted_through) ==
         Revision.missing(cut.bounds, final.evicted_through) do
      gaps
    else
      {:done, incomplete} = incomplete()
      incomplete
    end
  end

  defp incomplete,
    do: {:done, [Coverage.gap(:all, :reconciliation_incomplete, :cut, :unknown, nil)]}

  defp collect(row, cut, work) do
    case Cut.project(cut, row) do
      {:ok, event} ->
        family = Map.fetch!(@kinds, event["kind"])
        id = event["span_id"]

        summary =
          Map.get(work.spans, id, %{
            family: family,
            parent: event["parent_span_id"],
            root: event["root_id"],
            start: false,
            terminal: false,
            point: false,
            enqueue: nil,
            perform: nil
          })

        %{
          work
          | spans: Map.put(work.spans, id, record(summary, event)),
            flags: flags(work.flags, family, event),
            root_seen: work.root_seen or root_start?(cut.match, event)
        }

      :excluded ->
        work
    end
  end

  defp root_start?(%{root_event_id: id}, %{
         "event_id" => id,
         "phase" => "start",
         "evidence" => "root"
       }),
       do: true

  defp root_start?(_, _), do: false

  defp record(span, %{"kind" => "job.enqueue", "attrs" => %{"result" => "ok"}} = e),
    do: %{span | point: true, enqueue: e["run_id"] || :unknown}

  defp record(span, %{"phase" => "point"}), do: %{span | point: true}

  defp record(span, %{"phase" => "start", "evidence" => "enqueue_run"} = event),
    do: %{span | start: true, perform: event["run_id"]}

  defp record(span, %{"phase" => "start"}), do: %{span | start: true}
  defp record(span, _), do: %{span | terminal: true}

  defp flags(acc, family, event) do
    Enum.reduce(Map.get(event, "flags", []), acc, fn
      "context_lost", gaps -> add(gaps, family, :context_lost)
      "enqueue_unknown", gaps -> add(gaps, :job, :enqueue_unknown)
      "equality_unavailable", gaps -> add(gaps, :equality, :projection)
      _, gaps -> gaps
    end)
  end

  defp finish(work, cut) do
    spans =
      Enum.reduce(work.spans, work.spans, fn
        {_, %{perform: nil}}, spans ->
          spans

        {_, %{parent: parent, perform: run, root: root}}, spans ->
          case spans[parent] do
            %{enqueue: ^run, root: ^root} = enqueue ->
              Map.put(spans, parent, %{enqueue | enqueue: nil})

            _ ->
              spans
          end
      end)

    counts =
      Enum.reduce(spans, work.flags, fn {_, span}, acc ->
        acc |> pair(span) |> parent(span, work.spans)
      end)

    gaps =
      for {{family, reason}, count} <- counts do
        impact = if reason == :enqueue_unknown, do: :unknown, else: :known
        Coverage.gap(family, reason, :cut, impact, count)
      end

    if is_map(cut.match) and not work.root_seen do
      {:done, [Coverage.gap(:lv, :root_start_missing, :root, :known, 1) | gaps]}
    else
      {:done, gaps}
    end
  end

  defp pair(acc, %{start: true, terminal: false} = s), do: add(acc, s.family, :open_span)
  defp pair(acc, %{start: false, terminal: true} = s), do: add(acc, s.family, :context_lost)
  defp pair(acc, %{enqueue: run}) when run != nil, do: add(acc, :job, :enqueue_unknown)
  defp pair(acc, _), do: acc

  defp parent(acc, %{parent: nil}, _), do: acc

  defp parent(acc, %{root: root} = span, spans) do
    case Map.get(spans, span.parent) do
      %{root: ^root, start: true} -> acc
      %{root: ^root, point: true} -> acc
      _ -> add(acc, span.family, :parent_missing)
    end
  end

  defp add(acc, family, reason), do: Map.update(acc, {family, reason}, 1, &(&1 + 1))
end
