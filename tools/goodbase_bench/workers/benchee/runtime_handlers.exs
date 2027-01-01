defmodule GoodBaseBench.RuntimeHandlers do
  @moduledoc """
  Scenarios for each telemetry handler of Runtime's production collector.

  Every timed call is one step of an invitation save: callback start, operation
  start, query, operation stop and callback stop. Hooks run the other steps
  untimed, then ask the event buffer whether the whole save arrived with the
  query's own content. A step that did less than its work fails a check, whatever
  it returned.

  The handlers only stage events. The event buffer formats, validates and
  retains them in its own process, so that work is in no handler's numbers.
  After the last timed call, `writer/2` measures it with a collector of its own.

  The policy, lease, event buffer, breaker and collector are the production
  modules. Three inputs are fixed: the lease's database checks, the event
  measurements, and an offset on the event buffer's clock. The offset gives each save
  its own second, so unpaced calls stay inside the account's event rate. The
  rate check itself still runs.

  Every scenario runs with 1, 10 and 32 captured units, 32 being the most
  operations Goodbase records at once. The save is the same each time, so a
  handler whose cost grows with the number of units shows it.

  `run/1` follows `GoodBase.InstrumentationSync.run/1`, which must be loaded.

  `run_sparse/1` is a set of its own. It times only the callback start, in pairs:
  one after an idle period, then one straight after that save.
  """
  alias Benchee.Benchmark.Collect
  alias GoodBase.{Features, Instrumentation, InstrumentationSync}
  alias GoodBase.Runtime.Production.Access.Lease
  alias GoodBase.Runtime.Production.{Collector, EventBuffer, Policy}
  alias GoodBase.Runtime.Production.EventBuffer.Admission

  defmodule Units do
    @moduledoc false
    @behaviour GoodBase.Features.Source

    # The save's own unit, then others that stand for the rest of a product.
    @ids ["members.add" | for(n <- 2..32, do: "bench.unit_#{n}")]

    def ids, do: @ids

    @impl true
    def feature, do: %{id: "bench", units: Enum.map(@ids, &unit/1)}

    defp unit("members.add" = id), do: unit(id, "members.invite")
    defp unit(id), do: unit(id, id)

    defp unit(id, operation),
      do: %{id: id, name: id, operations: [operation], outcomes: %{success: "it is saved"}}
  end

  @unit_counts [1, 10, 32]

  @callback_event [:phoenix, :live_component, :handle_event]
  @operation [:goodbase, :operation]
  @query [:goodbase, :repo, :query]
  @phases [:start, :stop, :exception]

  @steps [
    callback_start: @callback_event ++ [:start],
    operation_start: @operation ++ [:start],
    query: @query,
    operation_stop: @operation ++ [:stop],
    callback_stop: @callback_event ++ [:stop]
  ]

  # The process state one handler leaves for the next. The pool holds the IDs of
  # several callbacks, so a LiveView draws random bytes only once for all of them.
  @frame {Collector.Callback, :frame}
  @pool {Collector.Callback, :identifiers}
  @context {Instrumentation, :context}

  @runtime_id "ri_" <> String.duplicate("0", 32)
  @second_us 1_000_000
  # Retention removes these after admission, so they are not lost work.
  @retention [:expired, :eviction]

  # Distinct values, so that no timing can stand in for another.
  @timing_us [
    total_time: 890,
    queue_time: 50,
    query_time: 800,
    decode_time: 40,
    idle_time: 1_000
  ]
  @query_row %{
    "phase" => "point",
    "evidence" => "scoped",
    "duration_us" => 890,
    "flags" => ["equality_unavailable"],
    "attrs" => %{
      "operation" => "SELECT",
      "result" => "ok",
      "queue_us" => 50,
      "query_us" => 800,
      "decode_us" => 40,
      "idle_us" => 1_000
    }
  }

  # Room for a whole call. At the default size, the save's own state can force a
  # garbage collection in one scenario's new process and not in another's. Terms
  # from ETS that do not fit also land outside the heap, where Benchee misses them.
  @heap_words 8_192

  # Retention holds 60 saves, one per second, so the warmup fills it.
  @writer_warmup 200
  @writer_saves 2_000

  @idle_ms 20
  # The collector draws random IDs once for eight callbacks. An extra untimed save
  # before every fourth pair moves that draw by one callback, so in one cycle of 32
  # pairs it lands on four sparse and four warm starts.
  @pairs_per_shift 4
  @cycle 32
  @callbacks_per_refill 8
  # About 15 seconds. The breaker trips on cost only after two 10-second windows,
  # so a slow start shows in the timings and the first window, not in refusals.
  @sparse_pairs 20 * @cycle
  @sparse "callback_start_sparse"
  @warm "callback_start_warm"

  def deltas, do: for({step, _} <- @steps, do: {"#{step}", "control"})

  @doc "Measures every handler with a collector of its own, then judges what each one admitted."
  def run(measure) do
    InstrumentationSync.start()
    {:ok, _} = Application.ensure_all_started(:crypto)
    [{_, %{scope: scope}} | _] = InstrumentationSync.inputs()
    inputs = for n <- @unit_counts, do: {"units_#{n}", %{scope: scope, units: n}}
    owner = self()
    ref = make_ref()

    scenarios =
      for target <- [:control | Keyword.keys(@steps)] do
        hooks = [
          before_scenario: fn input -> start(target, input) end,
          before_each: &before_each/1,
          after_each: fn _ -> after_each() end,
          after_scenario: fn state ->
            send(owner, {ref, {"#{target}", "units_#{state.units}"}, stop(state)})
          end
        ]

        {"#{target}", {&call/1, hooks}}
      end

    {points, _} = measure.(scenarios, inputs)

    evidence =
      for {name, _} <- scenarios, {input, _} <- inputs do
        receive do
          {^ref, {^name, ^input}, evidence} -> {name, input, evidence}
        after
          0 -> raise "#{name}/#{input} left no evidence"
        end
      end

    [{"control", _, %{setup: setup}} | _] = evidence

    checks =
      for {name, input, evidence} <- evidence do
        # Benchee does not count its warmup calls, so its samples are a lower bound.
        samples =
          for %{"scenario" => ^name, "input" => ^input, "statistic" => "p50"} = point <- points,
              do: point["n"]

        scope = "#{name}/#{input}"

        [
          {"setup.equal", scope, setup, evidence.setup}
          | checks(scope, evidence, Enum.sum(samples))
        ]
      end

    writers =
      for {name, input} <- inputs do
        # A process of its own, because the collector leaves state in its caller.
        {points, evidence} = Task.await(Task.async(fn -> writer(name, input) end), :infinity)
        {points, checks("writer/#{name}", evidence, @writer_warmup + @writer_saves)}
      end

    {writer_points, writer_checks} = Enum.unzip(writers)

    {points ++ Enum.concat(writer_points),
     Enum.concat(checks ++ writer_checks) ++ InstrumentationSync.boundary("runtime")}
  end

  @doc """
  Times paired sparse and warm callback starts through one collector.

  Refusals count as attempts but never contribute to latency.
  """
  def run_sparse(smoke?) do
    InstrumentationSync.start()
    {:ok, _} = Application.ensure_all_started(:crypto)
    [{_, %{scope: scope}} | _] = InstrumentationSync.inputs()
    pairs = if smoke?, do: @cycle, else: @sparse_pairs

    # A process of its own, because the collector leaves state in its caller.
    {samples, evidence} = Task.await(Task.async(fn -> sparse(scope, pairs) end), :infinity)
    {sparse, warm} = Enum.unzip(samples)
    groups = [{@sparse, sparse}, {@warm, warm}]
    points = Enum.flat_map(groups, fn {name, own} -> sparse_points(name, own) end)
    checks = Enum.flat_map(groups, fn {name, own} -> sparse_checks(name, own, pairs) end)

    saves = 2 * (@cycle + pairs) + div(@cycle + pairs, @pairs_per_shift)

    {points,
     checks ++
       checks("runtime_sparse", evidence, saves) ++
       InstrumentationSync.boundary("runtime_sparse")}
  end

  ## The timed call

  # Benchee counts allocations and reductions in a new process, where the call
  # needs the save's state first, and must hand back what the handler left. Every
  # scenario does all of this, needed or not, so that deltas exclude it.
  # `setup.equal` checks that they do.
  defp call(%{owner: owner} = call) when owner == self(),
    do: call.handler.(call.event, call.measurements, call.metadata, call.config)

  defp call(call) do
    Process.put(@context, call.context)
    Process.put(@frame, call.frame)
    Process.put(@pool, call.pool)
    # The collector accepts a callback only from its own LiveView process.
    live = %{call.live | socket: %{call.live.socket | root_pid: self()}}
    metadata = if call.live?, do: live, else: call.metadata

    result = call.handler.(call.event, call.measurements, metadata, call.config)
    :ets.insert(call.handoff, {:state, Process.get(@frame), Process.get(@pool)})
    result
  end

  @doc false
  def ignore(_, _, _, _), do: :ok

  ## One save around each call

  defp before_each(state) do
    events = open(state)
    root = root()
    Process.put(__MODULE__, {state, events, root})

    timed = Map.get(events, state.target, %{events.query | handler: &__MODULE__.ignore/4})
    live? = is_map_key(timed.metadata, :socket)

    Map.merge(timed, %{
      owner: self(),
      handoff: state.handoff,
      context: Process.get(@context),
      frame: Process.get(@frame),
      pool: Process.get(@pool),
      live?: live?,
      live: if(live?, do: timed, else: events.callback_start).metadata
    })
  end

  # Starts a save in its own second and runs the steps before the timed one.
  defp open(state) do
    :atomics.add(state.offset, 1, @second_us)
    span = make_ref()
    events = Map.new(state.events, fn {step, event} -> {step, with_span(event, span)} end)
    Enum.each(state.before, &emit(events[&1]))
    events
  end

  defp after_each do
    {state, events, root} = Process.delete(__MODULE__)

    case :ets.take(state.handoff, :state) do
      [] ->
        :ok

      # Without the pool, every new process would draw again. Keeping the old
      # one instead would repeat the IDs the call has just used.
      [{_, frame, pool}] ->
        restore(@frame, frame)
        restore(@pool, pool)
    end

    root = root || root()
    Enum.each(state.rest, &emit(events[&1]))
    # The frame of a save that never finished must not reach the next one.
    Process.delete(@frame)

    # Any read drains staged events first. Without a grant it returns nothing.
    {:error, :not_found} = EventBuffer.list(state.buffer, nil)
    record(state, inside(state.buffer, &arrived(&1, root)))
  end

  defp restore(key, nil), do: Process.delete(key)
  defp restore(key, value), do: Process.put(key, value)

  defp record(state, {complete?, query}) do
    :counters.add(state.saves, 1, 1)
    if complete?, do: :counters.add(state.saves, 2, 1)
    # Only the first wrong row is kept, as the evidence of the failed check.
    if query != @query_row, do: :ets.insert_new(state.handoff, {:wrong_query, query})
  end

  defp emit(event),
    do: event.handler.(event.event, event.measurements, event.metadata, event.config)

  defp root do
    with %{root: root} <- Process.get(@frame), do: root
  end

  defp with_span(%{metadata: %{socket: _}} = event, span),
    do: put_in(event.metadata.telemetry_span_context, span)

  defp with_span(event, _), do: event

  # Start, query and stop must all be retained, with the operation on the stop.
  # Returns that, and what the save's query row says.
  defp arrived(ring, root, newest \\ 3) do
    complete? =
      match?(
        %{
          rank: 3,
          removed: 0,
          terminal: %{phase: "stop"},
          detail: %{"status" => "complete", "outcome" => "success"}
        },
        ring.roots[root]
      )

    {complete?, query_row(ring.rows, root, newest)}
  end

  # The save's rows are among the `left` newest, so this never walks the whole ring.
  defp query_row(_, _, 0), do: nil

  defp query_row(rows, root, left) do
    case :queue.out_r(rows) do
      {{:value, {_, %{payload: %{"kind" => "db.query", "root_id" => ^root} = row}}}, _} ->
        Map.take(row, Map.keys(@query_row))

      {{:value, _}, rows} ->
        query_row(rows, root, left - 1)

      {:empty, _} ->
        nil
    end
  end

  # Evaluates `fun` on the account's ring in the writer, so only its result is copied.
  defp inside(buffer, fun) do
    {owner, ref} = {self(), make_ref()}

    :sys.replace_state(buffer, fn state ->
      [ring] = Map.values(state.rings)
      send(owner, {ref, fun.(ring)})
      state
    end)

    receive do
      {^ref, result} -> result
    after
      5_000 -> raise "the event buffer did not answer"
    end
  end

  ## The writer's share, measured inside the writer

  # The writer is suspended, so its 10 ms timer cannot take rows from a pass, and
  # both passes run in its own process. `writer_commit` drains the three rows of
  # one save and expires the oldest. `writer_seal` is the next pass, which closes
  # the save. A save costs the writer both.
  defp writer(name, input) do
    state = start(:writer, input)
    :ok = :sys.suspend(state.buffer)

    samples = for _ <- 1..(@writer_warmup + @writer_saves), do: writer_save(state)

    :ok = :sys.resume(state.buffer)
    {commits, seals} = samples |> Enum.drop(@writer_warmup) |> Enum.unzip()

    {points("writer_commit", name, commits) ++ points("writer_seal", name, seals), stop(state)}
  end

  defp writer_save(state) do
    root = writer_stage(state)
    {owner, ref} = {self(), make_ref()}

    :sys.replace_state(state.buffer, fn buffer ->
      staged = cut(buffer, root)
      {commit, buffer} = pass(buffer)
      committed = cut(buffer, root)
      {seal, buffer} = pass(buffer)
      [ring] = Map.values(buffer.rings)
      {complete?, query} = arrived(ring, root)

      # Each pass must have done its own part, or the two samples are mixed up.
      split? =
        staged == nil and match?(%{rank: 3, revision: nil}, committed) and
          is_binary(ring.roots[root][:revision])

      send(owner, {ref, {commit, seal}, {complete? and split?, query}})
      buffer
    end)

    receive do
      {^ref, sample, arrived} ->
        record(state, arrived)
        sample
    after
      5_000 -> raise "the event buffer did not answer"
    end
  end

  # Runs every step but keeps the root, which the last step deletes.
  defp writer_stage(state) do
    events = open(%{state | before: [:callback_start]})
    root = root()
    Enum.each(state.before -- [:callback_start], &emit(events[&1]))
    root
  end

  defp cut(buffer, root) do
    [ring] = Map.values(buffer.rings)
    with %{} = cut <- ring.roots[root], do: Map.take(cut, [:rank, :revision])
  end

  # The writer's own read callback: a full drain, then a refusal without a grant.
  defp pass(buffer) do
    {:reductions, reductions} = Process.info(self(), :reductions)
    started = System.monotonic_time()

    {:reply, {:error, :not_found}, buffer} =
      EventBuffer.handle_call({:read, nil, {:list, %{}}}, {self(), nil}, buffer)

    elapsed = System.monotonic_time() - started
    {:reductions, later} = Process.info(self(), :reductions)
    {{System.convert_time_unit(elapsed, :native, :nanosecond), later - reductions}, buffer}
  end

  defp points(scenario, input, samples) do
    {times, reductions} = Enum.unzip(samples)

    for {metric, unit, values, divisor} <- [
          {"latency", "us", times, 1_000},
          {"reductions", "reductions_per_call", reductions, 1}
        ],
        sorted = Enum.sort(values),
        n = length(sorted),
        {statistic, value} <-
          [{"average", Enum.sum(sorted) / n}] ++
            for(p <- [50, 95, 99], do: {"p#{p}", Enum.at(sorted, ceil(n * p / 100) - 1)}) do
      %{
        "scenario" => scenario,
        "input" => input,
        "metric" => metric,
        "statistic" => statistic,
        "sample_unit" => "save",
        "value" => value / divisor,
        "unit" => unit,
        "n" => n
      }
    end
  end

  ## Sparse and warm starts

  defp sparse(scope, pairs) do
    state = start(:sparse, %{scope: scope, units: 1})
    # Whole cycles, so the timed pairs start with an empty pool.
    {samples, _} =
      Enum.map_reduce(1..(@cycle + pairs), System.monotonic_time(), &pair(state, &1, &2))

    {Enum.drop(samples, @cycle), stop(state)}
  end

  # `last` is when the previous save's last handler returned.
  defp pair(state, index, last) do
    last =
      if rem(index, @pairs_per_shift) == 1 do
        {_, root, last} = sparse_save(open(state), last)
        verify(state, [root])
        last
      else
        last
      end

    # Opened before the idle period, so that only the timed start follows it.
    events = open(state)
    Process.sleep(@idle_ms)
    {sparse, sparse_root, last} = sparse_save(events, last)
    {warm, warm_root, last} = sparse_save(open(state), last)
    # Asking the writer sooner would put a wait before the warm start.
    verify(state, [sparse_root, warm_root])

    {{sparse, warm}, last}
  end

  # Times the start, then runs the other steps of the save.
  defp sparse_save(events, last) do
    %{handler: handler, event: event, measurements: measurements, metadata: metadata} =
      timed = events.callback_start

    config = timed.config
    refill? = Process.get(@pool) == nil

    started = System.monotonic_time()
    handler.(event, measurements, metadata, config)
    elapsed = System.monotonic_time() - started

    # The handler returns `:ok` for a refusal too. Only an admitted start leaves a frame.
    root = root()
    for {step, _} <- tl(@steps), do: emit(events[step])
    ended = System.monotonic_time()
    # The frame of a save that never finished must not reach the next one.
    Process.delete(@frame)

    sample = %{
      ns: nanoseconds(elapsed),
      idle_ns: nanoseconds(started - last),
      accepted: root != nil,
      refill: refill?
    }

    {sample, root, ended}
  end

  defp nanoseconds(native), do: System.convert_time_unit(native, :native, :nanosecond)

  defp verify(state, roots) do
    # Any read drains staged events first. Without a grant it returns nothing.
    {:error, :not_found} = EventBuffer.list(state.buffer, nil)
    newest = 3 * length(roots)

    state.buffer
    |> inside(fn ring -> Enum.map(roots, &arrived(ring, &1, newest)) end)
    |> Enum.each(&record(state, &1))
  end

  defp sparse_points(name, samples) do
    accepted = for %{accepted: true, ns: ns} <- samples, do: ns
    {attempted, n} = {length(samples), length(accepted)}
    # A start over the breaker's per-root limit puts its whole save over it.
    over = Enum.count(accepted, &(&1 > Collector.Breaker.limit_ns()))

    counts = [
      {"attempts", "attempted", "count", attempted, attempted},
      {"attempts", "accepted", "count", n, attempted},
      {"attempts", "rejected", "count", attempted - n, attempted}
    ]

    timings =
      if n > 0 do
        percentiles("latency", accepted) ++
          [
            {"over_root_limit", "count", "count", over, n},
            {"over_root_limit", "share", "percent", 100 * over / n, n}
          ]
      else
        []
      end

    idle = percentiles("idle_before_start", Enum.map(samples, & &1.idle_ns))

    for {metric, statistic, unit, value, n} <- timings ++ counts ++ idle do
      %{
        "scenario" => name,
        "input" => "invitation_save",
        "metric" => metric,
        "statistic" => statistic,
        "sample_unit" => "call",
        "value" => value,
        "unit" => unit,
        "n" => n
      }
    end
  end

  defp percentiles(metric, nanoseconds) do
    sorted = Enum.sort(nanoseconds)
    n = length(sorted)

    for p <- [50, 95, 99] do
      {metric, "p#{p}", "us", Enum.at(sorted, ceil(n * p / 100) - 1) / 1_000, n}
    end
  end

  defp sparse_checks(name, samples, pairs) do
    short = if name == @sparse, do: @idle_ms * 1_000_000, else: 0

    [
      {"starts.accepted", name, pairs, Enum.count(samples, & &1.accepted)},
      {"refills.balanced", name, div(pairs, @callbacks_per_refill),
       Enum.count(samples, &(&1.accepted and &1.refill))},
      {"idle.short", name, 0, Enum.count(samples, &(&1.idle_ns < short))}
    ]
  end

  ## One collector for each scenario

  defp start(target, %{scope: scope, units: count}) do
    # The same catalog for every count, so that only the policy differs.
    Features.publish!(sources: [{"bench", Units}], strict: true)
    units = Enum.take(Units.ids(), count)

    operation = operation(scope)
    # The operation handlers accept only the operation this process is inside.
    Process.put(@context, operation.context)

    account = scope.account
    offset = :atomics.new(1, [])
    origin = System.monotonic_time()

    clock = fn ->
      System.convert_time_unit(System.monotonic_time() - origin, :native, :microsecond) +
        :atomics.get(offset, 1)
    end

    {:ok, policy} =
      Policy.parse(
        enabled: true,
        deployment: "bench",
        policy_version: 1,
        accounts: [
          %{
            id: account.id,
            rules: [],
            aliases: aliases(units),
            capture_units: units
          }
        ]
      )

    sources = %{
      pin: fn -> Policy.pin(policy) end,
      ledger_ready: fn -> :ok end,
      inactive: fn -> [] end
    }

    opts = [policy: policy, runtime_id: @runtime_id]
    {:ok, lease} = Lease.start_link(policy: policy, sources: sources)
    {:ok, buffer} = EventBuffer.start_link([lease: lease, clock: clock, grace_ms: 0] ++ opts)
    # The first event of an account also binds it. Every timed call follows that.
    {:ok, _} = EventBuffer.bind(buffer, account.id)
    {:ok, collector} = Collector.start_link([buffer: buffer] ++ opts)

    steps = Keyword.keys(@steps)
    # The control stands where the query does. The writer needs every step before it.
    # A sparse pair runs its own steps.
    {before, rest} =
      if target == :sparse,
        do: {[], []},
        else: Enum.split_while(steps, &(&1 != if(target == :control, do: :query, else: target)))

    %{
      target: target,
      units: count,
      before: before,
      rest: if(target in steps, do: tl(rest), else: rest),
      events: events(scope, operation),
      offset: offset,
      buffer: buffer,
      processes: [collector, buffer, lease],
      handlers: handlers(),
      handoff: :ets.new(__MODULE__, [:public]),
      # Saves attempted, then saves that arrived complete.
      saves: :counters.new(2, []),
      # Set last. It applies only to processes that start later, so neither the
      # timed calls nor the production processes above run with another heap.
      heap: :erlang.system_flag(:min_heap_size, @heap_words)
    }
  end

  # One page event for each unit. Only the first is ever sent.
  defp aliases(units) do
    for id <- units, into: %{} do
      event = if id == "members.add", do: "save", else: id
      {{"GoodBaseWeb.AccountUserFormComponent", event}, id}
    end
  end

  # What the harness adds to a call in a new process: the same call to an empty
  # handler, after the timings. Then the save is finished like any other.
  defp setup(%{target: target}) when target in [:writer, :sparse], do: nil

  defp setup(state) do
    call = before_each(state)
    # Built outside the function, which must only make the call.
    empty = %{call | handler: &__MODULE__.ignore/4}

    setup =
      for {name, collector} <- [{"bytes", Collect.Memory}, {"reductions", Collect.Reductions}],
          into: %{},
          do:
            {name, Enum.min(for _ <- 1..5, do: elem(collector.collect(fn -> call(empty) end), 0))}

    :ets.delete(state.handoff, :state)
    if state.target != :control, do: call(call)
    after_each()
    setup
  end

  # Collector state that `call/1` does not carry would be missing from every new
  # process, and would distort allocations and reductions without a sign.
  defp uncarried do
    for {{module, _} = key, _} <- Process.get(),
        is_atom(module) and
          String.starts_with?(Atom.to_string(module), "Elixir.GoodBase.Runtime."),
        key not in [@frame, @pool],
        do: inspect(key)
  end

  defp stop(state) do
    setup = setup(state)
    :erlang.system_flag(:min_heap_size, state.heap)
    status = Collector.status()

    {dropped, losses} =
      inside(state.buffer, &{Admission.total(&1.handle), Admission.losses(&1.handle)})

    later = handlers()
    Enum.each(state.processes, &GenServer.stop/1)

    %{
      setup: setup,
      uncarried: uncarried(),
      query:
        case :ets.lookup(state.handoff, :wrong_query) do
          [] -> @query_row
          [{_, row}] -> row
        end,
      attempted: :counters.get(state.saves, 1),
      complete: :counters.get(state.saves, 2),
      dropped: dropped,
      losses:
        for({reason, n} <- losses, reason not in @retention, into: %{}, do: {"#{reason}", n}),
      breaker:
        for(
          key <- [:mode, :reason, :trips, :suppressed_callbacks],
          into: %{},
          do: {"#{key}", label(status[key])}
        ),
      handlers: {state.handlers, later, handlers()}
    }
  end

  defp label(value) when is_atom(value) and value != nil, do: Atom.to_string(value)
  defp label(value), do: value

  defp events(%{user: user, account: account} = scope, operation) do
    socket = %Phoenix.LiveView.Socket{
      root_pid: self(),
      transport_pid: self(),
      view: GoodBaseWeb.AccountUsersLive,
      assigns: %{
        __changed__: %{},
        current_account: account,
        current_scope: scope,
        current_user: user
      }
    }

    callback = %{
      socket: socket,
      component: GoodBaseWeb.AccountUserFormComponent,
      event: "save",
      params: %{"email" => "invitee@example.com"},
      telemetry_span_context: nil
    }

    query = %{
      type: :ecto_sql_query,
      repo: GoodBase.Repo,
      source: "account_users",
      query:
        ~s{SELECT a0."id", a0."role" FROM "account_users" AS a0 WHERE (a0."account_id" = $1)},
      params: [account.id],
      result: {:ok, nil}
    }

    timing = Map.new(@timing_us, fn {name, us} -> {name, native(us)} end)

    details = %{
      callback_start: {%{system_time: System.system_time()}, callback},
      operation_start: operation.start,
      query: {timing, query},
      operation_stop: operation.stop,
      callback_stop: {%{duration: native(50_000)}, callback}
    }

    for {step, event} <- @steps, into: %{} do
      {measurements, metadata} = details[step]

      # What telemetry would call, with the running collector's own configuration.
      [attached] =
        for %{id: id} = handler <- :telemetry.list_handlers(event),
            id in [Collector, {Collector, :operation}],
            do: handler

      {step,
       %{
         event: event,
         measurements: measurements,
         metadata: metadata,
         handler: attached.function,
         config: attached.config
       }}
    end
  end

  defp native(us), do: System.convert_time_unit(us, :microsecond, :native)

  # Records the events and process state of one real operation, before any
  # collector is attached. A fixed 5 ms duration fits inside the callback's.
  defp operation(scope) do
    names = for phase <- [:start, :stop], do: @operation ++ [phase]
    :ok = :telemetry.attach_many(__MODULE__, names, &__MODULE__.forward/4, self())

    context =
      Instrumentation.operation(scope, "members.invite", [classify: fn _ -> :success end], fn ->
        Process.get(@context)
      end)

    :ok = :telemetry.detach(__MODULE__)

    [start, {measurements, metadata}] =
      for phase <- [:start, :stop] do
        receive do
          {__MODULE__, ^phase, measurements, metadata} -> {measurements, metadata}
        after
          0 -> raise "the operation emitted no #{phase} event"
        end
      end

    %{context: context, start: start, stop: {%{measurements | duration: native(5_000)}, metadata}}
  end

  @doc false
  def forward(event, measurements, metadata, owner),
    do: send(owner, {__MODULE__, List.last(event), measurements, metadata})

  ## Checks

  defp handlers do
    for event <- events(), handler <- :telemetry.list_handlers(event) do
      "#{inspect(handler.id)} #{Enum.join(event, ".")}"
    end
    |> Enum.sort()
  end

  defp events do
    [@query] ++
      for source <- [[:phoenix, :live_view, :handle_event], @callback_event, @operation],
          phase <- @phases,
          do: source ++ [phase]
  end

  defp attached do
    for event <- events() do
      id = if List.starts_with?(event, @operation), do: {Collector, :operation}, else: Collector
      "#{inspect(id)} #{Enum.join(event, ".")}"
    end
    |> Enum.sort()
  end

  defp checks(name, evidence, samples) do
    {before, later, stopped} = evidence.handlers

    [
      {"saves.incomplete", name, 0, evidence.attempted - evidence.complete},
      {"saves.missing", name, 0, max(samples - evidence.complete, 0)},
      {"query.content", name, @query_row, evidence.query},
      {"state.carried", name, [], evidence.uncarried},
      {"events.lost", name, %{"dropped" => 0, "reasons" => %{}},
       %{"dropped" => evidence.dropped, "reasons" => evidence.losses}},
      {"breaker.closed", name,
       %{"mode" => "closed", "reason" => nil, "trips" => 0, "suppressed_callbacks" => 0},
       evidence.breaker},
      {"handlers.exact", name <> "/before", attached(), before},
      {"handlers.exact", name <> "/after", attached(), later},
      {"handlers.none", name <> "/stopped", [], stopped}
    ]
  end
end
