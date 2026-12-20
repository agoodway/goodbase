defmodule GoodBase.Release.Ledger do
  @moduledoc "Persists verified deployment identities and phase receipts under the release lock."
  import Ecto.Query, only: [from: 2]
  alias GoodBase.DataMigration.{Deployment, Runner, Store}
  alias GoodBase.Repo

  @bootstrap 20_261_226_090_000
  @receipts "data_migration_receipts"

  @doc "Check whether the deployment ledger has been bootstrapped."
  @spec installed?() :: boolean()
  def installed? do
    Repo.query!("SELECT to_regclass('data_migration_deployments') IS NOT NULL").rows == [[true]]
  end

  @doc "Reject unsigned mutations once an intent has been admitted."
  @spec standalone!() :: :ok
  def standalone! do
    if installed?() and Repo.exists?(Deployment), do: raise("coordinated deployment required")
    :ok
  end

  @doc "Bootstrap if needed and admit a verified intent after checking history."
  @spec admit!(map()) :: Deployment.t()
  def admit!(intent) do
    unless installed?() do
      Code.require_file(
        Application.app_dir(
          :goodbase,
          "priv/repo/migrations/#{@bootstrap}_create_data_migrations.exs"
        )
      )

      :ok = Ecto.Migrator.up(Repo, @bootstrap, GoodBase.Repo.Migrations.CreateDataMigrations)
    end

    if Repo.exists?(from d in Deployment, where: d.environment != ^intent.environment),
      do: raise("deployment environment mismatch")

    :ok = Runner.preflight()
    {:ok, row} = Store.begin_deploy(intent)
    row
  end

  @doc "Read the latest deployment, separate asynchronous counts and required receipts."
  @spec status() :: map()
  def status do
    case installed?() && Repo.one(from d in Deployment, order_by: [desc: d.generation], limit: 1) do
      %Deployment{} = row -> deployment_status(row)
      _ -> %{status: :uncoordinated}
    end
  end

  defp deployment_status(row) do
    Deployment.identity(row)
    |> Map.delete(:plan_digest)
    |> Map.merge(%{
      migration_plan_digest: row.plan_digest,
      migrate: status(row, "migrate"),
      postdeploy: status(row, "postdeploy"),
      postdeploy_started: not is_nil(receipt(row, "postdeploy_started")),
      background_pending: pending(row, "background"),
      cleanup_pending: pending(row, "cleanup")
    })
  end

  defp pending(row, phase) do
    Repo.one(
      from r in "data_migration_runs",
        join: d in "data_migration_definitions",
        on: d.id == r.definition_id,
        where:
          r.deployment_id == ^row.id and d.phase == ^phase and
            r.status not in ["completed", "retired"],
        select: count(r.id)
    )
  end

  defp status(row, key), do: if(receipt(row, key), do: "ok", else: "pending")

  @doc "Read a completed phase count, including zero for an empty phase."
  @spec receipt(Deployment.t(), String.t()) :: integer() | nil
  def receipt(row, key) do
    Repo.one(
      from r in @receipts,
        where: r.deployment_id == ^row.id and r.phase == ^key,
        select: r.completed
    )
  end

  @doc "Commit the operation and its receipt together under the current generation."
  @spec once!(Deployment.t(), String.t(), (-> integer())) :: integer()
  def once!(row, key, fun) do
    {:ok, count} =
      Repo.transact(
        fn ->
          with {:ok, current} <- Store.verify_deploy(row) do
            {:ok, receipt(current, key) || record!(current, key, fun.())}
          end
        end,
        timeout: :infinity
      )

    count
  end

  defp record!(row, key, count) when is_integer(count) do
    {1, _} = Repo.insert_all(@receipts, [%{deployment_id: row.id, phase: key, completed: count}])
    count
  end
end
