defmodule GoodBase.AdvisoryLockTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Ecto.Adapters.SQL.Sandbox
  alias GoodBase.{AdvisoryLock, Repo}

  @try_lock "SELECT pg_try_advisory_lock(hashtext('abs_lock'))"
  @unlock "SELECT pg_advisory_unlock(hashtext('abs_lock'))"

  setup do
    other = start_supervised!({Postgrex, Keyword.drop(Repo.config(), [:pool, :pool_size])})
    %{other: other}
  end

  # A pooled connection outside the sandbox, as in production. It stays open
  # afterwards, so a lock left behind is not freed by a disconnect.
  defp unboxed(fun), do: Sandbox.unboxed_run(Repo, fun)

  defp query(conn, sql) do
    %{rows: [[result]]} = Postgrex.query!(conn, sql, [])
    result
  end

  # Gives the lock back at once: the next test must not wait for a disconnect.
  defp free?(conn), do: query(conn, @try_lock) and query(conn, @unlock)

  test "returns the function's result and holds the lock only while it runs", %{other: other} do
    unboxed(fn ->
      assert {:ok, {:taken_elsewhere, false}} =
               AdvisoryLock.try_run("abs_lock", fn ->
                 {:taken_elsewhere, query(other, @try_lock)}
               end)

      assert free?(other)
    end)
  end

  test "keeps the lock when a run outlasts the repo's connection timeout", %{other: other} do
    # A second instance of the repo, with the production pool and a short limit.
    opts = [name: nil, pool: DBConnection.ConnectionPool, pool_size: 1, timeout: 200]
    repo = start_supervised!({Repo, opts})
    # Set for this process only, which ends with the test.
    Repo.put_dynamic_repo(repo)

    assert {:ok, {:taken_elsewhere, false, %{rows: [[1]]}}} =
             AdvisoryLock.try_run("abs_lock", fn ->
               Process.sleep(600)
               {:taken_elsewhere, query(other, @try_lock), Repo.query!("SELECT 1")}
             end)

    assert free?(other)
  end

  test "does not call the function while another connection holds the lock", %{other: other} do
    assert query(other, @try_lock)

    unboxed(fn ->
      assert :locked = AdvisoryLock.try_run("abs_lock", fn -> send(self(), :called) end)
      refute_received :called

      assert query(other, @unlock)
      assert {:ok, :ran} = AdvisoryLock.try_run("abs_lock", fn -> :ran end)
    end)
  end

  test "releases the lock when the function raises", %{other: other} do
    unboxed(fn ->
      assert_raise RuntimeError, "boom", fn ->
        AdvisoryLock.try_run("abs_lock", fn -> raise "boom" end)
      end

      assert free?(other)
    end)
  end

  test "releases the lock when the function throws or exits", %{other: other} do
    unboxed(fn ->
      assert catch_throw(AdvisoryLock.try_run("abs_lock", fn -> throw(:ball) end)) == :ball
      assert free?(other)

      assert catch_exit(AdvisoryLock.try_run("abs_lock", fn -> exit(:stop) end)) == :stop
      assert free?(other)
    end)
  end

  test "does not warn when the unlock succeeds" do
    unboxed(fn ->
      log =
        capture_log(fn ->
          assert {:ok, :ran} = AdvisoryLock.try_run("abs_lock", fn -> :ran end)
        end)

      refute log =~ "was not released"
    end)
  end

  test "keeps the result and warns when the unlock query fails", %{other: other} do
    unboxed(fn ->
      log =
        capture_log(fn ->
          # The failed query aborts the transaction, so the unlock fails too
          # and the session keeps the lock.
          Repo.transaction(fn ->
            assert {:ok, :done} =
                     AdvisoryLock.try_run("abs_lock", fn ->
                       {:error, _} = Repo.query("SELECT 1/0")
                       :done
                     end)
          end)
        end)

      kept? = not free?(other)
      Repo.query!(@unlock)

      assert log =~ ~s(advisory lock "abs_lock" was not released)
      refute log =~ "pg_advisory_unlock"
      refute log =~ "aborted"

      assert kept?
    end)
  end

  test "keeps the function's exception and warns when the lock was already gone" do
    unboxed(fn ->
      log =
        capture_log(fn ->
          assert_raise RuntimeError, "boom", fn ->
            AdvisoryLock.try_run("abs_lock", fn ->
              Repo.query!(@unlock)
              raise "boom"
            end)
          end
        end)

      assert log =~ ~s(advisory lock "abs_lock" was not released)
    end)
  end

  test "returns the error and does not call the function when the lock query fails" do
    unboxed(fn ->
      # Postgres text cannot hold a NUL byte.
      assert {:error, %Postgrex.Error{}} =
               AdvisoryLock.try_run("abs\0lock", fn -> send(self(), :called) end)

      refute_received :called
    end)
  end
end
