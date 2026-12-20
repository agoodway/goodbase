defmodule GoodBase.Repo.Migrations.CreateNotificationDigestSchedules do
  use Ecto.Migration

  def change do
    create table(:notification_digest_schedules, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :account_id, references(:accounts, type: :binary_id, on_delete: :delete_all),
        null: false

      add :user_id, references(:users, type: :binary_id, on_delete: :delete_all), null: false
      add :cadence, :text, null: false
      add :weekday, :integer, null: false, default: 1
      add :send_time, :time, null: false
      add :time_zone, :text, null: false
      add :enabled, :boolean, null: false, default: true
      add :next_send_at, :utc_datetime_usec, null: false
      add :sending_until, :utc_datetime_usec
      add :completed_occurrence_at, :utc_datetime_usec

      timestamps(type: :utc_datetime_usec)
    end

    for {name, check} <- [
          notification_digest_schedules_cadence_check:
            "cadence IN ('daily', 'weekdays', 'weekly')",
          notification_digest_schedules_weekday_check: "weekday BETWEEN 1 AND 7",
          notification_digest_schedules_send_time_check:
            "date_part('second', send_time) = 0 AND " <>
              "date_part('minute', send_time)::int % 15 = 0",
          notification_digest_schedules_time_zone_check:
            "char_length(time_zone) BETWEEN 1 AND 255"
        ] do
      create constraint(:notification_digest_schedules, name, check: check)
    end

    create unique_index(:notification_digest_schedules, [:account_id, :user_id])

    create index(:notification_digest_schedules, [:next_send_at],
             name: :notification_digest_schedules_due_index,
             where: "enabled"
           )

    create index(:notification_digest_schedules, [:user_id])
  end
end
