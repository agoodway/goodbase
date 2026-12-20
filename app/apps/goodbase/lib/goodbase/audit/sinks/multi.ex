defmodule GoodBase.Audit.Sinks.Multi do
  @moduledoc """
  Fans out audit entries, enqueuing one independent job per asynchronous sink.

  A synchronous sink may export `audit_database_local?/0` returning `true` to
  certify that its only effects are writes on the caller's GoodBase.Repo
  connection. An async sink only enqueues here. Its delivery stays in PgFlow.
  """
  alias GoodBase.Audit
  alias GoodBase.Audit.Sinks.GoodAudit
  alias GoodBase.DomainExtensions
  alias GoodBase.Hooks
  alias GoodBase.Hooks.{Context, Definition, Dispatcher, Handler, Runtime}
  alias GoodBase.Repo

  defmodule Action do
    @moduledoc "Private host action for a single ordered group. Audit data stays in the caller."
    @behaviour Hooks.Source
    @behaviour Hooks.Provider
    @behaviour Hooks.Callback
    @key "audit.sinks.deliver"

    @impl Hooks.Source
    def hooks do
      [%Definition{key: @key, version: 1, scope: :installation, kind: :action, input: %{}}]
    end

    @impl Hooks.Provider
    def handlers do
      [%Handler{key: @key, version: 1, kind: :action, id: "audit.sinks", callback: __MODULE__}]
    end

    @impl Hooks.Callback
    def call(%{key: @key}, %{}), do: Process.delete(__MODULE__).()
  end

  @key hd(Action.hooks()).key
  @runtime Runtime.build!(sources: [Action], providers: [Action])

  @doc "All configured audit sinks, including disabled sinks."
  @spec sinks() :: [module()]
  def sinks, do: DomainExtensions.entries(Audit, :sinks, :extra_audit_sinks, [GoodAudit])

  @doc "Checks sink callbacks and delivery modes."
  @spec validate!() :: :ok
  def validate! do
    DomainExtensions.validate!(sinks(), Audit.Sink)

    Enum.each(sinks(), fn sink ->
      unless sink.mode() in [:sync, :async],
        do: raise(ArgumentError, "invalid mode for #{inspect(sink)}")
    end)
  end

  @doc "Dispatches to the selected sinks or raises to abort the calling transaction."
  @spec deliver([module()], map()) :: :ok
  def deliver([], _entry), do: :ok

  def deliver(sinks, entry) do
    if Repo.managed_transaction?() do
      plan = Enum.map(sinks, &{&1, &1.mode()})

      if Enum.all?(plan, &local?/1) do
        run_action(plan, entry)
      else
        dispatch(plan, entry)
      end
    else
      dispatch(Stream.map(sinks, &{&1, &1.mode()}), entry)
    end
  end

  defp local?({_, :async}) do
    repo = :persistent_term.get({PgFlow, :repo}, nil) || Application.get_env(:pgflow, :repo)
    repo == Repo
  end

  defp local?({sink, :sync}) do
    function_exported?(sink, :audit_database_local?, 0) and sink.audit_database_local?() == true
  end

  defp run_action(plan, entry) do
    previous = Process.put(Action, fn -> dispatch(plan, entry) end)

    try do
      :ok = Dispatcher.action(@runtime, Context.installation!(nil), @key, %{})
    after
      if previous, do: Process.put(Action, previous), else: Process.delete(Action)
    end
  end

  defp dispatch(plan, entry) do
    Enum.each(plan, fn
      {sink, :sync} -> deliver_sync(sink, entry)
      {sink, :async} -> enqueue(sink, entry)
    end)
  end

  defp deliver_sync(sink, entry) do
    case sink.deliver(entry) do
      :ok -> :ok
      {:error, _} -> raise "audit log entry not delivered to #{inspect(sink)}"
    end
  end

  defp enqueue(sink, entry) do
    case PgFlow.enqueue(Audit.DeliverJob, %{"entry" => entry, "sink" => Atom.to_string(sink)}) do
      {:ok, _} -> :ok
      {:error, _} -> raise "audit log entry not enqueued for #{inspect(sink)}"
    end
  end
end
