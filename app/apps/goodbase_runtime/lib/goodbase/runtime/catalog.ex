defmodule GoodBase.Runtime.Catalog do
  @moduledoc """
  Generation-local provider catalog. Startup validates trusted registrations
  once. Detail callbacks run independently of the catalog process.
  """

  use GenServer

  alias GoodBase.Runtime.Contract.Fields
  alias GoodBase.Runtime.Provider
  alias GoodBase.Runtime.Providers.{Core, Web}

  @builtins [core: Core, web: Web]
  @max_providers 16
  @max_components 64

  @doc "Start the catalog with optional explicit name, extra_providers and providers."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc "Count the validated descriptors without sampling any providers."
  @spec count(GenServer.server()) :: non_neg_integer()
  def count(server \\ __MODULE__), do: GenServer.call(server, :count)

  @doc "Read the descriptor list or a single component using the trusted dispatch context."
  @spec handle(map(), String.t(), map(), GenServer.server()) ::
          {:ok, map(), list()} | {:error, atom()}
  def handle(ctx, operation, params, server \\ __MODULE__) do
    timeout = ctx.deadline_ms - System.monotonic_time(:millisecond)

    if timeout > 0 do
      read(server, operation, params, ctx, timeout)
    else
      {:error, :timeout}
    end
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, _ -> {:error, :unavailable}
  end

  defp read(server, "components", _, _, timeout) do
    {:ok, GenServer.call(server, :list, timeout), []}
  end

  defp read(server, "component", %{"id" => id}, ctx, timeout) do
    case GenServer.call(server, {:lookup, id}, timeout) do
      nil -> {:error, :unknown_component}
      {module, descriptor} -> Provider.read(module, descriptor, id, ctx)
    end
  end

  @impl true
  def init(opts) do
    extras =
      Keyword.get_lazy(opts, :extra_providers, fn ->
        Application.get_env(:goodbase_runtime, :extra_providers, [])
      end)

    providers =
      Keyword.get_lazy(opts, :providers, fn ->
        :goodbase_runtime
        |> Application.get_env(GoodBase.Runtime, [])
        |> Keyword.get(:providers, [])
      end)

    with true <- Fields.list?(extras, @max_providers, &registration?/1),
         true <- Fields.list?(providers, @max_providers, &registration?/1),
         entries =
           @builtins ++ Enum.reject(extras, fn {_, module} -> module == false end) ++ providers,
         true <- length(entries) <= @max_providers,
         true <- Enum.uniq_by(entries, &elem(&1, 0)) == entries,
         index when is_map(index) <- Enum.reduce_while(entries, %{}, &register/2) do
      rows = index |> Enum.map(&public_descriptor/1) |> Enum.sort_by(& &1["id"])
      list = %{"components" => rows, "returned" => length(rows), "total" => length(rows)}
      {:ok, %{index: index, list: list}}
    else
      _ -> {:stop, :invalid_catalog}
    end
  catch
    _, _ -> {:stop, :invalid_catalog}
  end

  @impl true
  def handle_call(:count, _, state), do: {:reply, map_size(state.index), state}
  def handle_call(:list, _, state), do: {:reply, state.list, state}
  def handle_call({:lookup, id}, _, state), do: {:reply, Map.get(state.index, id), state}

  defp registration?({namespace, module}) when is_atom(namespace) and is_atom(module) do
    namespace not in [:core, :web, :runtime] and module not in [Core, Web] and
      Fields.name?(Atom.to_string(namespace))
  end

  defp registration?(_), do: false

  defp register({namespace, module}, index) do
    with {:ok, rows} <- Provider.descriptors(module, @max_components - map_size(index)),
         true <- Enum.uniq_by(rows, & &1.key) == rows do
      updated =
        Enum.reduce(rows, index, fn row, acc ->
          Map.put(acc, Atom.to_string(namespace) <> "." <> row.key, {module, row})
        end)

      {:cont, updated}
    else
      _ -> {:halt, :invalid}
    end
  end

  defp public_descriptor({id, {_, descriptor}}) do
    metrics =
      Map.new(descriptor.metrics, fn {name, unit} ->
        {Atom.to_string(name), Atom.to_string(unit)}
      end)

    %{"id" => id, "metrics" => metrics}
  end
end
