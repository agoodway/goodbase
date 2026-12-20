defmodule GoodBase.Repo.Migrations.CreateSpending do
  use Ecto.Migration

  def change do
    create table(:spending_controls, primary_key: false) do
      add :target, :text, primary_key: true
      add :limits, :map, null: false
      add :revision, :bigint, null: false
      add :paused, :boolean, null: false
    end

    create table(:spending_executions, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :account_id, :uuid, null: false
      add :user_id, :uuid, null: false
      add :membership_id, :uuid, null: false
      add :operation, :text, null: false
      add :origin, :binary, null: false
      add :binding, :binary, null: false
      add :ceilings, :map, null: false
    end

    create unique_index(:spending_executions, [:account_id, :operation, :origin])

    create table(:spending_calls, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :execution_id, references(:spending_executions, type: :uuid), null: false
      add :effect, :binary, null: false
      add :digest, :binary, null: false
      add :period, :date, null: false
      add :state, :text, null: false
      add :revision, :bigint, null: false
      add :quote, :map, null: false
      add :allocations, {:array, :text}, null: false
      add :units, :map, null: false
      add :evidence, :text
      add :due_at, :utc_datetime_usec
      add :inserted_at, :utc_datetime_usec, null: false
    end

    create unique_index(:spending_calls, [:execution_id, :effect])

    create unique_index(
             :spending_calls,
             ["(quote->>'provider')", "(quote->>'project')", :evidence],
             name: :spending_evidence_once,
             where: "state IN ('confirmed','unbilled')"
           )

    create index(:spending_calls, [:state, :due_at])
    create index(:spending_executions, [:account_id])

    create constraint(:spending_calls, :spending_state,
             check:
               "state IN ('reserved','sending','uncertain','estimated','confirmed','unbilled','cancelled')"
           )

    create table(:spending_buckets, primary_key: false) do
      add :key, :text, primary_key: true
      add :exposure, :map, null: false
    end

    create table(:spending_journal, primary_key: false) do
      add :sequence, :bigserial, primary_key: true
      add :subject, :text, null: false
      add :revision, :bigint, null: false
      add :event, :text, null: false
      add :details, :map, null: false
      add :recorded_at, :utc_datetime_usec, null: false, default: fragment("clock_timestamp()")
    end

    create unique_index(:spending_journal, [:subject, :revision])

    create table(:spending_alerts, primary_key: false) do
      add :key, :text, primary_key: true
      add :attempts, :integer, null: false, default: 0
      add :due_at, :utc_datetime_usec, default: fragment("clock_timestamp()")
    end

    create index(:spending_alerts, [:due_at])
  end
end
