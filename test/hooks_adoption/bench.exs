defmodule Bench do
  use GoodBase.Accounts.Lifecycle
  alias GoodBase.{Accounts, Repo}
  alias GoodBase.Accounts.{Lifecycle, Scope}
  alias GoodBase.Authorization.Policy
  alias Ecto.Adapters.SQL.Sandbox
  import GoodBase.AccountsFixtures
  import GoodBase.AuthorizationFixtures

  def before_create_account(_, _), do: hit(:create)
  def before_invite_member(_, _, _), do: hit(:invite)

  def authorize(_, _, _) do
    hit(:policy)
    :continue
  end

  def load_scope(scope, _) do
    hit(:scope)
    scope
  end

  defp hit(site) do
    Process.put(site, Process.get(site, 0) + 1)
    :ok
  end

  # Build the struct only on the revision that ships native hooks.
  def handlers do
    for {key, kind} <- [
          {"accounts.create", :check},
          {"accounts.member.invite", :check},
          {"authorization.policy.check", :check},
          {"accounts.scope.installation", :contribute}
        ] do
      struct!(GoodBase.Hooks.Handler,
        key: key,
        kind: kind,
        id: "bench",
        version: 1,
        callback: __MODULE__
      )
    end
  end

  def call(%{key: "accounts.create"}, _), do: hit(:create)
  def call(%{key: "accounts.member.invite"}, _), do: hit(:invite)
  def call(%{key: "authorization.policy.check"}, _), do: hit(:policy)

  def call(%{key: "accounts.scope.installation"}, _) do
    hit(:scope)
    {:ok, []}
  end

  defp configure("empty"), do: :ok

  defp configure("legacy") do
    for key <- [:extra_lifecycle_hooks, :extra_authorization_policies, :extra_scope_loaders],
        do: Application.put_env(:goodbase, key, bench: __MODULE__)
  end

  defp configure("native"),
    do: Application.put_env(:goodbase, :extra_hook_providers, bench: __MODULE__)

  def run(rev, mode) do
    db = "goodbase_#{System.fetch_env!("BRANCH_DB")}_test"
    true = Regex.match?(~r/^goodbase_hb_\d+_\d+_test$/, db)
    ^db = Application.fetch_env!(:goodbase, Repo)[:database]
    Logger.configure(level: :warning)
    configure(mode)
    {:ok, _} = Application.ensure_all_started(:goodbase)
    Sandbox.mode(Repo, :manual)
    :ok = :telemetry.attach(__MODULE__, [:goodbase, :repo, :query], &__MODULE__.query/4, nil)
    expected = if mode == "empty", do: 0, else: 1
    rounds = String.to_integer(System.get_env("BENCH_ROUNDS", "60"))
    true = rounds > 0
    IO.puts("RUN #{rev} #{mode} rounds=#{rounds}")

    Sandbox.unboxed_run(Repo, fn ->
      [[^db, "Etc/UTC"]] =
        Repo.query!("SELECT current_database(), current_setting('TimeZone')").rows

      owner = user_fixture()
      dispatch(scope(owner), expected)

      for width <- [1, 2] do
        for i <- 1..5, do: batch(scope(owner), width, expected, width == 2 and i == 1)
        rows = for _ <- 1..rounds, row <- batch(scope(owner), width, expected, false), do: row

        for {position, samples} <- Enum.group_by(rows, & &1.position) do
          counts = Enum.frequencies_by(samples, & &1.sql)

          IO.puts(
            "WRITE #{width}/#{position} n=#{length(samples)} statements=#{inspect(counts)} " <>
              Enum.map_join([:total, :lock, :held], " ", fn key ->
                "#{key}=#{stats(Enum.map(samples, &Map.fetch!(&1, key)))}"
              end)
          )
        end
      end
    end)
  end

  defp scope(owner) do
    account = account_fixture()
    account_user_fixture(owner, account, :owner)
    account_scope_fixture(owner, account)
  end

  defp dispatch(scope, expected) do
    args = [scope, "bench@example.com", [role_ids: []]]

    for {site, fun} <- [
          scope: fn -> %Scope{} = Scope.for_user(scope.user) end,
          policy: fn -> :ok = Policy.check(scope, "members:invite", nil) end,
          create: fn -> :ok = Lifecycle.run_hooks(:before_create_account, [%{}, nil]) end,
          invite: fn -> :ok = Lifecycle.run_hooks(:before_invite_member, args) end
        ] do
      Process.put(site, 0)
      Process.put(:queries, [])

      samples =
        for _ <- 1..34 do
          start = System.monotonic_time()
          repeat(2000, fun)
          us(System.monotonic_time() - start) / 2000
        end

      true = Process.get(site) == 34 * 2000 * expected
      [] = Process.delete(:queries)
      IO.puts("DISPATCH #{site} #{stats(Enum.drop(samples, 3))}")
    end
  end

  defp repeat(0, _fun), do: :ok

  defp repeat(n, fun) do
    fun.()
    repeat(n - 1, fun)
  end

  def query(_, measurements, %{query: query}, _) do
    if queries = Process.get(:queries) do
      Process.put(:queries, [{query, measurements.query_time, System.monotonic_time()} | queries])
    end
  end

  defp batch(scope, width, expected, probe) do
    parent = self()

    tasks =
      for _ <- 1..width do
        Task.async(fn ->
          Sandbox.unboxed_run(Repo, fn ->
            [[pid]] = Repo.query!("SELECT pg_backend_pid()").rows
            email = "#{Ecto.UUID.generate()}@example.com"
            send(parent, {:ready, pid})

            receive do
              :go -> write(scope, email, expected)
            after
              5000 -> raise "start timeout"
            end
          end)
        end)
      end

    pids =
      for _ <- tasks do
        receive do
          {:ready, pid} -> pid
        after
          5000 -> raise "checkout timeout"
        end
      end

    ^width = length(Enum.uniq(pids))
    for task <- tasks, do: send(task.pid, :go)

    if probe, do: confirm_block!(pids, System.monotonic_time(:millisecond) + 1000)

    tasks
    |> Task.await_many(15_000)
    |> Enum.sort_by(& &1.acquired)
    |> Enum.with_index(1)
    |> Enum.map(fn {row, position} -> Map.put(row, :position, position) end)
  end

  defp confirm_block!([a, b] = pids, deadline) do
    sql = "SELECT $1 = ANY(pg_blocking_pids($2)) OR $2 = ANY(pg_blocking_pids($1))"

    case Repo.query!(sql, [a, b]).rows do
      [[true]] ->
        IO.puts("BLOCK confirmed")

      [[false]] ->
        if System.monotonic_time(:millisecond) >= deadline, do: raise("no blocking observed")
        confirm_block!(pids, deadline)
    end
  end

  defp write(scope, email, expected) do
    Process.put(:queries, [])
    start = System.monotonic_time()
    {:ok, _} = Accounts.invite_user_to_account(scope, email, [])
    total = System.monotonic_time() - start
    ^expected = Process.get(:invite, 0)
    ^expected = Process.get(:policy, 0)
    queries = Process.delete(:queries)
    [{"begin", _, _}] = Enum.filter(queries, fn {sql, _, _} -> sql == "begin" end)

    [{_, lock, acquired}] =
      Enum.filter(queries, fn {sql, _, _} -> String.contains?(sql, "FOR NO KEY UPDATE") end)

    [{"commit", _, committed}] = Enum.filter(queries, fn {sql, _, _} -> sql == "commit" end)
    true = acquired < committed

    %{
      acquired: acquired,
      total: us(total),
      sql: length(queries) - 2,
      lock: us(lock),
      held: us(committed - acquired)
    }
  end

  defp us(time), do: System.convert_time_unit(time, :native, :nanosecond) / 1000

  defp stats(samples) do
    sorted = Enum.sort(samples)

    Enum.map_join([0.5, 0.95], "/", fn p ->
      Float.round(Enum.at(sorted, ceil(p * length(sorted)) - 1), 3)
    end)
  end
end

[rev, mode] = System.argv()
Bench.run(rev, mode)
