defmodule GoodBaseBench.Benchee do
  @moduledoc "Measures synchronous calls in a worker VM, without starting the umbrella."
  @compile {:no_warn_undefined, Benchee}
  @percentiles [50, 95, 99]
  @phases [
    {:run_time_data, "latency", "us", 1_000},
    {:memory_usage_data, "allocation", "bytes", 1},
    {:reductions_data, "reductions", "reductions_per_call", 1}
  ]

  def load!(lib) do
    lock = Mix.Dep.Lock.read(Path.expand("../../../mix.lock", __DIR__))

    for app <- Map.keys(lock),
        do: true = Code.prepend_path(Path.join([lib, to_string(app), "ebin"]))

    {:ok, _} = Application.ensure_all_started(:benchee)

    for {app, package} <- lock, into: %{} do
      version = elem(package, 2)

      unless to_string(Application.spec(app, :vsn)) == version and
               to_string(:code.lib_dir(app)) == Path.join(lib, to_string(app)) do
        raise "expected #{app} #{version} from #{lib}"
      end

      {Atom.to_string(app), version}
    end
  end

  def run(bench, smoke?) do
    {points, checks} =
      bench.run(fn scenarios, inputs ->
        suite =
          Benchee.run(scenarios,
            inputs: inputs,
            parallel: 1,
            warmup: if(smoke?, do: 0.1, else: 2),
            time: if(smoke?, do: 0.2, else: 5),
            memory_time: if(smoke?, do: 0.1, else: 2),
            reduction_time: if(smoke?, do: 0.1, else: 2),
            percentiles: @percentiles,
            max_sample_size: 1_000_000,
            print: %{fast_warning: false},
            formatters: []
          )

        expected = for {job, _} <- scenarios, {input, _} <- inputs, do: {job, input}
        actual = Enum.map(suite.scenarios, &{&1.job_name, &1.input_name})
        unless Enum.sort(expected) == Enum.sort(actual), do: raise("incomplete Benchee suite")
        points = Enum.flat_map(suite.scenarios, &measurements/1)
        # The app fixtures also need the raw sample counts to validate recorded work.
        {points, points}
      end)

    {points ++ deltas(points, bench.deltas()), checks}
  end

  def measurements(scenario) do
    Enum.flat_map(@phases, fn {field, metric, unit, divisor} ->
      %{samples: samples, statistics: stats} = Map.fetch!(scenario, field)

      if samples == [],
        do: raise("no #{metric} samples for #{scenario.job_name}/#{scenario.input_name}")

      # Benchee divides batch times by batch size, producing floats.
      batch? = field == :run_time_data and Enum.any?(samples, &is_float/1)

      base = %{
        "scenario" => scenario.job_name,
        "input" => scenario.input_name,
        "metric" => metric,
        "unit" => unit,
        "sample_unit" => if(batch?, do: "batch", else: "call"),
        "n" => stats.sample_size
      }

      values = [
        {"average", stats.average}
        | for(p <- @percentiles, do: {"p#{p}", Map.fetch!(stats.percentiles, p)})
      ]

      points =
        for {name, value} <- values,
            do: Map.merge(base, %{"statistic" => name, "value" => value / divisor})

      if field == :run_time_data do
        [
          %{
            hd(points)
            | "metric" => "throughput",
              "unit" => "attempts_per_s",
              "value" => stats.ips
          }
          | points
        ]
      else
        points
      end
    end)
  end

  # Differences of like statistics, not percentiles of differences.
  def deltas(points, pairs) do
    known = Map.new(points, &{Map.drop(&1, ~w(value n)), &1})

    for {wrapper, bare} <- pairs,
        %{"scenario" => ^wrapper} = point <- points,
        point["metric"] != "throughput" do
      key = point |> Map.drop(~w(value n)) |> Map.put("scenario", bare)
      control = Map.fetch!(known, key)

      %{
        point
        | "scenario" => "#{wrapper}.minus.#{bare}",
          "value" => point["value"] - control["value"],
          "n" => min(point["n"], control["n"])
      }
    end
  end
end
