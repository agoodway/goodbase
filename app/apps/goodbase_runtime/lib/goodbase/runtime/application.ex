defmodule GoodBase.Runtime.Application do
  @moduledoc "Single Runtime tree shared by umbrella startup and native installation."

  use Application
  alias GoodBase.Runtime

  @impl true
  def start(_type, _args), do: start_link([])

  @doc false
  def child_spec(context) do
    %{id: __MODULE__, type: :supervisor, start: {__MODULE__, :start_link, [context]}}
  end

  @doc false
  def start_link(_context) do
    Supervisor.start_link(children(), strategy: :one_for_one, name: Runtime.Supervisor)
  end

  @doc false
  def children do
    case Runtime.Local.environment() do
      :dev ->
        if Application.get_env(:goodbase_runtime, :local_enabled) == true,
          do: Runtime.Development.children(),
          else: []

      :prod ->
        Runtime.Production.children()

      :test ->
        []
    end
  end
end
