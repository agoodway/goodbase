defmodule GoodBase.Repo.Migrations.AddWebhookEndpointAuthHeader do
  use Ecto.Migration

  # An optional header sent with every delivery, such as `Authorization`, for
  # receivers that check a fixed credential. The value is encrypted at rest.
  def change do
    alter table(:webhook_endpoints) do
      add :auth_header, :string
      add :auth_value, :binary
    end
  end
end
