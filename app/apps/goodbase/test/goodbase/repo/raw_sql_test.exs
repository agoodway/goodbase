defmodule GoodBase.Repo.RawSQLTest do
  use ExUnit.Case, async: true

  alias Ecto.Adapters.SQL
  alias GoodBase.Repo

  @event [:goodbase, :repo, :query]

  setup do
    test = self()
    ref = make_ref()

    # Telemetry handlers run in the process that made the query.
    :ok =
      :telemetry.attach(
        ref,
        @event,
        fn _, _, meta, _ -> if self() == test, do: send(test, {ref, meta.stacktrace}) end,
        nil
      )

    on_exit(fn -> :telemetry.detach(ref) end)
    %{ref: ref}
  end

  defp use_repo(opts) do
    opts = [name: nil, pool: DBConnection.ConnectionPool, pool_size: 1] ++ opts
    Repo.put_dynamic_repo(start_supervised!({Repo, opts}))
  end

  test "raw SQL reports its caller when the repo records stacks", %{ref: ref} do
    use_repo(stacktrace: true)

    for run <- [
          fn -> {:ok, %{rows: [[1]]}} = Repo.query("SELECT 1") end,
          fn -> %{rows: [[1]]} = Repo.query!("SELECT $1::int", [1]) end
        ] do
      run.()
      assert_received {^ref, stacktrace}
      assert [{__MODULE__, _, _, location} | _] = outside_ecto(stacktrace)
      assert location[:line] > 0
    end
  end

  test "records no stack unless the repo or the call asks for one", %{ref: ref} do
    use_repo([])
    Repo.query!("SELECT 1")
    assert_received {^ref, stacktrace}
    assert stacktrace == nil

    %{rows: [[1]]} = Repo.query!("SELECT 1", [], stacktrace: true)
    assert_received {^ref, stacktrace}
    assert [{__MODULE__, _, _, _} | _] = outside_ecto(stacktrace)
  end

  # What the query log and Runtime read: the first frame that isn't Ecto's.
  defp outside_ecto(stacktrace) do
    SQL.first_non_ecto_stacktrace(stacktrace, %{repo: Repo}, 1)
  end
end
