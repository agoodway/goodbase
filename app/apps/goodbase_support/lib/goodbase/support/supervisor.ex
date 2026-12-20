defmodule GoodBase.Support.Supervisor do
  @moduledoc "Node-local responder services shared by both distribution modes."
  use Supervisor

  @doc false
  def start_link(context), do: Supervisor.start_link(__MODULE__, context, name: __MODULE__)

  @impl true
  def init(context) do
    workers =
      if context == :umbrella, do: GoodBase.Support.Application.reminder_workers(), else: []

    children = [
      GoodBase.Support.Identity,
      {Registry, keys: :unique, name: GoodBase.Support.ResponderRegistry},
      {Task.Supervisor, name: GoodBase.Support.ResponderTaskSupervisor}
    ]

    Supervisor.init(children ++ workers, strategy: :one_for_one)
  end
end
