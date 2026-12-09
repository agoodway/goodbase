defmodule GoodBase.Repo.Migrations.CreateImpersonations do
  @moduledoc """
  Creates `impersonations` (`GoodBase.Accounts.Impersonation`): one browser
  session acting as another user, and the record of it.

  An `account` row acts as another member inside one account; an
  `installation` row is a superadmin acting as any user. The impersonator and
  target user ids are plain ids without foreign keys, so the history names
  both after either user is deleted. The memberships and the session token
  are references nulled on delete; a null token never authorizes. A session
  token has at most one open row.
  """
  use Ecto.Migration

  def change do
    create table(:impersonations, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :kind, :text, null: false
      add :account_id, references(:accounts, type: :binary_id, on_delete: :delete_all)

      add :impersonator_user_id, :binary_id, null: false
      add :target_user_id, :binary_id, null: false

      add :impersonator_account_user_id,
          references(:account_users, type: :binary_id, on_delete: :nilify_all)

      add :target_account_user_id,
          references(:account_users, type: :binary_id, on_delete: :nilify_all)

      add :session_token_id, references(:users_tokens, type: :binary_id, on_delete: :nilify_all)

      add :started_at, :utc_datetime_usec, null: false
      add :expires_at, :utc_datetime_usec, null: false
      add :ended_at, :utc_datetime_usec
      add :end_reason, :text

      timestamps(type: :utc_datetime_usec)
    end

    create constraint(:impersonations, :impersonations_kind_check,
             check: "kind IN ('account', 'installation')"
           )

    create constraint(:impersonations, :impersonations_account_check,
             check: "(kind = 'account') = (account_id IS NOT NULL)"
           )

    create constraint(:impersonations, :impersonations_self_check,
             check: "impersonator_user_id <> target_user_id"
           )

    create constraint(:impersonations, :impersonations_expiry_check,
             check: "expires_at > started_at"
           )

    create constraint(:impersonations, :impersonations_end_check,
             check:
               "(ended_at IS NULL) = (end_reason IS NULL) AND " <>
                 "(end_reason IS NULL OR end_reason IN ('stopped', 'expired', 'revoked', 'logged_out'))"
           )

    create unique_index(:impersonations, [:session_token_id],
             where: "ended_at IS NULL",
             name: :impersonations_open_session_token_index
           )

    create index(:impersonations, [:session_token_id])
    create index(:impersonations, [:account_id])
    create index(:impersonations, [:impersonator_account_user_id])
    create index(:impersonations, [:target_account_user_id])
  end
end
