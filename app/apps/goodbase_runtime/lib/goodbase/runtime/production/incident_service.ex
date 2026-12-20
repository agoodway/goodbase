defmodule GoodBase.Runtime.Production.IncidentService do
  @moduledoc """
  One consumer per passive writer. Supply :policy, :runtime_id, :release_id,
  :history, :leases (account ID to lease pid) and a deployment :cursor_key
  of 32 random bytes. Optional :sources overrides account/1 and ledger_ready/0.
  The optional :links coordinator implements IncidentService.Links. No sink
  is selected by default. Use read/3 only inside authenticated Audit.read/5.
  """
  use GenServer

  alias GoodBase.Accounts.Account
  alias GoodBase.Repo
  alias GoodBase.Runtime.Production.Access.Lease
  alias GoodBase.Runtime.Production.{Audit, Incidents, Policy, TenantGrant}
  alias GoodBase.Runtime.Production.History.Capture
  alias GoodBase.Runtime.Production.IncidentService.{Cut, Links, Reader}

  @minute 60_000
  @db [log: false, telemetry_event: nil, timeout: 1000]

  @doc "Subscribe to one boot after its account leases are bound."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc "After the collector invalidates staged work, discard pending snapshots from earlier generations."
  @spec shed(pid()) :: :ok
  def shed(server), do: GenServer.cast(server, :shed)

  @doc "Project scoped committed rows for the audited reads facade, independent of live history."
  @spec read(GenServer.server(), TenantGrant.grant(), map()) :: {:ok, map()} | {:error, atom()}
  def read(server, grant, args) do
    state = GenServer.call(server, {:reader, grant}, 1000)
    Reader.read(state, grant, args)
  catch
    :exit, {:timeout, _} -> {:error, :deadline}
    :exit, _ -> {:error, :store_unavailable}
  end

  @impl true
  def init(opts) do
    leases = Keyword.fetch!(opts, :leases)
    history = Keyword.fetch!(opts, :history)
    key = Keyword.fetch!(opts, :cursor_key)
    ctx = context(opts, leases)
    subscribe = {:subscribe, ctx.pin, ctx.runtime_id, opts[:release_id], leases}

    with <<_::256>> <- key,
         :ok <- Capture.request(history, subscribe) do
      for {_, pid} <- leases, do: Process.monitor(pid)
      Process.send_after(self(), :maintain, @minute)
      Links.wake(opts[:links], ctx.pin.deployment)

      {:ok,
       %{
         ctx: ctx,
         history: history,
         leases: leases,
         key: key,
         links: opts[:links],
         jobs: %{},
         drops: %{},
         suppression: %{},
         since: DateTime.utc_now()
       }}
    else
      _ -> {:stop, :invalid_configuration}
    end
  end

  defp context(opts, leases) do
    policy = Keyword.fetch!(opts, :policy)
    pin = Policy.pin(policy)
    sources = Keyword.get(opts, :sources, %{})
    account = Map.get(sources, :account, &Repo.get(Account, &1, @db))

    checked = fn id ->
      if Lease.valid?(leases[id], pin, id), do: account.(id)
    end

    sources = %{account: checked, ledger_ready: Map.get(sources, :ledger_ready, &Audit.ready/0)}

    links = opts[:links]

    capabilities = fn id ->
      Links.capabilities(links, %{account_id: id, deployment: pin.deployment})
    end

    Incidents.new(policy, Keyword.fetch!(opts, :runtime_id), sources, &Audit.transitions/1,
      capabilities: capabilities
    )
  end

  @impl true
  def format_status(status), do: Map.new(status, fn {k, _} -> {k, :redacted} end)

  @impl true
  def handle_call({:reader, grant}, _, state) do
    state =
      if match?(%{binding: %{operation: :incidents}}, grant), do: collect(state), else: state

    reader = Map.take(state, [:ctx, :key, :links, :suppression, :since])
    {:reply, reader, state}
  end

  @impl true
  def handle_cast(:shed, state) do
    next =
      Enum.reduce(state.jobs, state, fn {ticket, job}, acc ->
        if current?(job.fence), do: acc, else: cancel(acc, ticket, job)
      end)

    {:noreply, next}
  end

  @impl true
  def handle_info({:incident, ticket, fence}, state) do
    {:noreply, reserve(state, ticket, fence)}
  end

  def handle_info({:seal, ticket}, state) do
    case state.jobs[ticket] do
      nil -> {:noreply, state}
      job -> {:noreply, acquire(state, ticket, job)}
    end
  end

  def handle_info({:DOWN, _, :process, lease, _}, state) do
    next =
      Enum.reduce(state.jobs, state, fn {ticket, job}, acc ->
        if state.leases[job.event.account_id] == lease, do: finish(acc, ticket), else: acc
      end)

    {:noreply, next}
  end

  def handle_info(:maintain, state) do
    next = state |> collect() |> flush()
    Incidents.sweep(state.ctx)
    Links.wake(state.links, state.ctx.pin.deployment)
    Process.send_after(self(), :maintain, @minute)
    {:noreply, next}
  end

  defp current?({fence, stamp}), do: :atomics.get(fence, 1) == stamp

  defp reserve(state, ticket, fence) do
    with {:ok, event} <- Capture.request(state.history, {:terminal, ticket}) do
      result =
        if current?(fence), do: Incidents.reserve(state.ctx, event), else: {:error, :overload}

      case result do
        {:ok, %{state: :pending, id: id}} ->
          acquire(state, ticket, %{id: id, event: event, earlier: nil, fence: fence})

        {:error, reason} ->
          state |> rejected(event, reason) |> finish(ticket)

        _ ->
          finish(state, ticket)
      end
    else
      _ -> finish(state, ticket)
    end
  end

  defp cancel(state, ticket, job) do
    Incidents.seal(state.ctx, job.id, job.event, :cancelled)
    state |> rejected(job.event, :overload) |> finish(ticket)
  end

  defp acquire(state, ticket, job) do
    case current?(job.fence) && Cut.acquire(state, ticket, job.event) do
      false ->
        cancel(state, ticket, job)

      {:ok, %{revision: nil} = snapshot} ->
        Process.send_after(self(), {:seal, ticket}, max(1, ceil(snapshot.wait / 1000)))
        job = %{job | earlier: job.earlier || snapshot}
        %{state | jobs: Map.put(state.jobs, ticket, job)}

      {:ok, snapshot} ->
        cut = Cut.build(job.event, snapshot, job.earlier, state.ctx.limits.account_events)

        case Incidents.seal(state.ctx, job.id, job.event, cut, fn -> current?(job.fence) end) do
          {:ok, %{state: :sealed}} -> Links.wake(state.links, state.ctx.pin.deployment)
          _ -> :ok
        end

        finish(state, ticket)

      _ ->
        finish(state, ticket)
    end
  end

  defp finish(state, ticket) do
    Capture.request(state.history, {:release, ticket})
    %{state | jobs: Map.delete(state.jobs, ticket)}
  end

  @reasons %{
    overload: :overload,
    local_cooldown: :cooldown,
    cooldown: :cooldown,
    queue_full: :collector_overflow,
    busy: :capacity,
    hourly_limit: :rate_limited,
    storage_full: :quota,
    expired: :expired,
    sweep_overdue: :overload
  }

  defp rejected(state, event, reason) when is_map_key(@reasons, reason) do
    trigger = Capture.trigger(state.ctx.policy, event)
    drop({{trigger.account_id, trigger.rule_id, reason}, 1}, state)
  end

  defp rejected(state, _, _), do: state

  defp collect(state) do
    case Capture.request(state.history, :drops) do
      {:ok, drops} -> Enum.reduce(drops, state, &drop/2)
      _ -> state
    end
  end

  defp drop({{account, rule, reason}, count}, state) do
    code = Map.fetch!(@reasons, reason)
    drops = Map.update(state.drops, {account, rule, code}, count, &(&1 + count))

    suppression =
      Map.update(state.suppression, account, {count, code}, fn {n, _} -> {n + count, code} end)

    %{state | drops: drops, suppression: suppression}
  end

  defp flush(state) do
    case Repo.transact(
           fn ->
             Enum.each(state.drops, &record_drop(state.ctx, &1))
             {:ok, :done}
           end,
           @db
         ) do
      {:ok, :done} -> %{state | drops: %{}, suppression: %{}, since: DateTime.utc_now()}
      _ -> state
    end
  catch
    _, _ -> state
  end

  defp record_drop(ctx, {{account, rule, reason}, count}) do
    binding = %{
      deployment: ctx.pin.deployment,
      runtime_id: ctx.runtime_id,
      account_id: account,
      rule_id: rule
    }

    grant = %{actor: :system, policy: ctx.pin, binding: binding}
    if Audit.drops(grant, reason, count) != :ok, do: Repo.rollback(:audit_unavailable)
  end
end
