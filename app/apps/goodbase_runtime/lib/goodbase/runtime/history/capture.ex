defmodule GoodBase.Runtime.History.Capture do
  @moduledoc "Owns development history handlers and invalidates their sinks on generation exit."
  use GenServer
  alias GoodBase.Runtime.History.{LoggerHandler, Store, TelemetryHandler}

  @doc "Starts one attachment owner for the local generation."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Guards synchronous callbacks against recursion, shutdown races and projection errors."
  @spec emit(:ets.tid(), (-> term())) :: :ok
  def emit(table, project) do
    unless Process.get(__MODULE__) do
      Process.put(__MODULE__, true)

      try do
        sink = :ets.lookup_element(table, :sink, 2)
        with {:ok, row} <- project.(), do: sink.(row)
      catch
        _, _ -> :ok
      after
        Process.delete(__MODULE__)
      end
    end

    :ok
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    table = :ets.new(__MODULE__, [:protected, read_concurrency: true])
    :ets.insert(table, {:sink, Keyword.get(opts, :sink, &Store.offer/1)})
    attach = Keyword.get(opts, :attach, &TelemetryHandler.attach/1)
    detach()

    with :ok <- :logger.add_handler(LoggerHandler, LoggerHandler, %{config: table}),
         :ok <- attach.(table) do
      {:ok, table}
    else
      _ -> unavailable()
    end
  catch
    _, _ -> unavailable()
  end

  defp unavailable do
    detach()
    {:stop, :capture_unavailable}
  end

  @impl true
  def terminate(_, table) do
    :ets.delete(table)
    detach()
  end

  defp detach do
    :logger.remove_handler(LoggerHandler)
    :telemetry.detach(TelemetryHandler)
    :ok
  end
end
