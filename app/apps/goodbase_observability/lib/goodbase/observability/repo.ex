defmodule GoodBase.Observability.Repo do
  @moduledoc "Dedicated metrics pool. Never part of the host's ecto_repos."
  use Ecto.Repo, otp_app: :goodbase_observability, adapter: Ecto.Adapters.Postgres

  alias GoodBase.Observability.Storage

  @connection ~w(hostname port username password database socket socket_dir socket_options ssl parameters endpoints)a

  @doc false
  @spec validate(atom()) :: :ok | :error
  def validate(mode),
    do: if(match?({:ok, %{mode: ^mode}}, Storage.config()), do: :ok, else: :error)

  @doc "Captures the connection at supervisor startup without putting credentials in child reports."
  @spec runtime_options(:pool | :database) :: keyword()
  def runtime_options(mode) do
    config = config!(mode)
    connection = connection(config)
    [pinned: fn -> connection end, pool_size: config.pool_size]
  end

  @impl true
  def init(_, config) do
    {pinned, config} = Keyword.pop(config, :pinned)
    connection = if pinned, do: pinned.(), else: connection(config!(nil))

    {:ok,
     config
     |> Keyword.drop([:url | @connection])
     |> Keyword.merge(connection)
     |> Keyword.merge(
       telemetry_prefix: [:goodbase_observability, :repo],
       backoff_min: 1_000,
       backoff_max: 30_000,
       log: false
     )}
  end

  defp config!(mode) do
    case Storage.config() do
      {:ok, %{repo: __MODULE__, mode: found} = config} when mode in [nil, found] -> config
      _ -> raise ArgumentError, "invalid observability database configuration"
    end
  end

  defp connection(%{mode: :pool}), do: Keyword.take(GoodBase.Repo.config(), @connection)
  defp connection(%{mode: :database, connection: connection}), do: connection
end
