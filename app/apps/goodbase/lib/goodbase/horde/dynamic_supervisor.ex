defmodule GoodBase.Horde.DynamicSupervisor do
  @moduledoc """
  Cluster-wide distributed dynamic supervisor backed by `Horde.DynamicSupervisor`.

  Distributes child processes across available cluster nodes and restarts them
  on surviving nodes when a node leaves the cluster. Uses `members: :auto` to
  track visible BEAM nodes automatically.

  Enforces the optional `:allowed_modules` allowlist configured under
  `config :goodbase, GoodBase.Horde`.
  """

  use Horde.DynamicSupervisor

  require Logger

  alias GoodBase.Horde, as: BaseHorde

  @doc "Starts the distributed dynamic supervisor."
  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts \\ []) do
    Horde.DynamicSupervisor.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  @spec init(keyword()) :: term()
  def init(opts) do
    [members: :auto]
    |> Keyword.merge(BaseHorde.supervisor_options())
    |> Keyword.merge(opts)
    |> Keyword.put(:strategy, :one_for_one)
    |> Horde.DynamicSupervisor.init()
  end

  @doc """
  Starts a child process after checking its module against `:allowed_modules`.

  Returns `{:error, :module_not_allowed}` when `:allowed_modules` is non-empty
  and the child spec's module is not in the list.
  """
  @spec start_child(BaseHorde.child_spec()) ::
          DynamicSupervisor.on_start_child() | {:error, :module_not_allowed}
  def start_child(child_spec) do
    if allowed_module?(child_spec) do
      Horde.DynamicSupervisor.start_child(__MODULE__, child_spec)
    else
      {:error, :module_not_allowed}
    end
  end

  @doc """
  Returns whether `child_spec` is permitted by `:allowed_modules`.

  Always returns `true` when `:allowed_modules` is empty.
  """
  @spec allowed_module?(term()) :: boolean()
  def allowed_module?(child_spec) do
    case BaseHorde.allowed_modules() do
      [] -> true
      modules -> extract_module(child_spec) in modules
    end
  end

  defp extract_module(%{start: {mod, _, _}}) when is_atom(mod) and mod not in [nil, true, false],
    do: mod

  defp extract_module({mod, _arg}) when is_atom(mod) and mod not in [nil, true, false], do: mod
  defp extract_module(mod) when is_atom(mod) and mod not in [nil, true, false], do: mod

  defp extract_module(other) do
    Logger.warning(
      "GoodBase.Horde.DynamicSupervisor: unable to extract module from child spec: #{inspect(other)}"
    )

    nil
  end
end
