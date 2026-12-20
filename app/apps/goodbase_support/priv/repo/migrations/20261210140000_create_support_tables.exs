defmodule GoodBase.Repo.Migrations.CreateSupportTables do
  @moduledoc """
  Creates the support tables for `apps/goodbase_support`: live chat sessions,
  append-only messages, support tickets, append-only ticket timeline entries,
  rate limits, and unanswered-chat reminders.
  """
  use Ecto.Migration

  def up do
    execute """
    CREATE TYPE support_session_status AS ENUM (
      'open', 'waiting_on_support', 'waiting_on_customer', 'closed'
    )
    """

    execute """
    CREATE TYPE support_responder_mode AS ENUM ('human', 'bot')
    """

    execute """
    CREATE TYPE support_message_sender_type AS ENUM ('customer', 'admin', 'bot', 'system')
    """

    execute """
    CREATE TYPE support_message_visibility AS ENUM ('public', 'internal')
    """

    execute """
    CREATE TYPE support_ticket_status AS ENUM (
      'open', 'in_progress', 'waiting_on_customer', 'resolved', 'closed'
    )
    """

    execute """
    CREATE TYPE support_ticket_priority AS ENUM ('low', 'normal', 'high', 'urgent')
    """

    execute """
    CREATE TYPE support_ticket_source AS ENUM ('admin', 'dashboard', 'chat_customer', 'chat_admin', 'chat_bot')
    """

    execute """
    CREATE TYPE support_ticket_entry_kind AS ENUM (
      'comment', 'status_change', 'assignment_change', 'priority_change'
    )
    """

    execute """
    CREATE TYPE support_reminder_state AS ENUM (
      'queued', 'sending', 'sent', 'cancelled', 'failed', 'uncertain'
    )
    """

    create table(:support_sessions, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :short_code, :string, null: false
      add :account_id, references(:accounts, type: :binary_id, on_delete: :nilify_all)
      add :user_id, references(:users, type: :binary_id, on_delete: :nilify_all)
      add :visitor_token_hash, :binary
      add :visitor_name, :string
      add :visitor_email, :string
      add :ga_visitor_id, :binary_id
      add :visitor_context, :map, null: false, default: %{}
      add :status, :support_session_status, null: false, default: "open"
      add :responder_mode, :support_responder_mode, null: false, default: "human"
      add :assigned_admin_id, references(:users, type: :binary_id, on_delete: :nilify_all)
      add :bot_turn_count, :integer, null: false, default: 0
      add :status_version, :integer, null: false, default: 1
      add :last_message_at, :utc_datetime_usec
      add :last_customer_message_at, :utc_datetime_usec
      add :last_support_message_at, :utc_datetime_usec
      add :closed_at, :utc_datetime_usec

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:support_sessions, [:short_code])
    create index(:support_sessions, [:visitor_token_hash])
    create index(:support_sessions, [:user_id, :last_message_at])
    create index(:support_sessions, [:account_id, :last_message_at])
    create index(:support_sessions, [:status, :responder_mode, :last_message_at])

    create constraint(:support_sessions, :support_sessions_owner_check,
             check: "user_id IS NOT NULL OR visitor_token_hash IS NOT NULL"
           )

    create constraint(:support_sessions, :support_sessions_closed_at_check,
             check: "(status = 'closed') = (closed_at IS NOT NULL)"
           )

    create table(:support_messages, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :session_id, references(:support_sessions, type: :binary_id, on_delete: :delete_all),
        null: false

      add :sender_type, :support_message_sender_type, null: false
      add :sender_user_id, references(:users, type: :binary_id, on_delete: :nilify_all)
      add :sender_label, :string
      add :visibility, :support_message_visibility, null: false, default: "public"
      add :body, :text, null: false
      add :metadata, :map, null: false, default: %{}
      add :external_id, :string

      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create index(:support_messages, [:session_id, :inserted_at])

    create unique_index(:support_messages, [:session_id, :external_id],
             where: "external_id IS NOT NULL",
             name: :support_messages_session_external_id_index
           )

    create constraint(:support_messages, :support_messages_bot_system_sender_check,
             check: "sender_type NOT IN ('bot', 'system') OR sender_user_id IS NULL"
           )

    create constraint(:support_messages, :support_messages_customer_visibility_check,
             check: "sender_type <> 'customer' OR visibility = 'public'"
           )

    create table(:support_tickets, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :number, :bigint, null: false
      add :subject, :string, null: false
      add :description, :text, null: false
      add :status, :support_ticket_status, null: false, default: "open"
      add :priority, :support_ticket_priority, null: false, default: "normal"
      add :source, :support_ticket_source, null: false
      add :account_id, references(:accounts, type: :binary_id, on_delete: :nilify_all)
      add :requester_user_id, references(:users, type: :binary_id, on_delete: :nilify_all)
      add :requester_email, :string
      add :requester_name, :string
      add :assigned_admin_id, references(:users, type: :binary_id, on_delete: :nilify_all)
      add :created_by_user_id, references(:users, type: :binary_id, on_delete: :nilify_all)
      add :session_id, references(:support_sessions, type: :binary_id, on_delete: :nilify_all)
      add :status_version, :integer, null: false, default: 1
      add :resolved_at, :utc_datetime_usec
      add :closed_at, :utc_datetime_usec

      timestamps(type: :utc_datetime_usec)
    end

    execute """
    ALTER TABLE support_tickets
    ALTER COLUMN number ADD GENERATED BY DEFAULT AS IDENTITY (START WITH 1001)
    """

    create unique_index(:support_tickets, [:number])
    create index(:support_tickets, [:account_id, :status])
    create index(:support_tickets, [:requester_user_id])
    create index(:support_tickets, [:session_id])
    create index(:support_tickets, [:assigned_admin_id, :status])

    create constraint(:support_tickets, :support_tickets_requester_check,
             check: "requester_user_id IS NOT NULL OR requester_email IS NOT NULL"
           )

    create constraint(:support_tickets, :support_tickets_closed_at_check,
             check: "(status = 'closed') = (closed_at IS NOT NULL)"
           )

    create table(:support_ticket_entries, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :ticket_id, references(:support_tickets, type: :binary_id, on_delete: :delete_all),
        null: false

      add :kind, :support_ticket_entry_kind, null: false
      add :visibility, :support_message_visibility, null: false, default: "public"
      add :author_type, :support_message_sender_type, null: false
      add :author_user_id, references(:users, type: :binary_id, on_delete: :nilify_all)
      add :body, :text
      add :metadata, :map, null: false, default: %{}

      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create index(:support_ticket_entries, [:ticket_id, :inserted_at])

    create constraint(:support_ticket_entries, :support_ticket_entries_comment_body_check,
             check: "kind <> 'comment' OR (body IS NOT NULL AND length(trim(body)) > 0)"
           )

    create constraint(:support_ticket_entries, :support_ticket_entries_customer_visibility_check,
             check: "author_type <> 'customer' OR visibility = 'public'"
           )

    create table(:support_rate_limits, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :bucket, :string, null: false
      add :window_started_at, :utc_datetime, null: false
      add :count, :integer, null: false, default: 1

      timestamps(type: :utc_datetime)
    end

    create unique_index(:support_rate_limits, [:bucket, :window_started_at])

    create table(:support_unanswered_reminders, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :session_id, references(:support_sessions, type: :binary_id, on_delete: :delete_all),
        null: false

      add :anchor_message_id,
          references(:support_messages, type: :binary_id, on_delete: :delete_all),
          null: false

      add :state, :support_reminder_state, null: false, default: "queued"
      add :claim_token, :binary_id
      add :claimed_at, :utc_datetime_usec
      add :attempt_count, :integer, null: false, default: 0
      add :sent_at, :utc_datetime_usec
      add :recipient_email, :string
      add :last_error, :text

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:support_unanswered_reminders, [:session_id, :anchor_message_id])
    create index(:support_unanswered_reminders, [:state, :claimed_at])
  end

  def down do
    drop table(:support_unanswered_reminders)
    drop table(:support_rate_limits)
    drop table(:support_ticket_entries)
    drop table(:support_tickets)
    drop table(:support_messages)
    drop table(:support_sessions)

    execute "DROP TYPE support_reminder_state"
    execute "DROP TYPE support_ticket_entry_kind"
    execute "DROP TYPE support_ticket_source"
    execute "DROP TYPE support_ticket_priority"
    execute "DROP TYPE support_ticket_status"
    execute "DROP TYPE support_message_visibility"
    execute "DROP TYPE support_message_sender_type"
    execute "DROP TYPE support_responder_mode"
    execute "DROP TYPE support_session_status"
  end
end
