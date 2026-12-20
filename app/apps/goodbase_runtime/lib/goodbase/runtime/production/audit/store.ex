defmodule GoodBase.Runtime.Production.Audit.Store do
  @moduledoc "Internal ledger persistence with SQL logging and query telemetry suppressed."

  require Logger
  alias GoodBase.Repo
  alias GoodBase.Runtime.Production.Storage.AccessEvent

  @opts [log: false, telemetry_event: nil, timeout: 500]
  @budget 1_073_741_824

  @doc "Raise a constant local alarm without request metadata."
  def unavailable do
    alarm(:error, "Runtime audit unavailable")
    {:error, :audit_unavailable}
  end

  defp alarm(level, message) do
    metadata = Logger.metadata()

    try do
      Logger.reset_metadata()
      Logger.log(level, message)
    after
      Logger.reset_metadata(metadata)
    end
  end

  @doc "Commit a read event independently before proceeding."
  def commit(row) do
    if Repo.in_transaction?() do
      unavailable()
    else
      transaction(fn -> append(row) end)
    end
  end

  @doc "Run ledger work with a bounded timeout and normalize storage failures."
  def transaction(fun, timeout \\ 500) do
    case Repo.transact(fn -> {:ok, fun.()} end, Keyword.put(@opts, :timeout, timeout)) do
      {:ok, result} -> result
      _ -> unavailable()
    end
  catch
    _, _ -> unavailable()
  end

  @doc "Probe writes in a disposable savepoint."
  def probe(row) do
    Repo.query!("SAVEPOINT runtime_audit_probe", [], @opts)
    append(row)
    Repo.query!("ROLLBACK TO SAVEPOINT runtime_audit_probe", [], @opts)
    Repo.query!("RELEASE SAVEPOINT runtime_audit_probe", [], @opts)
    :ok
  end

  @doc "Insert a projected event inside an existing transaction."
  def append(row), do: append_all([row])

  @doc "Charge a bounded batch inside the caller's transaction."
  def append_all([]), do: :ok

  def append_all(rows) when length(rows) <= 100 do
    count = length(rows)
    lock!()
    capacity!()
    {^count, _} = Repo.insert_all(AccessEvent, rows, @opts)
    capacity!()
  end

  @doc "Serialize ledger growth against concurrent writes."
  def lock! do
    true = Repo.in_transaction?()

    Repo.query!(
      "SELECT pg_advisory_xact_lock(hashtextextended('runtime_access_events', 0))",
      [],
      @opts
    )
  end

  @doc "Measure physical storage including all leaf indexes and TOAST."
  def capacity! do
    [[bytes]] =
      Repo.query!(
        """
        SELECT sum(pg_total_relation_size(relid))::bigint
        FROM pg_partition_tree('runtime_access_events') WHERE isleaf
        """,
        [],
        @opts
      ).rows

    check_capacity!(bytes)
  end

  @doc "Enforce the 1 GiB ceiling and alert at 80 percent."
  def check_capacity!(bytes) do
    cond do
      not is_integer(bytes) or bytes >= @budget -> raise "Runtime audit capacity exhausted"
      bytes * 5 >= @budget * 4 -> alarm(:warning, "Runtime audit capacity at or above 80%")
      true -> :ok
    end
  end
end
