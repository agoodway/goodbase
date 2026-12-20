defmodule GoodBase.DataMigration.Notifications do
  @moduledoc """
  Register under :extra_notification_sources and call sweep/0 from the
  dispatcher outside worker transactions. Committed events are the outbox.
  """
  @behaviour GoodBase.Notifications.Source
  import Ecto.Query
  alias GoodBase.Accounts.{Scope, User}
  alias GoodBase.DataMigration.Event
  alias GoodBase.Notifications.Kind
  alias GoodBase.Repo
  @kind "data_migrations:failure"

  @impl true
  def key, do: "data_migrations"
  @impl true
  def name, do: "Data migrations"
  @impl true
  def kinds do
    [
      %Kind{
        name: @kind,
        label: "Migration failures",
        description: "A migration needs operator attention",
        scope: :system,
        defaults: %{in_app: :immediate, email: :off}
      }
    ]
  end

  @impl true
  def render(_, scope) do
    %{
      title: "A data migration needs attention",
      body: nil,
      path: if(Scope.superadmin?(scope), do: "/admin/data-migrations")
    }
  end

  @doc "Deliver up to 50 terminal transitions, independently of execution and retry accounting."
  @spec sweep() :: {:ok, non_neg_integer()} | {:error, :delivery_failed}
  def sweep do
    Repo.transact(fn ->
      events =
        Repo.all(
          from e in Event,
            left_join: a in "data_migration_alerts",
            on: a.event_id == e.id,
            where:
              is_nil(a.event_id) and e.action in ["parked", "checkpoint"] and
                e.status in ["failed", "needs_review"],
            order_by: e.id,
            limit: 50,
            lock: fragment("FOR UPDATE OF ? SKIP LOCKED", e)
        )

      users = Repo.all(from u in User, where: u.superadmin, select: u.id)

      for e <- events do
        {:ok, _} =
          GoodBase.Notifications.notify(nil, @kind, users,
            subject: {"data_migration", e.run_id},
            dedupe_key: "#{e.run_id}:#{e.revision}"
          )

        Repo.insert_all("data_migration_alerts", [%{event_id: e.id}], on_conflict: :nothing)
      end

      {:ok, length(events)}
    end)
  rescue
    _ -> {:error, :delivery_failed}
  end
end
