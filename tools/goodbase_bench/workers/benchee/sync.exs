# From app/: MIX_ENV=test mix run --no-start PATH/sync.exs SET smoke|full BENCH_LIB OUTPUT
[set, duration, lib, output] = System.argv()

smoke? =
  case duration do
    "smoke" -> true
    "full" -> false
  end

Code.require_file("../../lib/good_base_bench/benchee/benchee.ex", __DIR__)
dependencies = GoodBaseBench.Benchee.load!(lib)
Code.require_file("apps/goodbase/bench/instrumentation_sync.exs")
{revision, 0} = System.cmd("git", ~w(rev-parse HEAD))

{changes, 0} =
  System.cmd("git", ~w(status --porcelain --untracked-files=normal -- . ../tools/goodbase_bench))

{points, checks} =
  case set do
    "core" ->
      GoodBaseBench.Benchee.run(GoodBase.InstrumentationSync, smoke?)

    "collector" ->
      Code.require_file("apps/goodbase_observability/bench/collector_sync.exs")
      GoodBaseBench.Benchee.run(GoodBase.Observability.CollectorSync, smoke?)

    "runtime" ->
      Code.require_file("runtime_handlers.exs", __DIR__)
      GoodBaseBench.Benchee.run(GoodBaseBench.RuntimeHandlers, smoke?)

    "runtime_sparse" ->
      Code.require_file("runtime_handlers.exs", __DIR__)
      GoodBaseBench.RuntimeHandlers.run_sparse(smoke?)
  end

checks =
  for {id, scope, expected, observed} <- checks do
    if expected !== observed do
      IO.puts(
        :stderr,
        "#{id} #{scope}: expected #{inspect(expected)}, observed #{inspect(observed)}"
      )
    end

    %{
      "id" => id,
      "scope" => scope,
      "status" => if(expected === observed, do: "pass", else: "fail")
    }
  end

run = %{
  "profile" => if(smoke?, do: set <> ".smoke", else: set),
  "revision" => String.trim(revision) <> if(changes == "", do: "", else: "-dirty"),
  "environment" => %{
    "dependencies" => dependencies,
    "otp" => System.otp_release(),
    "elixir" => System.version(),
    "arch" =>
      :erlang.system_info(:system_architecture) |> to_string() |> String.split("-") |> hd(),
    "schedulers" => System.schedulers_online(),
    "cpu_model" => Benchee.system(Benchee.init()).system.cpu_speed
  },
  "measurements" => points,
  "checks" => checks
}

File.write!(output, JSON.encode!(run), [:exclusive])
