defmodule Mix.Tasks.GoodbaseWebhooks.Reencrypt do
  @shortdoc "Re-encrypts webhook signing secrets with the vault's default cipher"
  @moduledoc """
  Re-encrypts every webhook endpoint's secrets with the default cipher of
  `GoodBase.Webhooks.Vault`. Run it after adding a new key. In a release,
  call `GoodBase.Webhooks.Release.reencrypt/0` instead.
  """
  use Mix.Task

  alias GoodBase.Webhooks.Release

  @requirements ["app.config"]

  @impl true
  def run(_args) do
    count = Release.reencrypt()
    Mix.shell().info("Re-encrypted the secrets of #{count} webhook endpoints.")
  end
end
