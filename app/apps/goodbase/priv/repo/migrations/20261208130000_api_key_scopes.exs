defmodule GoodBase.Repo.Migrations.ApiKeyScopes do
  @moduledoc """
  Replaces an API key's type with scopes, as an MCP token has. A public
  (`pk_`) key becomes `api:read`; a private (`sk_`) one `api:read` and
  `api:write`. Tokens are unchanged, so every key keeps working.
  """
  use Ecto.Migration

  def up do
    alter table(:api_keys) do
      add :scopes, {:array, :string}
    end

    flush()

    execute "UPDATE api_keys SET scopes = ARRAY['api:read']::varchar[] WHERE type = 'public'"

    execute "UPDATE api_keys SET scopes = ARRAY['api:read', 'api:write']::varchar[] WHERE type = 'private'"

    execute "ALTER TABLE api_keys ALTER COLUMN scopes SET NOT NULL"

    create constraint(:api_keys, :api_keys_scopes_not_empty, check: "cardinality(scopes) > 0")

    alter table(:api_keys) do
      remove :type
    end
  end

  def down do
    alter table(:api_keys) do
      add :type, :string, null: false, default: "public"
    end

    flush()

    execute "UPDATE api_keys SET type = 'private' WHERE 'api:write' = ANY(scopes)"

    drop constraint(:api_keys, :api_keys_scopes_not_empty)

    alter table(:api_keys) do
      remove :scopes
    end
  end
end
