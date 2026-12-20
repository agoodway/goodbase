defmodule GoodBase.Analytics.IdentityOwner do
  @moduledoc "Owns the installation's identity handlers even on producer-only nodes."
  use GenServer
  alias GoodBase.Analytics.Identity

  @doc false
  def start_link(_), do: GenServer.start_link(__MODULE__, [], name: __MODULE__)

  @impl true
  def init(_) do
    Process.flag(:trap_exit, true)
    # An untrappable exit leaves the static handler in telemetry's table.
    :telemetry.detach(Identity)
    if Identity.enabled?(), do: :ok = Identity.attach()
    {:ok, nil}
  end

  @impl true
  def terminate(_, _) do
    :telemetry.detach(Identity)
    :ok
  end
end
