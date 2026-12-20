defmodule GoodBase.Repo.Migrations.AddFeatureFlagTargeting do
  use Ecto.Migration

  def change do
    alter table(:feature_flags) do
      add :rollout_type, :string, null: false, default: "none"
      add :rollout_basis_points, :integer
    end

    create constraint(:feature_flags, :feature_flags_rollout_type_valid,
             check: "rollout_type IN ('none', 'accounts', 'users', 'time')"
           )

    create constraint(:feature_flags, :feature_flags_rollout_consistent,
             check: """
             (rollout_type = 'none' AND rollout_basis_points IS NULL) OR
             (rollout_type != 'none' AND rollout_basis_points IS NOT NULL AND rollout_basis_points > 0 AND rollout_basis_points < 10000)
             """
           )

    create table(:feature_flag_users, primary_key: false) do
      add :feature_flag_id,
          references(:feature_flags, type: :binary_id, on_delete: :delete_all),
          primary_key: true

      add :user_id, references(:users, type: :binary_id, on_delete: :delete_all),
        primary_key: true

      add :enabled, :boolean, null: false, default: true

      timestamps(type: :utc_datetime)
    end

    create index(:feature_flag_users, [:user_id])

    create table(:feature_flag_groups, primary_key: false) do
      add :feature_flag_id,
          references(:feature_flags, type: :binary_id, on_delete: :delete_all),
          primary_key: true

      add :group_key, :string, primary_key: true
      add :enabled, :boolean, null: false, default: true

      timestamps(type: :utc_datetime)
    end
  end
end
