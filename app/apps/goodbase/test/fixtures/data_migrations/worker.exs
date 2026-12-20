defmodule Rehearsal.Copy do
  use GoodBase.DataMigration,
    owner: "rehearsal",
    version: 1,
    phase: :post_deploy,
    batch_size: 1,
    dependencies: [{"goodbase.plugin_sync", 1}]

  @impl true
  def run_batch(_, cursor, 1) do
    next = (cursor || 0) + 1

    %{num_rows: 1} =
      GoodBase.Repo.query!(
        """
        UPDATE sample SET copies = copies + 1 WHERE account_id = 1 AND item = $1
        """,
        [next]
      )

    case {System.fetch_env!("STEP"), next} do
      {"fail", 1} -> {:error, "private-payload-49120"}
      {"crash", 2} -> System.halt(77)
      {_, 3} -> {:done, 1}
      _ -> {:continue, next, 1}
    end
  end
end

defmodule Rehearsal.PriorWorker do
  alias GoodBase.DataMigration.Context
  use GoodBase.DataMigration, owner: "prior", version: 1, mode: :reconcile, phase: :background

  @impl true
  def run_batch(ctx, nil, _) do
    File.touch!("suspended")

    :ok =
      Enum.reduce_while(1..200, nil, fn _, _ ->
        if File.exists?("resume"), do: {:halt, :ok}, else: {:cont, Process.sleep(100)}
      end)

    true = File.exists?("resume")

    {:error, :stale_deployment} =
      Context.with_claim(ctx, fn _ ->
        GoodBase.Repo.query!("UPDATE sample SET copies=99 WHERE account_id=2")
        {:ok, :unexpected}
      end)

    File.touch!("fenced")
    {:done, 0}
  end
end

import Ecto.Query, only: [from: 2]
alias GoodBase.DataMigration.{Run, Runner, Store}
alias GoodBase.{Release, Repo}
Application.ensure_loaded(:goodbase)
Code.require_file("plugin.exs", __DIR__)
sources = Application.fetch_env!(:goodbase, :extra_data_migrations)

Application.put_env(
  :goodbase,
  :extra_data_migrations,
  sources ++ [copy: {"rehearsal", Rehearsal.Copy}, prior: {"prior", Rehearsal.PriorWorker}]
)

plan = Release.Protocol.plan(GoodBase.Plugins.Deployment.plan!())
step = System.fetch_env!("STEP")
generation = if step in ["supersede", "repair"], do: 2, else: 1
id = "rotation-#{generation}"
digest = "sha256:" <> String.duplicate("a", 64)
fingerprint = plan.plugin_fingerprint
{public, private} = :crypto.generate_key(:eddsa, :ed25519, File.read!("seed"))
System.put_env("GOODBASE_DEPLOY_PUBLIC_KEY", Base.encode64(public))
phase = if step in ["migrate", "supersede", "unsigned"], do: "migrate", else: "postdeploy"

message =
  JSON.encode!([
    phase,
    "local",
    id,
    generation,
    digest,
    fingerprint,
    plan.build_id,
    plan.migration_plan_digest
  ])

signature = :crypto.sign(:eddsa, :none, message, [private, :ed25519])

proof =
  if step in ["unsigned", "unverified"],
    do: "invalid",
    else: Base.url_encode64(signature, padding: false)

intent = %{
  environment: "local",
  deployment_id: id,
  generation: generation,
  digest: digest,
  plugin_fingerprint: fingerprint,
  proof: proof
}

case phase do
  "migrate" ->
    for {key, value} <- intent do
      System.put_env("GOODBASE_DEPLOY_" <> String.upcase(to_string(key)), to_string(value))
    end

    :ok = Release.migrate()

  "postdeploy" ->
    if step == "crash" do
      {:ok, :ok, _} =
        Ecto.Migrator.with_repo(Repo, fn _ ->
          [%Run{status: :failed, progress: 0, error_code: "migration_error"} = run] =
            Repo.all(from r in Run, where: r.status == :failed)

          {:ok, _} = Store.transition(run.id, run.revision, :retry, Ecto.UUID.generate())
          :ok
        end)
    end

    if step == "stale" do
      {:ok, :ok, _} =
        Ecto.Migrator.with_repo(Repo, fn _ ->
          id =
            Repo.one!(
              from r in Run,
                join: d in "data_migration_definitions",
                on: r.definition_id == d.id,
                where: d.owner == "prior",
                select: r.id
            )

          {:error, :stale_deployment} = Runner.step(id, :old_worker)
          true = File.exists?("fenced")
          :ok
        end)
    end

    result = Release.postdeploy(intent)
    IO.puts(JSON.encode!(elem(result, 1)))

    case step do
      "unverified" -> {:error, %{failures: ["invalid_intent"]}} = result
      "fail" -> {:error, %{failures: ["migration_blocked"]}} = result
      "stale" -> {:error, %{status: :stale}} = result
      _ -> {:ok, %{status: :ok, completed: 2}} = result
    end
end
