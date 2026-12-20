defmodule GoodBase.Plugins.Host do
  @moduledoc """
  Deployment sync and trusted superadmin commands. Call sync after all nodes have rolled out.
  Configuration callbacks provide complete replacement attributes or :default.
  """
  import Ecto.Query
  alias GoodBase.Accounts.{Account, Scope, User}
  alias GoodBase.{Audit, Plugins, Repo}
  alias GoodBase.DataMigration.Definition

  alias GoodBase.Plugins.{
    ActivationCatalog,
    Binding,
    Cache,
    Installation,
    Management,
    Projections,
    Settings,
    Store
  }

  @doc "Reads the host revision without exposing immutable secret references."
  def installation(id), do: redact(Store.installation(id))

  @doc "Enables a host installation with complete approved attributes."
  def enable(scope, id, attrs, revision), do: change(scope, nil, id, :enable, attrs, revision)
  @doc "Replaces configuration on an enabled installation."
  def configure(scope, id, attrs, revision),
    do: change(scope, nil, id, :configure, attrs, revision)

  @doc "Retires all installation generations."
  def disable(scope, id, revision), do: change(scope, nil, id, :disable, nil, revision)
  @doc "Creates an account assignment."
  def assign(scope, account, id, attrs, revision) when is_binary(account),
    do: change(scope, account, id, :enable, attrs, revision)

  @doc "Replaces an active assignment."
  def update(scope, account, id, attrs, revision) when is_binary(account),
    do: change(scope, account, id, :configure, attrs, revision)

  @doc "Retires a managed assignment."
  def revoke(scope, account, id, revision) when is_binary(account),
    do: change(scope, account, id, :disable, nil, revision)

  defp change(scope, account, id, op, attrs, revision) do
    with :ok <- authorize(scope),
         {:ok, row} <- load(account, id, op, revision),
         {:ok, data} <- Management.prepare(row, op, attrs),
         {:ok, saved} <- commit(scope, row, op, attrs, data) do
      if is_nil(account) do
        notify_installation_change(id)
        Projections.repair()
      end

      {:ok, saved}
    end
  rescue
    _ -> {:error, :unavailable}
  end

  defp authorize(scope) do
    if Scope.superadmin?(scope) and is_nil(scope.admin_api_key) and
         Repo.one(
           from u in User, where: u.id == ^scope.user.id, select: u.superadmin, lock: "FOR SHARE"
         ) == true,
       do: :ok,
       else: {:error, :unauthorized}
  end

  defp load(account, id, op, revision) do
    mode = if account, do: :managed, else: :installation
    row = if account, do: Store.get(account, id), else: Store.installation(id)

    cond do
      ActivationCatalog.mode(id) != mode -> {:error, :not_found}
      row.revision !== revision -> {:error, :stale}
      row.revision > 0 and row.mode != mode -> {:error, :stale}
      true -> transition(%{row | mode: mode}, op)
    end
  end

  defp transition(%{enabled: false}, :configure), do: {:error, :invalid_state}
  defp transition(%{revision: 0}, :disable), do: {:error, :invalid_state}
  defp transition(row, _), do: {:ok, row}

  defp commit(scope, row, op, attrs, data) do
    Repo.transact(fn ->
      with :ok <- Store.host_lock(),
           :ok <- authorize(scope),
           :ok <- account_lock(row.account_id, op),
           {:ok, ^row} <- load(row.account_id, row.plugin_id, op, row.revision),
           :ok <- recheck(row, op, attrs, data) do
        persist(scope, row, op, data)
      else
        {:ok, _} -> {:error, :stale}
        error -> error
      end
    end)
  end

  defp account_lock(nil, _), do: :ok

  defp account_lock(id, op) do
    status = Repo.one(from a in Account, where: a.id == ^id, select: a.status, lock: "FOR SHARE")

    if status == :active or (status == :suspended and op == :disable),
      do: Store.exclusive(id),
      else: {:error, :unavailable}
  end

  defp recheck(_, :disable, _, _), do: :ok

  defp recheck(row, _, attrs, data) do
    with {:ok, normalized} <- Settings.normalize(row, attrs) do
      if normalized == Map.delete(data, :enabled), do: :ok, else: {:error, :stale}
    end
  end

  defp persist(scope, %Binding{} = row, op, data) do
    Management.apply_change(scope, row, op, data)
  end

  defp persist(scope, row, op, data) do
    dependents = Plugins.catalog().dependents[row.plugin_id] || []

    cond do
      op == :disable and needed?(dependents) ->
        {:error, :conflict}

      op == :enable and row.enabled and Map.take(row, Map.keys(data)) != data ->
        {:error, :invalid_state}

      true ->
        status = if data.enabled, do: :active, else: :disabled
        {:ok, redact(save(scope, row, Map.put(data, :status, status)))}
    end
  end

  defp needed?([]), do: false

  defp needed?(ids) do
    Repo.exists?(from b in Binding, where: b.enabled and b.plugin_id in ^ids) or
      Repo.exists?(from i in Installation, where: i.enabled and i.plugin_id in ^ids)
  end

  @doc "Deployment-only, idempotent sync. Returns redacted status by admission."
  def sync do
    case reconcile() do
      {:retry, _} -> raise "installation lock busy, retry plugin sync"
      {_, %{plugins: statuses}} -> {:ok, statuses}
    end
  end

  @doc "Reconcile each installation and projection batch in a separately fenced transaction."
  @spec reconcile(function()) :: {:ok | :retry | :error, map()}
  def reconcile(transaction \\ &Repo.transact/1) do
    catalog = Plugins.catalog()

    removed =
      Repo.all(
        from i in Installation,
          where: i.status != :removed,
          order_by: i.plugin_id,
          select: i.plugin_id
      ) -- catalog.order

    plugins = Map.new(removed ++ catalog.order, fn id -> {id, sync_one(id, transaction, 3)} end)
    active = Enum.filter(catalog.order, &(plugins[&1] == :active))
    repairs = Projections.repair_report(active, transaction)
    statuses = Map.values(plugins) ++ Enum.map(Map.values(repairs), & &1.status)
    {severity(statuses), %{plugins: plugins, repairs: repairs}}
  end

  defp severity(statuses) do
    cond do
      Enum.any?(
        statuses,
        &(&1 not in [:active, :disabled, :removed, :scoped, :ok, :busy, :stale])
      ) ->
        :error

      Enum.any?(statuses, &(&1 in [:busy, :stale])) ->
        :retry

      true ->
        :ok
    end
  end

  defp sync_one(id, transaction, attempts) do
    old = Store.installation(id)
    data = desired(old, Plugins.catalog().by_id[id])

    result =
      transaction.(fn ->
        with :ok <- Store.host_lock(),
             true <- Store.installation(id).revision == old.revision do
          {:ok, save({:system, "plugin_sync"}, old, data)}
        else
          false -> {:error, :stale}
          error -> error
        end
      end)

    case result do
      {:ok, row} ->
        notify_installation_change(id)
        row.status

      {:error, :stale} when attempts > 1 ->
        sync_one(id, transaction, attempts - 1)

      {:error, :unavailable} ->
        :busy

      {:error, reason} when reason in [:stale, :stale_claim, :stale_deployment] ->
        reason

      {:error, _} ->
        :failed
    end
  rescue
    _ -> :failed
  end

  defp desired(_, nil),
    do: %{enabled: false, status: :removed, capabilities: [], settings: %{}, secret_refs: %{}}

  defp desired(old, plugin) do
    entry = Map.fetch!(ActivationCatalog.entries(), plugin.id)

    base = %{
      mode: plugin.activation,
      enabled: false,
      status: :scoped,
      contract_id: entry.contract_id,
      settings_version: entry.settings_version,
      capabilities: [],
      settings: %{},
      secret_refs: %{}
    }

    cond do
      plugin.activation != :installation ->
        base

      old.status == :disabled ->
        if old.contract_id == entry.contract_id, do: %{}, else: %{base | status: :disabled}

      true ->
        defaults(old, entry, base)
    end
  end

  defp defaults(old, entry, base) do
    callback = Application.get_env(:goodbase, Plugins, [])[:host_configuration]
    requested = if callback, do: callback.configuration(old.plugin_id), else: :default
    same = old.contract_id == entry.contract_id and old.status in [:active, :interrupted]

    attrs =
      case requested do
        :default when same ->
          %{
            contract_id: old.contract_id,
            settings_version: old.settings_version,
            capabilities: old.capabilities,
            settings: old.settings,
            secret_refs: Map.new(entry.secret_slots, fn {key, _} -> {key, :keep} end)
          }

        :default ->
          %{
            contract_id: entry.contract_id,
            settings_version: entry.settings_version,
            capabilities: entry.capabilities,
            settings: %{},
            secret_refs: Map.new(entry.secret_slots, fn {key, _} -> {key, :clear} end)
          }

        explicit ->
          explicit
      end

    row = %{old | mode: :installation, secret_refs: if(same, do: old.secret_refs, else: %{})}

    case Management.prepare(row, :enable, attrs) do
      {:ok, data} -> Map.merge(data, %{mode: :installation, status: :active})
      _ -> blocked(old, base)
    end
  catch
    _, _ -> blocked(old, base)
  end

  defp blocked(old, base) do
    if old.contract_id == base.contract_id and old.status in [:active, :interrupted],
      do: %{enabled: false, status: :interrupted},
      else: %{base | status: :blocked}
  end

  defp save(actor, row, data) do
    if Definition.digest(Map.take(row, Map.keys(data))) ==
         Definition.digest(data) do
      row
    else
      changes = Map.merge(data, %{revision: row.revision + 1, generation: Ecto.UUID.generate()})

      saved =
        Repo.insert_or_update!(Ecto.Changeset.change(row, changes),
          log: false,
          telemetry_event: nil
        )

      Projections.retire(saved)

      Audit.log(actor, "plugin.installation_changed", {"plugin_installation", saved.plugin_id},
        metadata: %{"mode" => saved.mode, "status" => saved.status, "revision" => saved.revision}
      )

      saved
    end
  end

  defp notify_installation_change(plugin_id) do
    Cache.evict_installation(plugin_id)

    try do
      Phoenix.PubSub.broadcast(
        GoodBase.PubSub,
        "goodbase:plugin_installations",
        {:installation_changed, plugin_id}
      )
    catch
      _, _ -> :ok
    end
  end

  defp redact(row), do: Map.drop(Map.from_struct(row), [:__meta__, :secret_refs])
end
