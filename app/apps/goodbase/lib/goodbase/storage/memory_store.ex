defmodule GoodBase.Storage.MemoryStore do
  @moduledoc """
  Lightweight ETS-backed object store used by `GoodBase.Storage.Backends.Memory`
  in tests so `async: true` suites never write to disk or hit the network.
  """

  use GenServer

  @table __MODULE__

  @doc "Starts the memory store process owning the ETS table."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc "Stores binary `content` and `meta` under `key`."
  @spec put(String.t(), binary(), map()) :: :ok
  def put(key, content, meta \\ %{}) when is_binary(key) and is_binary(content) do
    ensure_table()
    true = :ets.insert(@table, {key, content, meta})
    :ok
  end

  @doc "Fetches `{:ok, content, meta}` for `key`, or `{:error, :not_found}`."
  @spec get(String.t()) :: {:ok, binary(), map()} | {:error, :not_found}
  def get(key) when is_binary(key) do
    case :ets.whereis(@table) do
      :undefined ->
        {:error, :not_found}

      table ->
        case :ets.lookup(table, key) do
          [{^key, content, meta}] -> {:ok, content, meta}
          [] -> {:error, :not_found}
        end
    end
  end

  @doc "Deletes `key` from the memory store."
  @spec delete(String.t()) :: :ok
  def delete(key) when is_binary(key) do
    case :ets.whereis(@table) do
      :undefined -> :ok
      table -> :ets.delete(table, key)
    end

    :ok
  end

  @doc "Removes all objects from the memory store."
  @spec reset() :: :ok
  def reset do
    case :ets.whereis(@table) do
      :undefined -> :ok
      table -> :ets.delete_all_objects(table)
    end

    :ok
  end

  @doc "Lists all stored keys."
  @spec keys() :: [String.t()]
  def keys do
    case :ets.whereis(@table) do
      :undefined -> []
      table -> table |> :ets.tab2list() |> Enum.map(&elem(&1, 0))
    end
  end

  defp ensure_table do
    case :ets.whereis(@table) do
      :undefined ->
        raise RuntimeError,
              "GoodBase.Storage.MemoryStore is not running; ensure it is started in supervision"

      _table ->
        :ok
    end
  end

  @impl true
  def init(_opts) do
    :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    {:ok, nil}
  end
end
