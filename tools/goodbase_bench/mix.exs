defmodule GoodBaseBench.MixProject do
  use Mix.Project

  def project do
    [
      app: :goodbase_bench,
      version: "0.1.0",
      elixir: "~> 1.19",
      deps: [
        # Benchmark workers load Benchee by code path. The tool never starts it.
        {:benchee, "== 1.5.1", runtime: false}
      ]
    ]
  end
end
