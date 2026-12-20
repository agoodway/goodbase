defmodule GoodBase.Repo.Migrations.AddReportedContextToSupportTickets do
  @moduledoc """
  Adds a `reported_context` JSONB snapshot column to `support_tickets` so each
  ticket retains the page, account role, browser/OS diagnostics, diagnostic ID,
  and attached screenshots captured when the ticket was filed.
  """
  use Ecto.Migration

  def change do
    alter table(:support_tickets) do
      add :reported_context, :map, null: false, default: %{}
    end
  end
end
