defmodule GoodBase.Repo.Migrations.ExtendNotificationChannels do
  use Ecto.Migration

  def change do
    alter table(:notifications) do
      add :channels, :map, default: %{}, null: false
      modify :account_id, :binary_id, null: true, from: {:binary_id, null: false}
    end

    create unique_index(:notifications, [:user_id, :kind, :dedupe_key],
             where: "account_id IS NULL AND dedupe_key IS NOT NULL",
             name: :system_notifications_dedupe_index
           )

    alter table(:notification_preferences) do
      add :channels, :map, default: %{}, null: false
    end

    replace_check(
      :notifications,
      :notifications_deliveries_check,
      "in_app <> 'off' OR email <> 'off'",
      "channels <> '{}'::jsonb"
    )

    replace_check(
      :notification_preferences,
      :notification_preferences_channel_check,
      "channel IN ('in_app', 'email')",
      "channel = 'custom'"
    )

    replace_check(
      :notification_preferences,
      :notification_preferences_delivery_check,
      "(channel = 'in_app' AND delivery IN ('immediate', 'off')) OR (channel = 'email' AND delivery IN ('immediate', 'digest', 'off'))",
      "channel = 'custom' AND delivery = 'off'"
    )
  end

  defp replace_check(table, name, original, extra) do
    execute(
      "ALTER TABLE #{table} DROP CONSTRAINT #{name}, ADD CONSTRAINT #{name} CHECK (#{original} OR (#{extra}))",
      "ALTER TABLE #{table} DROP CONSTRAINT #{name}, ADD CONSTRAINT #{name} CHECK (#{original})"
    )
  end
end
