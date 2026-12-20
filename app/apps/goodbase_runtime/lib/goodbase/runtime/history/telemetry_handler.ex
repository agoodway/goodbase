defmodule GoodBase.Runtime.History.TelemetryHandler do
  @moduledoc "One subscription to the public terminal events of the observation adapters."
  alias GoodBase.Runtime.History.{Capture, Projection, Store}
  alias GoodBase.Runtime.Observation.Emitter.Adapter

  @doc "Exact names advertised by the recorder."
  @spec events() :: [binary()]
  def events, do: Store.events()

  @doc "Subscribes only to registered history names present in the observation vocabulary."
  @spec attach(:ets.tid()) :: :ok | {:error, atom()}
  def attach(table) do
    sources = Adapter.sources(%{domains: %{}, render: %{}, repo: true, jobs: true})

    names =
      for {_family, group} <- sources, name <- group, Enum.join(name, ".") in events(), do: name

    :telemetry.attach_many(__MODULE__, names, &__MODULE__.handle_event/4, table)
  end

  @doc "Project in the emitting process, without recording raw event metadata."
  @spec handle_event([atom()], map(), map(), :ets.tid()) :: :ok
  def handle_event(name, measurements, meta, table) do
    Capture.emit(table, fn -> Projection.telemetry(Enum.join(name, "."), measurements, meta) end)
  end
end
