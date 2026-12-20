defmodule GoodBase.Workloads.Discovery do
  @moduledoc """
  Discovers processes that explicitly advertise a workload when ready.

  An application and each of its named workloads are separate groups.
  Membership ends when the provider exits. A replacement must register again.

  Subscriptions return a snapshot and deliver subsequent changes to the caller
  as `{ref, :join, key, pids}` or `{ref, :leave, key, pids}`. Each change may
  include multiple providers. OTP removes subscriptions when the caller exits.
  """

  @type key :: atom() | {atom(), atom()}

  @doc "Starts the dedicated workload process group scope under a supervisor."
  @spec child_spec([]) :: Supervisor.child_spec()
  def child_spec([]), do: %{id: __MODULE__, start: {:pg, :start_link, [__MODULE__]}}

  @doc "Subscribes to all workloads and returns their visible providers by key."
  @spec subscribe() :: {reference(), %{optional(key()) => [pid()]}}
  def subscribe, do: :pg.monitor_scope(__MODULE__)

  @doc "Subscribes to one exact workload and returns its visible providers."
  @spec subscribe(key()) :: {reference(), [pid()]}
  def subscribe(key), do: :pg.monitor(__MODULE__, key)

  @doc "Stops a subscription and flushes its pending events from the caller's mailbox."
  @spec unsubscribe(reference()) :: :ok | false
  def unsubscribe(ref), do: :pg.demonitor(__MODULE__, ref)

  @doc "Advertises the calling process once for this workload."
  @spec register(key()) :: :ok
  def register(key) do
    unless self() in :pg.get_local_members(__MODULE__, key) do
      :pg.join(__MODULE__, key, self())
    end

    :ok
  end

  @doc "Withdraws only the calling process's advertisement, if present."
  @spec unregister(key()) :: :ok
  def unregister(key) do
    :pg.leave(__MODULE__, key, self())
    :ok
  end

  @doc "Returns whether any process on this node advertises the workload."
  @spec registered?(key()) :: boolean()
  def registered?(key), do: :pg.get_local_members(__MODULE__, key) != []

  @doc "Returns whether any visible node has a provider, including this node."
  @spec available?(key()) :: boolean()
  def available?(key), do: members(key) != []

  @doc "Lists visible provider processes for this workload."
  @spec members(key()) :: [pid()]
  def members(key), do: :pg.get_members(__MODULE__, key)

  @doc "Lists distinct nodes with visible providers for this workload."
  @spec nodes(key()) :: [node()]
  def nodes(key), do: key |> members() |> Enum.map(&node/1) |> Enum.uniq()
end
