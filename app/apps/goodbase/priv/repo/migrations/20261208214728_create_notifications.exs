defmodule GoodBase.Repo.Migrations.CreateNotifications do
  use Ecto.Migration

  @kind_check "kind ~ '^[a-z][a-z0-9_]{0,62}:[a-z][a-z0-9_]{0,62}$'"
  @skip_reasons ~w(unconfirmed_email ineligible expired email_disabled)

  def up do
    create table(:notifications, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :account_id, references(:accounts, type: :binary_id, on_delete: :delete_all),
        null: false

      add :user_id, references(:users, type: :binary_id, on_delete: :delete_all), null: false
      add :kind, :text, null: false
      add :subject_type, :text
      add :subject_id, :text
      add :params, :map, null: false, default: %{}
      add :actor_user_id, references(:users, type: :binary_id, on_delete: :nilify_all)
      add :dedupe_key, :text
      add :in_app, :text, null: false
      add :email, :text, null: false
      add :read_at, :utc_datetime_usec
      add :email_attempts, :integer, null: false, default: 0
      add :email_lease_until, :utc_datetime_usec
      add :email_sent_at, :utc_datetime_usec
      add :email_failed_at, :utc_datetime_usec
      add :email_skipped_at, :utc_datetime_usec
      add :email_skip_reason, :text
      add :digest_sent_at, :utc_datetime_usec
      add :inserted_at, :utc_datetime_usec, null: false, default: fragment("now()")
    end

    skip_reasons = Enum.map_join(@skip_reasons, ", ", &"'#{&1}'")

    for {name, check} <- [
          notifications_kind_check: @kind_check,
          notifications_in_app_check: "in_app IN ('immediate', 'off')",
          notifications_email_check: "email IN ('immediate', 'digest', 'off')",
          notifications_deliveries_check: "in_app <> 'off' OR email <> 'off'",
          notifications_email_attempts_check: "email_attempts BETWEEN 0 AND 5",
          notifications_email_skip_reason_check:
            "email_skip_reason IS NULL OR email_skip_reason IN (#{skip_reasons})",
          notifications_email_skipped_has_reason:
            "(email_skipped_at IS NULL) = (email_skip_reason IS NULL)",
          notifications_email_terminal_exclusive:
            "num_nonnulls(email_sent_at, email_failed_at, email_skipped_at) <= 1",
          notifications_immediate_email_markers:
            "email = 'immediate' OR (email_sent_at IS NULL AND email_failed_at IS NULL AND " <>
              "email_skipped_at IS NULL AND email_attempts = 0 AND email_lease_until IS NULL)",
          notifications_digest_sent_check: "email = 'digest' OR digest_sent_at IS NULL",
          notifications_subject_pair: "(subject_type IS NULL) = (subject_id IS NULL)",
          notifications_dedupe_key_check:
            "dedupe_key IS NULL OR char_length(dedupe_key) BETWEEN 1 AND 255"
        ] do
      create constraint(:notifications, name, check: check)
    end

    create unique_index(:notifications, [:account_id, :user_id, :kind, :dedupe_key],
             name: :notifications_dedupe_index,
             where: "dedupe_key IS NOT NULL"
           )

    create index(:notifications, [:account_id, :user_id, "inserted_at DESC", "id DESC"],
             name: :notifications_inbox_index,
             where: "in_app = 'immediate'"
           )

    create index(:notifications, [:account_id, :user_id],
             name: :notifications_unread_index,
             where: "in_app = 'immediate' AND read_at IS NULL"
           )

    create index(:notifications, [:account_id, :user_id],
             name: :notifications_digest_pending_index,
             where: "email = 'digest' AND digest_sent_at IS NULL"
           )

    create index(:notifications, [:inserted_at],
             name: :notifications_email_pending_index,
             where:
               "email = 'immediate' AND email_sent_at IS NULL AND email_failed_at IS NULL " <>
                 "AND email_skipped_at IS NULL"
           )

    create index(:notifications, [:inserted_at])
    create index(:notifications, [:user_id])
    create index(:notifications, [:actor_user_id], where: "actor_user_id IS NOT NULL")

    create table(:notification_preferences, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :account_id, references(:accounts, type: :binary_id, on_delete: :delete_all),
        null: false

      add :user_id, references(:users, type: :binary_id, on_delete: :delete_all), null: false
      add :kind, :text, null: false
      add :channel, :text, null: false
      add :delivery, :text, null: false

      timestamps(type: :utc_datetime_usec)
    end

    for {name, check} <- [
          notification_preferences_kind_check: @kind_check,
          notification_preferences_channel_check: "channel IN ('in_app', 'email')",
          notification_preferences_delivery_check:
            "(channel = 'in_app' AND delivery IN ('immediate', 'off')) OR " <>
              "(channel = 'email' AND delivery IN ('immediate', 'digest', 'off'))"
        ] do
      create constraint(:notification_preferences, name, check: check)
    end

    create unique_index(:notification_preferences, [:account_id, :user_id, :kind, :channel])
    create index(:notification_preferences, [:user_id])
  end

  def down do
    drop table(:notification_preferences)
    drop table(:notifications)
  end
end
