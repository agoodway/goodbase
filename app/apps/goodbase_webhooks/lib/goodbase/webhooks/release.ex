defmodule GoodBase.Webhooks.Release do
  @moduledoc """
  Release tasks for webhooks. After adding a new Cloak key as the vault's
  `default` cipher (keeping the old one for decryption), run

      bin/goodbase eval "GoodBase.Webhooks.Release.reencrypt()"

  or `mix goodbase_webhooks.reencrypt` in dev, so every stored secret uses
  the new key. Then the old cipher can be removed.
  """

  import Ecto.Query

  alias GoodBase.Repo
  alias GoodBase.Webhooks.{Endpoint, Vault}
  alias GoodBase.Webhooks.Inbound.Endpoint, as: InboundEndpoint

  @doc "Starts the repo and the vault, then re-encrypts every endpoint's secrets. Returns the count."
  @spec reencrypt() :: non_neg_integer()
  def reencrypt do
    Application.load(:goodbase_webhooks)

    {:ok, count, _apps} =
      Ecto.Migrator.with_repo(Repo, fn _repo ->
        case Vault.start_link() do
          {:ok, _pid} -> :ok
          {:error, {:already_started, _pid}} -> :ok
        end

        reencrypt_all()
      end)

    count
  end

  @doc "Re-encrypts every outbound and inbound endpoint's secrets with the default cipher. The vault must be running."
  @spec reencrypt_all() :: non_neg_integer()
  def reencrypt_all do
    reencrypt_schema(Endpoint) + reencrypt_schema(InboundEndpoint)
  end

  defp reencrypt_schema(schema) do
    from(e in schema, order_by: e.id)
    |> Repo.all()
    |> Enum.reduce(0, fn endpoint, count ->
      endpoint
      |> Ecto.Changeset.change()
      |> Ecto.Changeset.force_change(:secret, endpoint.secret)
      |> Ecto.Changeset.force_change(:previous_secret, endpoint.previous_secret)
      |> Repo.update!()

      count + 1
    end)
  end
end
