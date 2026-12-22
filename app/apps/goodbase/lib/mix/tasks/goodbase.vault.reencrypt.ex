defmodule Mix.Tasks.Goodbase.Vault.Reencrypt do
  @shortdoc "Re-encrypts stored vault values with each namespace's active key"
  @moduledoc """
  Re-encrypts every stored value that a namespace's active key did not
  write, after a key rotation. Run it until it rewrites nothing, check
  `mix goodbase.vault.status`, then remove the old key.

      mix goodbase.vault.reencrypt
      mix goodbase.vault.reencrypt --namespace webhooks.signing_secrets

  In a release, call `GoodBase.Release.vault_reencrypt/1` instead.
  """
  use Mix.Task

  alias GoodBase.Release

  @requirements ["app.config"]

  @impl true
  def run(args) do
    {opts, _rest} = OptionParser.parse!(args, strict: [namespace: :string])
    counts = Release.vault_reencrypt(Keyword.get(opts, :namespace, :all))
    total = counts |> Map.values() |> Enum.sum()
    Mix.shell().info("Re-encrypted #{total} values in #{map_size(counts)} vault namespaces.")
  end
end
