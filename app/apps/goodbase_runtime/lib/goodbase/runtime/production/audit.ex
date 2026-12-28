defmodule GoodBase.Runtime.Production.Audit do
  @moduledoc """
  Local production ledger. Install Audit.Ingress after authentication on
  enabled routes, then use read/5 for the authenticated request. Direct reads
  use the same gate. Transition callers must roll back on any error.
  """

  alias GoodBase.Repo
  alias GoodBase.Runtime.Production.Access.Gate
  alias GoodBase.Runtime.Production.Audit.{Event, Store}
  alias GoodBase.Runtime.Production.{Policy, TenantGrant}

  @fresh 0
  @admitted 1
  @running 2
  @closed 3
  @released 4

  @type result :: :ok | {:error, :audit_unavailable}
  @type event :: :reserved | :sealed | :abandoned | :purged | {:attachment, atom()}

  @doc "Append in the caller's Repo transaction. Never acknowledge a standalone transition."
  @spec transition(event(), TenantGrant.grant(), binary()) :: result()
  def transition(event, grant, incident_id) do
    persist(fn -> Event.transition(event, grant, incident_id) end)
  end

  @doc "Commit sweep transitions together with the caller's retention changes."
  @spec transitions([{event(), TenantGrant.grant(), binary()}]) :: result()
  def transitions(events) do
    true = Repo.in_transaction?()

    Store.append_all(
      Enum.map(events, fn {event, grant, id} -> Event.transition(event, grant, id) end)
    )
  catch
    _, _ -> Store.unavailable()
  end

  @doc "Record the new pin in the transaction that activates or disables it."
  @spec policy(%{deployment: binary(), generation: pos_integer(), enabled: boolean()}) :: result()
  def policy(pin), do: persist(fn -> Event.policy(pin) end)

  @doc "Record an approval or revocation in the transaction that makes it."
  @spec login(:login_approved | :login_revoked, Policy.pin(), struct(), binary()) :: result()
  def login(event, pin, approval, user_id),
    do: persist(fn -> Event.login(event, pin, approval, user_id) end)

  @doc "Persist a bounded per-rule, per-reason minute total in the caller's transaction."
  @spec drops(TenantGrant.grant(), atom(), pos_integer()) :: result()
  def drops(grant, reason, count), do: persist(fn -> Event.drops(grant, reason, count) end)

  defp persist(build) do
    true = Repo.in_transaction?()
    Store.append(build.())
  catch
    _, _ -> Store.unavailable()
  end

  @doc "Writable-ledger probe for Collection's ledger_ready source."
  @spec ready() :: result()
  def ready do
    Store.transaction(fn -> Store.probe(Event.read(new(:nodes), :attempt, nil, %{})) end)
  end

  @doc """
  Bind a fresh, single-use ledger callback for a direct Gate.read/5 call.
  For HTTP use read/5 so ingress and delivery share one committed attempt.
  """
  @spec ledger(atom()) :: (atom(), TenantGrant.grant() | nil -> result())
  def ledger(operation) do
    write = callback(new(operation))
    fn outcome, grant -> write.(outcome, grant, %{}) end
  end

  @doc """
  Runs Gate.read/5 with a server request ID available to work as its second
  argument. A successful handler supplies a fourth element with bytes,
  gap_codes (closed atoms), and the verified detail ID for detail operations.
  No response data is passed to the ledger.
  """
  @spec read(Policy.t(), Gate.caller(), Gate.request(), map(), function()) :: Gate.result()
  def read(policy, caller, request, sources, work) do
    audit =
      case caller do
        %Plug.Conn{private: %{runtime_audit: audit}} -> audit
        _ -> new(request.operation)
      end

    cond do
      audit.operation != request.operation -> {:error, :invalid_request}
      expired?(audit) -> {:error, :deadline}
      true -> run(audit, policy, caller, request, sources, work)
    end
  end

  defp run(audit, policy, caller, request, sources, work) do
    sources = Map.put(sources, :ledger, callback(audit))
    result = Gate.read(policy, caller, request, sources, &project(work, &1, audit))
    release(audit, result)
  end

  defp project(work, grant, audit) do
    case work.(grant, audit.id) do
      {:ok, status, data, fields} ->
        if expired?(audit) do
          {:error, :deadline}
        else
          {:ok, status, data, Event.summary(audit.operation, fields)}
        end

      {:error, _} = error ->
        error

      _ ->
        {:error, :store_unavailable}
    end
  end

  defp release(audit, {:ok, _, _} = result) do
    if expired?(audit) do
      {:error, :deadline}
    else
      :atomics.put(audit.state, 1, @released)
      result
    end
  end

  defp release(_, error), do: error

  defp new(operation) do
    %{
      operation: operation,
      id: Event.request_id(),
      started: System.monotonic_time(:microsecond),
      state: :atomics.new(1, []),
      initial: @fresh
    }
  end

  @doc "Commit the ingress attempt before dispatch."
  @spec start(atom()) :: {:ok, map()} | {:error, :audit_unavailable}
  def start(operation) do
    audit = new(operation)

    with :ok <- commit(audit, :attempt, nil) do
      :atomics.put(audit.state, 1, @admitted)
      {:ok, %{audit | initial: @admitted}}
    end
  end

  @doc "Finalize an early halt or check for authorization after the terminal commit."
  @spec before_send(map(), atom()) :: :released | :blocked | result()
  def before_send(audit, reason) do
    case :atomics.exchange(audit.state, 1, @closed) do
      @released -> if expired?(audit), do: :blocked, else: :released
      @admitted -> commit(audit, reason, nil)
      @running -> commit(audit, :interrupted, nil)
      _ -> :blocked
    end
  end

  defp callback(audit) do
    fn
      :attempt, nil, _ ->
        with :ok <- :atomics.compare_exchange(audit.state, 1, audit.initial, @running) do
          attempt(audit)
        else
          _ -> Store.unavailable()
        end

      outcome, grant, summary ->
        with :ok <- :atomics.compare_exchange(audit.state, 1, @running, @closed) do
          commit(audit, outcome, grant, summary)
        else
          _ -> Store.unavailable()
        end
    end
  end

  defp attempt(%{initial: @admitted}), do: :ok

  defp attempt(audit) do
    case commit(audit, :attempt, nil) do
      :ok ->
        :ok

      error ->
        :atomics.put(audit.state, 1, @closed)
        error
    end
  end

  defp expired?(audit), do: System.monotonic_time(:microsecond) - audit.started >= 2_000_000

  defp commit(audit, outcome, grant, summary \\ %{}) do
    cond do
      System.monotonic_time(:microsecond) - audit.started >= 30_000_000 ->
        Store.unavailable()

      outcome in [:complete, :partial] and expired?(audit) ->
        Store.commit(Event.read(audit, :deadline, grant, %{}))
        {:error, :audit_unavailable}

      true ->
        Store.commit(Event.read(audit, outcome, grant, summary))
    end
  catch
    _, _ -> Store.unavailable()
  end
end
