defmodule GoodBase.Runtime.Tracing.Manager do
  @moduledoc """
  One local trace coordinator per generation. Start with enabled: true, the
  generation's :index (SourceIndex), :sink (Lease module),
  :recorder (monitored sink PID or registered name) and a positive :eligible?
  process policy excluding system and infrastructure workers. Supply :principal
  to match RECORD's principal encoding and :view (cut context, view ID, issuer)
  for connected views. The manager and recorder must restart together.

  Source lookup and private reads run on the dispatch worker. Only the
  coordinator can reserve, acknowledge escrow or release a trace slot.
  """
  use GenServer

  alias GoodBase.Runtime.{Identity, Local}
  alias GoodBase.Runtime.Observation.{Cuts, Store, Views}
  alias GoodBase.Runtime.Tracing.Backend
  alias GoodBase.Runtime.Tracing.Manager.{Admission, Contract, Projection, Request, Run, Writer}

  @operations ~w(trace.plan trace.start trace.status trace.stop trace.read)
  @errors ~w(invalid_request invalid_selector scope_too_broad timeout disabled unsupported_otp
    stale_instance stale_epoch target_gone scope_mismatch observation_closed busy rate_limited
    request_conflict observation_sink_unavailable cleanup_unconfirmed recorder_restarted
    not_found history_evicted invalid_cursor cursor_expired code_changed sink_backpressure)a

  @doc "Five local operations gated separately by trace.v1."
  @spec operations() :: [String.t()]
  def operations, do: @operations

  @doc "Apply the same closed schema and defaults for local and wire requests."
  @spec normalize(term(), term()) :: {:ok, map()} | {:error, atom()}
  defdelegate normalize(op, params), to: Request

  @doc "Check the complete public projection before encoding."
  @spec valid?(term(), term()) :: boolean()
  defdelegate valid?(op, data), to: Contract

  @doc "Run a command with the caller's pinned dispatch context."
  @spec handle(map(), binary(), map()) :: {:ok, map(), list()} | {:error, atom()}
  def handle(
        %{profile: :dev_local, principal: principal, grants: %MapSet{} = grants} = ctx,
        op,
        params
      )
      when principal in [:in_vm, :same_uid] do
    with true <- MapSet.member?(grants, "trace.v1"),
         {:ok, p} <- normalize(op, params),
         {:ok, config} <- call(Map.get(ctx, :trace_manager, __MODULE__), ctx, :config),
         {:ok, cut} <- Admission.context(config, ctx),
         {:ok, data} <- execute(config, ctx, cut, op, p),
         :ok <- remaining(ctx) do
      project(op, data)
    else
      false -> {:error, :forbidden}
      {:error, reason} -> error(reason)
    end
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, {:noproc, _} -> {:error, :disabled}
    _, _ -> {:error, :observation_sink_unavailable}
  end

  def handle(_, _, _), do: {:error, :forbidden}

  defp error(reason) when reason in @errors, do: {:error, reason}
  defp error(:target_mismatch), do: {:error, :scope_mismatch}
  defp error(reason) when reason in [:lease_expired, :fenced], do: {:error, :observation_closed}
  defp error(:observation_expired_or_unknown), do: {:error, :not_found}
  defp error(_), do: {:error, :observation_sink_unavailable}

  defp project(op, data) do
    if valid?(op, data) do
      gaps =
        if data["gaps"] == [],
          do: [],
          else: [%{"section" => "observation", "code" => "unavailable", "count" => nil}]

      {:ok, data, gaps}
    else
      {:error, :observation_sink_unavailable}
    end
  end

  defp execute(config, ctx, cut, "trace.plan", p) do
    with {:ok, plan} <- Admission.prepare(config, ctx, cut, p),
         do: {:ok, Projection.plan(plan.header)}
  end

  defp execute(config, ctx, cut, "trace.start", p) do
    key = Admission.key(cut, p)
    digest = Admission.digest(p)

    case call(config.owner, ctx, {:lookup, key, digest}) do
      :new ->
        with {:ok, plan} <- Admission.prepare(config, ctx, cut, p) do
          result = call(config.owner, ctx, {:start, key, digest, cut, plan, ctx.deadline_ms})
          receipt(result, config, ctx, cut)
        end

      result ->
        receipt(result, config, ctx, cut)
    end
  end

  defp execute(config, ctx, cut, op, p) do
    id = p["trace_id"]

    with :ok <- maybe_stop(config, ctx, cut, op, id),
         {:ok, record, live} <- call(config.owner, ctx, {:record, cut.principal, id}) do
      Projection.read(config, cut, record, live, {op, p}, ctx)
    end
  end

  defp receipt({:existing, id}, config, ctx, cut),
    do: execute(config, ctx, cut, "trace.status", %{"trace_id" => id})

  defp receipt(result, _, _, _), do: result

  defp maybe_stop(config, ctx, cut, "trace.stop", id),
    do: call(config.owner, ctx, {:stop, cut.principal, id})

  defp maybe_stop(_, _, _, _, _), do: :ok

  defp remaining(ctx),
    do:
      if(ctx.deadline_ms > System.monotonic_time(:millisecond), do: :ok, else: {:error, :timeout})

  defp call(server, ctx, message) do
    with :ok <- remaining(ctx) do
      GenServer.call(
        server,
        message,
        max(1, ctx.deadline_ms - System.monotonic_time(:millisecond))
      )
    end
  end

  @doc "Keep the admission fence across supervised restarts of this child."
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    opts = Keyword.put_new_lazy(opts, :fence, fn -> :atomics.new(1, []) end)
    %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}}
  end

  @doc "Disabled outside explicitly enabled development or test generations."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    if opts[:enabled] == true and Local.build?() do
      GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
    else
      :ignore
    end
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    recorder = GenServer.whereis(Keyword.fetch!(opts, :recorder))
    {:ok, clock} = Keyword.get(opts, :ingress, &Store.ingress/0).()

    config = %{
      runtime_id: Keyword.get_lazy(opts, :runtime_id, &runtime_id/0),
      owner: self(),
      clock: clock,
      recorder: recorder,
      sink: Keyword.fetch!(opts, :sink),
      backend: Keyword.get(opts, :backend, Backend),
      index: Keyword.fetch!(opts, :index),
      eligible?: Keyword.fetch!(opts, :eligible?),
      get: Keyword.get(opts, :get, &Cuts.get/2),
      view: Keyword.get(opts, :view, &view/3),
      principal: Keyword.get(opts, :principal, fn ctx -> Atom.to_string(ctx.principal) end)
    }

    fence = Keyword.get_lazy(opts, :fence, fn -> :atomics.new(1, []) end)

    {:ok,
     %{
       config: config,
       recorder: Process.monitor(recorder),
       fence: fence,
       run: nil,
       records: %{},
       recent: []
     }}
  catch
    _, _ -> {:stop, :observation_sink_unavailable}
  end

  defp runtime_id do
    {:ok, identity} = Identity.current()
    identity.runtime_id
  end

  defp view(cut, id, identify), do: Views.process_id(Views.handle(), cut, id, identify)

  @impl true
  def handle_call(:config, _, s) do
    result =
      cond do
        is_nil(s.recorder) -> {:error, :recorder_restarted}
        not s.config.backend.supported?() -> {:error, :unsupported_otp}
        true -> {:ok, s.config}
      end

    {:reply, result, s}
  end

  def handle_call({:lookup, key, digest}, from, s), do: lookup(sweep(s), key, digest, from, nil)

  def handle_call({:start, key, digest, cut, plan, deadline}, from, s),
    do: lookup(sweep(s), key, digest, from, {cut, plan, deadline})

  def handle_call({:record, principal, id}, _, s) do
    case s.records[id] do
      %{key: {^principal, _, _}} = record ->
        live = if s.run && s.run.record.id == id, do: Projection.live(s.run)
        {:reply, {:ok, record, live}, s}

      _ ->
        {:reply, {:error, :not_found}, s}
    end
  end

  def handle_call(
        {:stop, principal, id},
        from,
        %{run: %{record: %{id: id, key: {principal, _, _}}}} = s
      ) do
    Process.send_after(self(), {:stop_timeout, id, from}, 500)
    run = Run.stop(s.run, :requested)
    {:noreply, %{s | run: %{run | stops: [from | run.stops]}}}
  end

  def handle_call({:stop, _, _}, _, s), do: {:reply, :ok, s}

  defp sweep(s) do
    now = Writer.now(s.config.clock)

    %{
      s
      | records: Map.reject(s.records, fn {_, r} -> r.until <= now end),
        recent: Enum.filter(s.recent, &(&1 > now - 60_000_000))
    }
  end

  defp lookup(s, key, digest, from, proposal) do
    case Enum.find(Map.values(s.records), &(&1.key == key)) do
      nil -> admit(s, key, digest, from, proposal)
      %{digest: ^digest, id: id} -> duplicate(s, id, from)
      _ -> {:reply, {:error, :request_conflict}, s}
    end
  end

  defp duplicate(%{run: %{record: %{id: id}, armed: nil} = run} = s, id, from),
    do: {:noreply, %{s | run: %{run | starts: [from | run.starts]}}}

  defp duplicate(s, id, _), do: {:reply, {:existing, id}, s}

  defp admit(s, {_, obs, _} = key, digest, from, proposal) do
    count = Enum.count(s.records, fn {_, r} -> r.header["observation_id"] == obs end)

    cond do
      is_nil(s.recorder) -> {:reply, {:error, :recorder_restarted}, s}
      s.run != nil -> {:reply, {:error, :busy}, s}
      :atomics.get(s.fence, 1) != 0 -> {:reply, {:error, :cleanup_unconfirmed}, s}
      count >= 8 or map_size(s.records) >= 64 -> {:reply, {:error, :busy}, s}
      length(s.recent) >= 6 -> {:reply, {:error, :rate_limited}, s}
      is_nil(proposal) -> {:reply, :new, s}
      true -> reserve(s, key, digest, from, proposal)
    end
  end

  defp reserve(s, key, digest, from, {cut, plan, deadline}) do
    with :ok <- remaining(%{deadline_ms: deadline}),
         {:ok, lease} <- Admission.reserve(s.config, cut, plan, digest),
         true <- Admission.valid_lease?(s.config.clock, lease, plan.header) do
      record = %{
        id: lease.trace_id,
        key: key,
        digest: digest,
        defs: plan.defs,
        header: plan.header,
        until: plan.expires + 305_000_000
      }

      Process.send_after(self(), :expire, div(record.until - Writer.now(lease), 1000) + 1)
      :atomics.put(s.fence, 1, 1)
      run = Run.start(s.config, record, lease, plan.target, deadline, from)

      next = %{
        s
        | records: Map.put(s.records, record.id, record),
          recent: [Writer.now(lease) | s.recent]
      }

      transition(next, run)
    else
      false -> {:reply, {:error, :observation_sink_unavailable}, s}
      error -> {:reply, error, s}
    end
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _, _}, %{recorder: ref} = s) do
    run = if s.run, do: Run.stop(s.run, :recorder_reset)
    {:noreply, %{s | recorder: nil, run: run}}
  end

  def handle_info(:expire, s), do: {:noreply, sweep(s)}
  def handle_info(_, %{run: nil} = s), do: {:noreply, s}
  def handle_info(message, s), do: transition(s, Run.handle(s.run, message))

  defp transition(s, {:done, cleanup}) do
    if cleanup == :confirmed, do: :atomics.put(s.fence, 1, 0)
    {:noreply, %{s | run: nil}}
  end

  defp transition(s, run), do: {:noreply, %{s | run: run}}

  @impl true
  def format_status(status), do: Map.new(status, fn {key, _} -> {key, :redacted} end)
end
