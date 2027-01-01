defmodule Mix.Tasks.Goodbase.Observability do
  @moduledoc "Run `mix goodbase.observability status|migrate|verify` against the pinned target."
  use Mix.Task
  alias GoodBase.Observability.Release

  @shortdoc "Inspect, migrate or verify the observability schema"
  @requirements ["app.config"]

  @impl true
  def run(["status"]), do: Mix.shell().info(to_string(Release.status()))
  def run(["verify"]), do: Release.verify()
  def run(["migrate"]), do: Release.migrate()
  def run(_), do: Mix.raise("expected status, migrate or verify")
end
