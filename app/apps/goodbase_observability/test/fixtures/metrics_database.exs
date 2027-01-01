defmodule GoodBase.Observability.MetricsDatabase do
  @moduledoc """
  A throwaway metrics database in `:database` mode with the observability
  schema migrated, and helpers that write rows in the collector's format.
  Call `start!/0` from `setup_all`; the database is dropped after the suite.
  """
  import ExUnit.Callbacks

  alias GoodBase.Observability
  alias GoodBase.Observability.{Repo, Storage}

  @schema "goodbase_observability"

  defmodule Orders do
    @moduledoc "A second feature, so tests can tell one operation from another."
    @behaviour GoodBase.Features.Source
    @impl true
    def feature do
      %{
        id: "orders",
        units: [
          %{
            id: "orders.checkout",
            name: "Place an order",
            operations: [{"orders.checkout", 2}],
            outcomes: %{success: "the order belongs to the account"}
          }
        ]
      }
    end
  end

  def start! do
    %{database: database, id: id, epoch: epoch} = database!()
    put_env(Observability, storage: :database, target_id: id, epoch: epoch, enabled: false)
    put_env(Repo, url: url(database), pool_size: 2)

    unless :persistent_term.get({__MODULE__, :migrated}, false) do
      path = Application.app_dir(:goodbase_observability, "priv/observability/migrations")

      {:ok, _, _} =
        Ecto.Migrator.with_repo(Repo, fn repo ->
          Ecto.Migrator.run(repo, path, :up, all: true, prefix: @schema, log: false)
        end)

      :persistent_term.put({__MODULE__, :migrated}, true)
    end

    start_supervised!({Observability, %{}})
    wait_until_ready(50)
    %{epoch: Ecto.UUID.dump!(epoch)}
  end

  # One database for the whole suite, dropped when it ends.
  defp database! do
    case :persistent_term.get(__MODULE__, nil) do
      nil ->
        database = "goodbase_observability_#{System.unique_integer([:positive])}"
        id = Ecto.UUID.generate()
        epoch = Ecto.UUID.generate()
        admin(&Postgrex.query!(&1, "CREATE DATABASE #{database}", []))

        ExUnit.after_suite(fn _ ->
          admin(
            &Postgrex.query!(&1, "DROP DATABASE IF EXISTS #{database} WITH (FORCE)", [],
              timeout: 90_000
            )
          )
        end)

        connect(database, fn conn ->
          Postgrex.query!(conn, "CREATE SCHEMA #{@schema}", [])
          Postgrex.query!(conn, "COMMENT ON SCHEMA #{@schema} IS '#{@schema}:#{id}:#{epoch}'", [])
        end)

        db = %{database: database, id: id, epoch: epoch}
        :persistent_term.put(__MODULE__, db)
        db

      db ->
        db
    end
  end

  @doc "Deletes every row the tests wrote."
  def reset! do
    Repo.query!("""
    TRUNCATE #{@schema}.minutes, #{@schema}.invalidations, #{@schema}.receipts, #{@schema}.collectors
    """)

    Repo.query!("UPDATE #{@schema}.capacity SET minute_rows = 0, last_cleanup_at = NULL")
    Repo.query!("UPDATE #{@schema}.capacity SET live_bytes = 0")
  end

  @doc "Registers a collector of `build` on `node` and returns its id."
  def collector(epoch, build, node) do
    id = Ecto.UUID.bingenerate()

    Repo.insert_all(
      "collectors",
      [
        %{
          epoch: epoch,
          collector_id: id,
          node_id: node,
          boot_id: Ecto.UUID.bingenerate(),
          build_id: build,
          rollout_id: "test"
        }
      ],
      prefix: @schema
    )

    id
  end

  @doc """
  Writes one collector minute in the agreed format: a heartbeat for every
  observed `{name, revision}`, and an operation row per outcome above zero.
  Calls are `{key, outcome, count, bin}`, every call timed in that bin.
  """
  def minute(epoch, collector, at, observed, calls \\ [], opts \\ []) do
    base = %{epoch: epoch, minute: at, collector_id: collector, layout: 1}

    beats =
      for {name, revision} <- observed do
        Map.merge(base, %{
          metric: "heartbeat",
          subject: name,
          revision: revision,
          outcome: "unknown",
          partial: Keyword.get(opts, :partial, false)
        })
      end

    rows =
      for {{name, revision}, outcome, count, bin} <- calls do
        Map.merge(base, %{
          metric: "operation",
          subject: name,
          revision: revision,
          outcome: Atom.to_string(outcome),
          count: count,
          timed_count: count,
          sum_us: count,
          bins: List.replace_at(List.duplicate(0, 61), bin, count)
        })
      end

    Repo.insert_all("minutes", beats ++ rows, prefix: @schema)
  end

  @doc "The database's current UTC minute."
  def current_minute do
    [[minute]] = Repo.query!("SELECT date_trunc('minute', now(), 'UTC')").rows
    minute
  end

  defp wait_until_ready(0), do: raise("observability storage did not become ready")

  defp wait_until_ready(n) do
    unless Storage.repo() do
      Process.sleep(100)
      wait_until_ready(n - 1)
    end
  end

  defp put_env(key, value) do
    old = Application.fetch_env(:goodbase_observability, key)
    Application.put_env(:goodbase_observability, key, value)

    on_exit(fn ->
      case old do
        {:ok, old} -> Application.put_env(:goodbase_observability, key, old)
        :error -> Application.delete_env(:goodbase_observability, key)
      end
    end)
  end

  defp url(database) do
    config = GoodBase.Repo.config()
    password = URI.encode_www_form(to_string(config[:password]))
    host = config[:hostname] || "localhost"
    port = config[:port] || 5432
    "postgres://#{config[:username]}:#{password}@#{host}:#{port}/#{database}"
  end

  defp admin(fun), do: connect("postgres", fun)

  defp connect(database, fun) do
    opts =
      GoodBase.Repo.config()
      |> Keyword.take([:hostname, :port, :username, :password, :socket_dir])
      |> Keyword.put(:database, database)

    {:ok, conn} = Postgrex.start_link(opts)

    try do
      fun.(conn)
    after
      GenServer.stop(conn)
    end
  end
end
