defmodule GoodBase.AdvisoryLock do
  @moduledoc """
  One run at a time across nodes, for background work: a Postgres session
  advisory lock held on one checked-out connection, so it needs no open
  transaction and a lost connection frees it.

  The key is `hashtext(name)`. Nodes on different releases exclude each other
  by it during a rolling deploy, so neither the key nor a name in use may
  change.
  """

  require Logger

  alias GoodBase.Repo

  @doc """
  Runs `fun` while holding the lock `name`, and returns `{:ok, result}`.

  Returns `:locked` when another session holds the lock, and
  `{:error, exception}` when the lock query failed. `fun` did not run in
  either case. An exception from `fun` propagates after the unlock. Failing to
  check out a connection raises `DBConnection.ConnectionError`.

  The connection, and so the lock, is kept for as long as `fun` runs: the
  repo's `:timeout` still limits each query but not the whole run. The caller
  bounds the run, for example with a job timeout.

  Do not call this inside a transaction. If the transaction aborts, the unlock
  fails and the pooled connection keeps the lock, so later runs find it taken.
  A failed unlock logs a warning and leaves the outcome of `fun` as it was.
  """
  @spec try_run(String.t(), (-> result)) :: {:ok, result} | :locked | {:error, Exception.t()}
        when result: term()
  def try_run(name, fun) when is_binary(name) and is_function(fun, 0) do
    Repo.checkout(
      fn ->
        case Repo.query("SELECT pg_try_advisory_lock(hashtext($1))", [name]) do
          {:ok, %{rows: [[true]]}} ->
            try do
              {:ok, fun.()}
            after
              unlock(name)
            end

          {:ok, _taken} ->
            :locked

          {:error, exception} ->
            {:error, exception}
        end
      end,
      timeout: :infinity
    )
  end

  # Never raises: that would replace the result or exception of work already
  # done. The warning omits the error, which could carry data.
  defp unlock(name) do
    case Repo.query("SELECT pg_advisory_unlock(hashtext($1))", [name]) do
      {:ok, %{rows: [[true]]}} ->
        :ok

      _not_released ->
        Logger.warning(
          "advisory lock #{inspect(name)} was not released by its run; " <>
            "if its connection stays open, later runs are skipped"
        )
    end
  end
end
