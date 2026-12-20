defmodule Mix.Tasks.Goodbase.Runtime.Verify do
  @moduledoc """
  Runs the precompiled verification helper from the trusted umbrella directory.
  See GoodBase.Runtime.Verification.Artifacts.Helper for the stdin protocol.
  """
  use Mix.Task

  alias GoodBase.Runtime.Verification.Artifacts.Helper

  @shortdoc "Handles a single local Runtime verification request"
  @impl Mix.Task
  def run(args), do: Helper.run(args)
end
