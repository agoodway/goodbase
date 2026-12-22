defmodule Mix.Tasks.Goodbase.Vault.AcceptKey do
  @shortdoc "Accepts a vault namespace's current key as the key of its data"
  @moduledoc """
  Records a namespace's current active key as the key that wrote its data,
  so boot stops reporting a key mismatch. Run it only after confirming the
  new key is the intended one, for example after restoring data written
  under a different key.

      mix goodbase.vault.accept_key webhooks.signing_secrets

  It does not start `GoodBase.Vault.Server`, whose boot would stop on the
  very mismatch this task clears.
  """
  use Mix.Task

  alias GoodBase.Repo
  alias GoodBase.Vault.KeyChecks

  @requirements ["app.config"]

  @impl true
  def run(args) do
    namespace =
      case args do
        [namespace] -> namespace
        _ -> Mix.raise("Usage: mix goodbase.vault.accept_key NAMESPACE")
      end

    if :persistent_term.get(GoodBase.Hooks, nil) == nil, do: GoodBase.Hooks.validate!()

    {:ok, :ok, _} =
      Ecto.Migrator.with_repo(Repo, fn _repo -> KeyChecks.accept!(namespace) end)

    Mix.shell().info("Accepted the current key of vault namespace #{namespace}.")
  end
end
