defmodule GoodBase.Runtime.Observation.Emitter.Adapter do
  @moduledoc "Routes synchronous callbacks through one frame stack and admission path."

  alias GoodBase.Runtime.Diagnostics.Enrichment.Sources
  alias GoodBase.Runtime.Observation.Emitter.{Context, Projection}
  alias GoodBase.Runtime.Observation.{Event, Jobs}

  @live %{
    {:live_view, :mount} => "lv.mount",
    {:live_view, :handle_params} => "lv.params",
    {:live_view, :handle_event} => "lv.event",
    {:live_component, :handle_event} => "lv.component_event"
  }
  @phases [:start, :stop, :exception]
  @jobs [[:goodbase, :jobs, :enqueue]] ++
          for(
            prefix <- [[:goodbase, :jobs, :perform], [:pgflow, :worker, :task]],
            phase <- @phases,
            do: prefix ++ [phase]
          )
  @endpoint [:phoenix, :endpoint, :start]

  @doc "Exact subscriptions for the configured projectors."
  @spec sources(map()) :: map()
  def sources(config) do
    http = for phase <- @phases, do: [:phoenix, :router_dispatch, phase]
    lv = for {{type, op}, _} <- @live, phase <- @phases, do: [:phoenix, type, op, phase]
    sources = %{http: [@endpoint | http], lv: lv, domain: Map.keys(config.domains)}

    sources =
      if map_size(config.render) > 0,
        do: Map.put(sources, :render, Map.keys(config.render)),
        else: sources

    sources = if config.jobs, do: Map.put(sources, :job, @jobs), else: sources
    if config.repo, do: Map.put(sources, :db, [[:goodbase, :repo, :query]]), else: sources
  end

  @doc "Handles one emission synchronously and contains projector failures."
  @spec handle(map(), atom(), [atom()], map(), map()) :: :ok
  def handle(config, family, name, measurements, metadata) do
    dispatch(config, family, name, measurements, metadata, Context.now(config))
    :ok
  catch
    _, _ ->
      if family in [:lv, :http, :job, :render], do: Context.reset(config, family)
      Context.loss(config, family, :projection)
  end

  defp dispatch(config, :http, @endpoint, _, _, _), do: Context.reset(config, :http)

  defp dispatch(config, :http, [:phoenix, :router_dispatch, :start], _, meta, time) do
    {attrs, flags} = Projection.http(config, meta)
    frame = %{kind: "http.request", key: :router, attrs: attrs, flags: flags}
    start(config, :http, frame, time)
  end

  defp dispatch(config, :http, [:phoenix, :router_dispatch, phase], ms, meta, time) do
    frame = Context.pop(config, :http, "http.request", :router, time) || unmatched("http.request")
    frame = %{frame | attrs: Projection.status(frame.attrs, meta)}
    terminal(config, :http, frame, phase, ms, time)
  end

  defp dispatch(config, :lv, [:phoenix, type, op, :start], _, meta, time) do
    kind = Map.fetch!(@live, {type, op})
    {attrs, flags} = Projection.live(config, kind, meta)
    {view, digest} = incarnation(config, kind, attrs, meta.socket)
    frame = %{kind: kind, key: key(meta), attrs: attrs, flags: flags, view: view, digest: digest}
    start(config, :lv, frame, time)
  end

  defp dispatch(config, :lv, [:phoenix, type, op, phase], ms, meta, time) do
    kind = Map.fetch!(@live, {type, op})
    frame = Context.pop(config, :lv, kind, key(meta), time) || unmatched(kind)
    if phase == :stop, do: publish(config, frame)
    terminal(config, :lv, frame, phase, ms, time)
  end

  defp dispatch(config, :render, name, ms, meta, time) do
    %{kind: kind, phase: phase, project: project} = Map.fetch!(config.render, name)
    {:ok, attrs, duration, flags} = project.(ms, meta)
    render(config, kind, phase, key(meta), time, {attrs, duration, flags})
  end

  defp dispatch(config, :domain, name, ms, meta, time) do
    {attrs, flags} = Projection.domain(config, name, ms, meta)
    point(config, :domain, "domain.event", time, {:ok, attrs, nil, flags, :disabled})
  end

  defp dispatch(config, :db, _, ms, meta, time) do
    case config.repo.(ms, meta) do
      :ignore -> :ok
      {:error, :projection} -> Context.loss(config, :db, :projection)
      result -> point(config, :db, "db.query", time, result, meta[:stacktrace])
    end
  end

  defp dispatch(config, :job, [:goodbase, :jobs, :enqueue], _, meta, time) do
    frame = Jobs.enqueue(config, meta, time)
    stage(config, :job, payload(frame, "point", time), :disabled)
  end

  defp dispatch(config, :job, [:pgflow, :worker, :task, phase], _, meta, time) do
    frame = Jobs.signal(config, phase, meta)
    stage(config, :job, payload(frame, "point", time), :disabled)
  end

  defp dispatch(config, :job, [:goodbase, :jobs, :perform, :start], _, meta, time) do
    frame = Jobs.perform(config, meta, time)
    start(config, :job, Map.put(frame, :key, key(meta)), time)
  end

  defp dispatch(config, :job, [:goodbase, :jobs, :perform, phase], ms, meta, time) do
    frame = Context.pop(config, :job, "job.perform", key(meta), time) || unmatched("job.perform")
    frame = %{frame | flags: List.delete(frame.flags, "enqueue_unknown")}
    terminal(config, :job, frame, phase, ms, time)
  end

  defp render(config, kind, "start", key, time, {attrs, _, flags}) when is_reference(key) do
    view = if attrs["connected"], do: Context.view(config)
    frame = %{kind: kind, key: key, attrs: attrs, flags: flags, view: view}
    start(config, :render, frame, time)
  end

  defp render(config, kind, phase, key, time, {attrs, duration, flags}) when phase != "start" do
    frame = Context.pop(config, :render, kind, key, time) || unmatched(kind)
    frame = %{frame | attrs: attrs, flags: Enum.uniq(frame.flags ++ flags)}
    event = payload(frame, phase, time) |> optional("duration_us", duration)
    stage(config, :render, event, :disabled)
  end

  defp key(%{telemetry_span_context: key}) when is_reference(key), do: key
  defp key(_), do: nil

  defp incarnation(config, "lv.mount", %{"connected" => true}, socket) do
    Context.reset(config, :lv)
    view = Context.mount(config)
    {view, digest(config, socket)}
  end

  defp incarnation(config, kind, %{"connected" => true}, _) do
    if kind != "lv.component_event", do: Context.reset(config, :lv)
    {Context.view(config), nil}
  end

  defp incarnation(_, _, _, _), do: {nil, nil}

  defp digest(%{mount_start: callback} = config, %{parent_pid: nil} = socket)
       when is_function(callback, 1) do
    case callback.(socket) do
      nil -> nil
      <<digest::binary-size(32)>> -> :binary.copy(digest)
    end
  catch
    _, _ ->
      Context.loss(config, :lv, :projection)
      nil
  end

  defp digest(_, _), do: nil

  defp publish(config, %{digest: digest, view: id, attrs: %{"view" => view}})
       when is_binary(digest) and view != "other" do
    :ok = config.mount_stop.(digest, id, view, self())
  catch
    _, _ -> Context.loss(config, :lv, :mapping_lost)
  end

  defp publish(_, _), do: :ok

  defp start(config, family, frame, time) do
    frame = Context.push(config, family, frame, time)
    event = payload(frame, "start", time)
    claim(config, event)
    stage(config, family, event, :disabled)
    frame
  end

  defp claim(
         %{claim: callback} = config,
         %{
           "kind" => "lv.event",
           "evidence" => "root",
           "view_id" => id,
           "attrs" => %{"connected" => true, "view" => view, "event" => name}
         } = event
       )
       when is_function(callback, 1) and view != "other" and name != "other" do
    claim = %{
      root_id: event["root_id"],
      root_event_id: event["event_id"],
      start_us: event["mono_us"]
    }

    case callback.(%{
           epoch: config.ingress.epoch,
           view_id: id,
           view: view,
           event: name,
           claim: claim
         }) do
      :unmatched -> :ok
      {:ok, _} -> :ok
      _ -> Context.loss(config, :lv, :mapping_lost)
    end
  catch
    _, _ -> Context.loss(config, :lv, :mapping_lost)
  end

  defp claim(_, _), do: :ok

  defp unmatched(kind),
    do: %{kind: kind, links: Context.unlinked(), attrs: %{}, flags: ["context_lost"]}

  defp terminal(config, family, frame, phase, ms, time) do
    duration =
      case ms do
        %{duration: native} when is_integer(native) and native >= 0 ->
          System.convert_time_unit(native, :native, :microsecond)

        _ ->
          nil
      end

    event = payload(frame, Atom.to_string(phase), time) |> optional("duration_us", duration)
    stage(config, family, event, :disabled)
  end

  defp point(config, family, kind, time, {:ok, attrs, duration, flags, equality}, stack \\ nil) do
    frame = %{kind: kind, links: Context.point(config, family, time), attrs: attrs, flags: flags}
    event = payload(frame, "point", time) |> optional("duration_us", duration)
    stage(config, family, event, equality, stack)
  end

  defp payload(frame, phase, time) do
    frame.links
    |> Map.merge(%{
      "event_id" => Context.id("ev_"),
      "kind" => frame.kind,
      "phase" => phase,
      "mono_us" => time,
      "attrs" => frame.attrs
    })
    |> optional("run_id", Map.get(frame, :run))
    |> optional("view_id", Map.get(frame, :view))
    |> optional("flags", frame.flags)
  end

  defp optional(event, _, value) when value in [nil, []], do: event
  defp optional(event, key, value), do: Map.put(event, key, value)

  defp stage(config, family, event, equality, stack \\ nil) do
    {id, seq} = Context.sequence(config)

    at =
      DateTime.from_unix!(config.anchor_us + event["mono_us"], :microsecond)
      |> DateTime.to_iso8601()

    event = Map.merge(event, %{"emitter_id" => id, "emitter_seq" => seq, "at" => at})

    case Event.stage(config.ingress.epoch, event, config.labels, equality) do
      {:ok, row} ->
        if config.sources, do: Sources.capture(config.sources, event, stack)
        config.store.stage(config.ingress, row)

      {:error, reason} ->
        Context.loss(config, family, reason)
    end
  catch
    _, _ -> Context.loss(config, family, :projection)
  end

  @doc "Restores the previous stack even when the application throws or exits."
  @spec with_context(map(), term(), (-> result)) :: result when result: var
  def with_context(config, token, fun) do
    previous = Context.save(config)

    try do
      frame = async_start(config, token)
      if is_nil(frame), do: Context.restore(config, [])
      run(config, frame, fun)
    after
      Context.restore(config, previous)
    end
  end

  defp async_start(config, token) do
    time = Context.now(config)

    case Context.handoff(config, token, time) do
      nil ->
        if token != nil, do: Context.loss(config, :async, :context_lost)
        nil

      links ->
        frame = %{
          kind: "async.work",
          links: links,
          attrs: %{},
          flags: [],
          key: make_ref(),
          started: time
        }

        start(config, :async, frame, time)
    end
  catch
    _, _ ->
      Context.loss(config, :async, :projection)
      nil
  end

  defp run(_, nil, fun), do: fun.()

  defp run(config, frame, fun) do
    result = fun.()
    async_end(config, frame, :stop)
    result
  catch
    kind, reason ->
      async_end(config, frame, :exception)
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  defp async_end(config, frame, phase) do
    time = Context.now(config)
    matched = Context.pop(config, :async, frame.kind, frame.key, time) || unmatched(frame.kind)

    event =
      Map.put(payload(matched, Atom.to_string(phase), time), "duration_us", time - frame.started)

    stage(config, :async, event, :disabled)
  catch
    _, _ -> Context.loss(config, :async, :projection)
  end
end
