defmodule GoodBase.Runtime.Production.Directory do
  @moduledoc """
  Internal wiring for authorized production history only. HISTORY supplies trusted
  callbacks and a grant issued by AUTH inside the audited, admission-limited read.
  No struct, grant or callback is constructed from user input.

  Storage must authenticate the registering boot, condition writes on the active
  pin, enforce unique tenant/boot rows and filter by scope before lookup or limit.
  List newest first with a stable runtime_id tie break. A non-nil list target
  restricts discovery to that local boot. Replay claims must be atomic per boot
  and retained through the supplied Unix microsecond expiry, even across restarts
  of the transport. A new runtime generation always gets a new ID.

  Read callbacks return already projected production envelopes. The caller owns
  overall deadline, terminal audit and final authorization before disclosure.
  """

  alias GoodBase.Runtime.Production.Directory.{Forward, Registration, Request}
  alias GoodBase.Runtime.Production.{Policy, TenantGrant}

  @enforce_keys [:runtime_id, :release_id, :policy, :active, :principal, :store, :read]
  @derive {Inspect, only: [:runtime_id, :release_id]}
  defstruct @enforce_keys ++ [clock: &DateTime.utc_now/0, transport: nil]

  @type store :: %{
          register: (map() -> :ok | :error),
          list: (map(), binary() | nil, pos_integer() -> {:ok, [map()]} | :error),
          fetch: (map(), binary() -> {:ok, map()} | :not_found | :error)
        }
  @type result :: {:ok, map()} | {:error, atom()}
  @type t :: %__MODULE__{
          runtime_id: binary(),
          release_id: binary(),
          policy: Policy.t(),
          active: (-> Policy.pin() | :error),
          principal: (TenantGrant.reader() ->
                        {:ok, TenantGrant.principal()} | :error | {:error, :store_unavailable}),
          store: store(),
          read: (TenantGrant.grant(), map() -> result()),
          clock: (-> DateTime.t()),
          transport: Forward.transport() | nil
        }

  @doc "Schedule heartbeat/2 at this interval only while the production lease is valid."
  @spec heartbeat_ms() :: pos_integer()
  def heartbeat_ms, do: 5_000

  @doc "Refresh only the local registration for one served account."
  @spec heartbeat(t(), binary()) :: :ok | {:error, atom()}
  def heartbeat(directory, account_id) do
    with {:ok, row} <- Registration.build(directory, account_id),
         :ok <- directory.store.register.(row) do
      :ok
    else
      {:error, :forbidden} -> {:error, :forbidden}
      _ -> {:error, :store_unavailable}
    end
  catch
    _, _ -> {:error, :store_unavailable}
  end

  @doc "Return a bounded discovery projection. No encrypted transport means partial local discovery."
  @spec discover(t(), TenantGrant.grant(), pos_integer()) :: result()
  def discover(directory, grant, limit \\ 10)

  def discover(directory, %{binding: %{operation: :nodes}} = grant, limit) when limit in 1..25 do
    bounded(directory, fn ->
      with :ok <- authorize(directory, grant),
           {:ok, page} <- page(directory, grant, limit),
           :ok <- authorize(directory, grant) do
        {:ok, page}
      end
    end)
  end

  def discover(_, _, _), do: {:error, :invalid_request}

  defp page(directory, grant, limit) do
    scope = Registration.scope(grant.policy, grant.binding.account_id)
    local = if not Forward.enabled?(directory.transport), do: directory.runtime_id

    case directory.store.list.(scope, local, limit + 1) do
      {:ok, rows} when length(rows) <= limit + 1 ->
        now = directory.clock.()

        nodes =
          rows
          |> Enum.take(limit)
          |> Enum.filter(
            &(Registration.check(&1, scope, now) == :ok and reachable?(directory, &1))
          )
          |> Enum.map(&Registration.project/1)

        {:ok,
         %{
           nodes: nodes,
           partial: local != nil or length(nodes) != length(rows),
           truncated: length(rows) > limit
         }}

      _ ->
        {:error, :store_unavailable}
    end
  end

  @doc "Route a single authorized live request. Stored incidents bypass this directory."
  @spec route(t(), TenantGrant.grant(), binary(), map()) :: result()
  def route(directory, %{binding: reader} = grant, request_id, args) do
    with {:ok, request} <- Request.normalize(reader, request_id, args) do
      read =
        if reader.runtime_id == directory.runtime_id,
          do: directory.read,
          else: &Forward.dispatch(directory, &1, &2)

      bounded(directory, fn -> run(directory, grant, request, read) end)
    end
  end

  def route(_, _, _, _), do: {:error, :invalid_request}

  @doc "Target entry for authenticated transport only. It never forwards again."
  @spec accept(t(), term()) :: map() | {:error, atom()}
  def accept(directory, packet) do
    bounded(directory, fn ->
      Forward.accept(directory, packet, &run(directory, &1, &2, directory.read))
    end)
  end

  defp run(directory, grant, request, read) do
    with :ok <- authorize(directory, grant),
         :ok <- resolve(directory, grant),
         result = read.(grant, request),
         {:ok, envelope} <- Request.verify(result, grant.binding, request, directory.policy),
         :ok <- resolve(directory, grant),
         :ok <- authorize(directory, grant) do
      {:ok, envelope}
    end
  end

  defp authorize(directory, %{binding: binding} = grant) do
    with {:ok, principal} <- directory.principal.(binding),
         {:ok, ^grant} <-
           TenantGrant.read(
             directory.policy,
             directory.active.(),
             binding,
             principal,
             directory.clock.()
           ) do
      :ok
    else
      {:error, :store_unavailable} = error -> error
      _ -> {:error, :forbidden}
    end
  end

  defp resolve(directory, grant) do
    scope = Registration.scope(grant.policy, grant.binding.account_id)
    id = grant.binding.runtime_id

    case directory.store.fetch.(scope, id) do
      {:ok, %{runtime_id: ^id} = row} ->
        with :ok <- Registration.check(row, scope, directory.clock.()),
             do: require_route(directory, row)

      :not_found ->
        {:error, :not_found}

      _ ->
        {:error, :store_unavailable}
    end
  end

  defp require_route(directory, row) do
    if reachable?(directory, row), do: :ok, else: {:error, :node_unavailable}
  end

  defp reachable?(%{runtime_id: id, release_id: release}, %{runtime_id: id} = row),
    do: row.release_id == release

  defp reachable?(%{transport: transport}, row) do
    Forward.enabled?(transport) and transport.reachable?.(row.runtime_id) === true
  end

  defp bounded(directory, fun) do
    ms = Policy.limits(directory.policy).node_ms
    deadline = System.monotonic_time(:millisecond) + ms
    reply = Process.alias([:reply])
    {pid, ref} = spawn_monitor(fn -> work(reply, deadline, fun) end)

    receive do
      {^reply, result} ->
        Process.demonitor(ref, [:flush])
        if remaining(deadline) > 0, do: result, else: {:error, :deadline}

      {:DOWN, ^ref, :process, ^pid, reason} ->
        Process.unalias(reply)
        if reason == :killed, do: {:error, :deadline}, else: {:error, :node_unavailable}
    after
      remaining(deadline) ->
        Process.unalias(reply)
        Process.exit(pid, :kill)
        Process.demonitor(ref, [:flush])

        receive do
          {^reply, _} -> :ok
        after
          0 -> :ok
        end

        {:error, :deadline}
    end
  end

  defp remaining(deadline), do: max(0, deadline - System.monotonic_time(:millisecond))

  defp work(reply, deadline, fun) do
    {:ok, timer} = :timer.kill_after(remaining(deadline))
    result = safely(fun)
    :timer.cancel(timer)
    send(reply, {reply, result})
  end

  defp safely(fun) do
    fun.()
  catch
    _, _ -> {:error, :node_unavailable}
  end
end
