defmodule GoodBase.Issues.TestHeartbeatWorker do
  @moduledoc false
  use GenServer

  def start_link(opts \\ []) do
    reply = Keyword.get(opts, :reply, :ok)
    GenServer.start_link(__MODULE__, reply, name: Keyword.get(opts, :name))
  end

  def healthy_mfa, do: :ok
  def unhealthy_mfa, do: {:error, :db_down}
  def slow_mfa, do: Process.sleep(2_000)

  @impl true
  def init(reply), do: {:ok, reply}

  @impl true
  def handle_call(:ping, _from, reply), do: {:reply, reply, reply}

  def handle_call(:hang, _from, state) do
    Process.sleep(2_000)
    {:reply, :ok, state}
  end
end
