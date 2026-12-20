defmodule GoodBase.Horde.Registry do
  @moduledoc """
  Cluster-wide distributed process registry backed by `Horde.Registry`.

  Uses unique keys and `members: :auto` to track visible BEAM nodes via Horde's
  node listener. Register processes with `GoodBase.Horde.via/1` or
  `GoodBase.Horde.via/2`.
  """

  use Horde.Registry

  alias GoodBase.Horde, as: BaseHorde

  @doc "Starts the distributed registry."
  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts \\ []) do
    Horde.Registry.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  @spec init(keyword()) :: term()
  def init(opts) do
    [members: :auto]
    |> Keyword.merge(BaseHorde.registry_options())
    |> Keyword.merge(opts)
    |> Keyword.put(:keys, :unique)
    |> Horde.Registry.init()
  end
end
