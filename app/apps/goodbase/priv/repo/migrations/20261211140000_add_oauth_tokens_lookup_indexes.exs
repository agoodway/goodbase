defmodule GoodBase.Repo.Migrations.AddOauthTokensLookupIndexes do
  use Ecto.Migration

  def change do
    create index(:oauth_tokens, [:sub, :resource, :client_id])
    create index(:oauth_tokens, [:refresh_token], where: "refresh_token IS NOT NULL")
  end
end
