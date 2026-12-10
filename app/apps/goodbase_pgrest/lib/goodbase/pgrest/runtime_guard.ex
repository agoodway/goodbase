defmodule GoodBase.PgRest.RuntimeGuard do
  @moduledoc false

  use GenServer

  alias GoodBase.PgRest.Config

  @doc false
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts)
  end

  @impl true
  def init(_opts) do
    Process.flag(:trap_exit, true)
    Config.refresh!()
    {:ok, %{}}
  end

  @impl true
  def terminate(_reason, _state) do
    Config.clear!()
    :ok
  end
end
