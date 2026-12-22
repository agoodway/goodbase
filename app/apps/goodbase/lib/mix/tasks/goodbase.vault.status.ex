defmodule Mix.Tasks.Goodbase.Vault.Status do
  @shortdoc "Counts stored vault values per key, for each namespace"
  @moduledoc """
  Prints how many stored values each key wrote, per vault namespace.
  `:unknown` counts values whose key is not in the namespace's keyring.
  Once a rotated namespace shows only its active key, the old key can go.

  In a release, call `GoodBase.Release.vault_status/0` instead.
  """
  use Mix.Task

  alias GoodBase.Release

  @requirements ["app.config"]

  @impl true
  def run(_args) do
    Release.vault_status()
    :ok
  end
end
