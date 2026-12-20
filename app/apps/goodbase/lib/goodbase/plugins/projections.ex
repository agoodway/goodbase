defmodule GoodBase.Plugins.Projections do
  @moduledoc false
  import Ecto.Query
  require Logger
  alias GoodBase.Accounts.Account
  alias GoodBase.DataMigration.Definition
  alias GoodBase.Plugins

  alias GoodBase.Plugins.{
    ActivationCatalog,
    Binding,
    Installation,
    Lease,
    Management,
    Reconciler,
    Store
  }

  alias GoodBase.Repo

  @page 200

  @doc "Seeds a newly inserted account while it is still private to the creating transaction."
  def provision(account) do
    for id <- Plugins.catalog().order, Plugins.catalog().by_id[id].activation == :installation do
      source = Store.installation(id)

      with true <- source.enabled and ActivationCatalog.mode(id) == :installation,
           {:error, reason} <- project(account, source) do
        Repo.rollback(reason)
      end
    end

    :ok
  end

  @doc "Repairs only missing or outdated projections, with bounded transactions."
  def repair do
    ids =
      Enum.filter(
        Plugins.catalog().order,
        &(Plugins.catalog().by_id[&1].activation == :installation)
      )

    for {id, result} <- repair_report(ids, &Repo.transact/1), result.status != :ok do
      Logger.warning("Plugin projection repair failed for #{id}")
    end

    :ok
  end

  @doc "Report repair outcomes by plugin without exposing account identifiers."
  @spec repair_report([String.t()], function()) :: map()
  def repair_report(ids, transaction) do
    Map.new(ids, fn id ->
      {id, repair(id, nil, transaction, %{status: :ok, conflicts: 0, repaired: 0})}
    end)
  end

  defp repair(id, cursor, transaction, report) do
    case batch(id, cursor, transaction, report) do
      {:ok, {nil, done}} -> done
      {:ok, {next, updated}} -> repair(id, next, transaction, updated)
      {:error, :busy} when report.status == :ok -> %{report | status: :busy}
      {:error, _} -> %{report | status: :failed}
    end
  end

  defp batch(id, cursor, transaction, report) do
    transaction.(fn ->
      case Repo.query!(
             "SELECT pg_try_advisory_xact_lock_shared(hashtextextended('goodbase:installations',0))"
           ).rows do
        [[false]] -> {:error, :busy}
        [[true]] -> repair_page(Store.installation(id), cursor, report)
      end
    end)
  rescue
    _ -> {:error, :failed}
  end

  defp repair_page(source, cursor, report) do
    if source.enabled and ActivationCatalog.mode(source.plugin_id) == :installation do
      accounts = pending(source, cursor)
      updated = Enum.reduce(accounts, report, &repair_account(&1, source, &2))
      {:ok, {if(length(accounts) == @page, do: List.last(accounts)), updated}}
    else
      {:ok, {nil, report}}
    end
  end

  defp repair_account(account, source, report) do
    case Store.exclusive(account) do
      :ok ->
        case project(account, source) do
          :ok -> %{report | repaired: report.repaired + 1}
          :unchanged -> report
          {:error, :conflict} -> %{report | status: :failed, conflicts: report.conflicts + 1}
          {:error, _} -> %{report | status: :failed}
        end

      {:error, _} ->
        %{report | status: :failed}
    end
  end

  defp pending(source, cursor) do
    accounts = if cursor, do: from(a in Account, where: a.id > ^cursor), else: Account

    Repo.all(
      from a in accounts,
        join: i in Installation,
        on: i.plugin_id == ^source.plugin_id,
        left_join: b in Binding,
        on: b.account_id == a.id and b.plugin_id == ^source.plugin_id,
        where:
          fragment(
            "ROW(?,?,?,?,?,?,?,?) IS DISTINCT FROM ROW(?,?,?,?,?,?,?,?)",
            b.source_generation,
            b.mode,
            b.contract_id,
            b.enabled,
            b.settings_version,
            b.capabilities,
            b.settings,
            b.secret_refs,
            i.generation,
            i.mode,
            i.contract_id,
            i.enabled,
            i.settings_version,
            i.capabilities,
            i.settings,
            i.secret_refs
          ),
        order_by: a.id,
        lock: fragment("FOR SHARE OF ?", a),
        select: a.id,
        limit: @page
    )
  end

  defp project(account, source) do
    old = Store.get(account, source.plugin_id, true)

    projected =
      source
      |> Map.take([
        :mode,
        :contract_id,
        :settings_version,
        :capabilities,
        :settings,
        :secret_refs,
        :enabled
      ])
      |> Map.put(:source_generation, source.generation)

    if old.revision > 0 and
         Definition.digest(Map.take(old, Map.keys(projected))) == Definition.digest(projected) do
      :unchanged
    else
      attrs =
        Map.merge(projected, %{
          generation: Ecto.UUID.generate(),
          revision: old.revision + 1
        })

      case Management.conflicts(struct!(old, attrs)) do
        :ok -> save(old, attrs)
        error -> error
      end
    end
  end

  @doc "Clears approvals when authority changes, while preserving revision monotonicity."
  def retire(%Installation{} = source) do
    if source.mode != :installation or not source.enabled do
      rows = from b in Binding, where: b.plugin_id == ^source.plugin_id
      same = dynamic([b], b.mode == ^source.mode and b.contract_id == ^source.contract_id)

      if source.status not in [:scoped, :removed] do
        retire_rows(where(rows, ^same), [])
      end

      clear =
        if source.status == :removed, do: rows, else: where(rows, ^dynamic([b], not (^same)))

      retire_rows(clear,
        mode: source.mode,
        source_generation: if(source.mode == :installation, do: source.generation),
        contract_id: source.contract_id,
        settings_version: source.settings_version,
        capabilities: [],
        settings: %{},
        secret_refs: %{}
      )
    end
  end

  defp retire_rows(rows, attrs) do
    query =
      from b in rows,
        update: [
          inc: [revision: 1],
          set: [
            enabled: false,
            generation: fragment("gen_random_uuid()"),
            updated_at: ^DateTime.utc_now()
          ]
        ],
        select: {b.id, b.account_id, b.plugin_id, b.revision}

    {_, retired} = Repo.update_all(query, [set: attrs], log: false, telemetry_event: nil)
    Lease.revoke_bindings(Enum.map(retired, &elem(&1, 0)))

    Repo.after_commit(fn ->
      Enum.each(retired, fn {_, account, plugin, revision} ->
        Reconciler.notify(account, plugin, revision)
      end)
    end)
  end

  defp save(old, attrs) do
    row =
      Repo.insert_or_update!(Ecto.Changeset.change(old, attrs), log: false, telemetry_event: nil)

    Lease.revoke(row)
    Repo.after_commit(fn -> Reconciler.notify(row.account_id, row.plugin_id, row.revision) end)
  end
end
