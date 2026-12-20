defmodule Mix.Tasks.Goodbase.Search.Evaluate do
  @shortdoc "Runs a configured retrieval evaluation suite"
  @moduledoc """
  `mix goodbase.search.evaluate docs` runs the `"docs"` entry from
  `config :goodbase_search, :evaluations, %{"docs" => MyApp.DocsEvaluation}`.
  Its `suite/0` returns `{scope, options}` for `GoodBase.Search.Evaluation.run/2`.
  """
  use Mix.Task
  alias GoodBase.Search.Evaluation

  @impl true
  def run([name]) do
    Mix.Task.run("app.start")
    suites = Application.get_env(:goodbase_search, :evaluations, %{})
    suite = Map.get(suites, name) || Mix.raise("unknown evaluation suite")
    {scope, opts} = suite.suite()

    case Evaluation.run(scope, opts) do
      {:ok, report} ->
        Mix.shell().info(Jason.encode!(report))

      {:error, {reason, report}} ->
        Mix.shell().info(Jason.encode!(report))
        Mix.raise("evaluation failed: #{reason}")

      {:error, reason} ->
        Mix.raise("evaluation failed: #{reason}")
    end
  end

  def run(_), do: Mix.raise("usage: mix goodbase.search.evaluate SUITE")
end
