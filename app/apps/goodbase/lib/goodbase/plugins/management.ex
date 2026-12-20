defmodule GoodBase.Plugins.Management do
  @moduledoc false
  alias GoodBase.Accounts.Scope
  alias GoodBase.Audit
  alias GoodBase.Authorization
  alias GoodBase.Hooks
  alias GoodBase.Plugins.{ActivationCatalog, Binding, Lease, Reconciler, Settings, Store}
  alias GoodBase.Repo

  @doc "Authorizes a human member and returns redacted account inventory."
  def read(scope, id, op) do
    with :ok <- authorize(scope, "plugins:view", %{operation: op, plugin_id: id}) do
      inventory(scope.account.id, id, op)
    end
  rescue
    _ -> {:error, :unavailable}
  end

  defp inventory(account, id, :get) do
    case ActivationCatalog.entries()[id] do
      %{activation: :installation, native: true} = entry ->
        {:ok, installation(account, id, entry)}

      _ ->
        row = Store.get(account, id)
        with :ok <- known(row), do: {:ok, project(row)}
    end
  end

  defp inventory(account, _, :list) do
    entries = ActivationCatalog.entries()

    known =
      Map.new(entries, fn {id, _} ->
        {id, %Binding{account_id: account, plugin_id: id}}
      end)

    rows = Map.new(Store.inventory(account), &{&1.plugin_id, &1})

    {:ok,
     known
     |> Map.merge(rows)
     |> Map.values()
     |> Enum.filter(fn row ->
       visible?(row) or match?(%{activation: :installation, native: true}, entries[row.plugin_id])
     end)
     |> Enum.sort_by(& &1.plugin_id)
     |> Enum.map(fn row ->
       case entries[row.plugin_id] do
         %{activation: :installation, native: true} = entry ->
           installation(account, row.plugin_id, entry)

         _ ->
           project(row)
       end
     end)}
  end

  defp authorize(%Scope{execution: nil, impersonator: nil} = scope, permission, resource) do
    with {:membership, id} <- Scope.principal(scope),
         {:ok, %{account_user: %{id: ^id}}} <-
           Authorization.authorize(scope, permission, resource) do
      :ok
    else
      _ -> {:error, :unauthorized}
    end
  end

  defp authorize(_, _, _), do: {:error, :unauthorized}

  @doc "Preflights versions and repeats authorization and validation under lock."
  def change(scope, id, op, attrs, revision) do
    resource = %{operation: op, plugin_id: id}

    with :ok <- authorize(scope, "plugins:manage", resource),
         :ok <- editable(id),
         account = scope.account.id,
         {:ok, prepared} <- preflight(Store.get(account, id), op, attrs, revision) do
      Authorization.permission_transaction(scope, "plugins:manage", resource, fn resolved ->
        locked_change(scope, resolved, resource, attrs, revision, prepared)
      end)
    end
  rescue
    _ -> {:error, :unavailable}
  end

  defp locked_change(scope, resolved, %{operation: op, plugin_id: id}, attrs, revision, prepared) do
    account = scope.account.id

    with true <-
           resolved.account_user.id == scope.account_user.id and
             Repo.get!(GoodBase.Accounts.Account, account).status == :active,
         :ok <- editable(id),
         :ok <- Store.exclusive(account),
         row = Store.get(account, id, true),
         :ok <- check(row, op, revision),
         {:ok, ^prepared} <- normalize(row, op, attrs) do
      apply_change(scope, row, op, prepared)
    else
      false -> {:error, :unauthorized}
      {:ok, _} -> {:error, :stale}
      error -> error
    end
  end

  defp editable(id) do
    if match?(%{activation: :installation, native: true}, ActivationCatalog.entries()[id]),
      do: {:error, :host_managed},
      else: :ok
  end

  defp visible?(row),
    do: row.mode == :account and ActivationCatalog.mode(row.plugin_id) == :account

  defp known(row), do: if(visible?(row), do: present(row), else: {:error, :not_found})

  defp present(%{revision: 0, plugin_id: id}) do
    if Map.has_key?(ActivationCatalog.entries(), id), do: :ok, else: {:error, :not_found}
  end

  defp present(_), do: :ok

  defp check(row, op, rev) do
    with :ok <- known(row) do
      cond do
        row.revision !== rev -> {:error, :stale}
        op == :configure and not row.enabled -> {:error, :invalid_state}
        true -> :ok
      end
    end
  end

  defp normalize(_, :disable, _), do: {:ok, %{enabled: false}}

  defp normalize(row, _, attrs) do
    with {:ok, data} <- Settings.normalize(row, attrs), do: {:ok, Map.put(data, :enabled, true)}
  end

  @doc "Validates host configuration and verifies immutable secret references."
  def prepare(row, op, attrs) do
    with {:ok, data} <- normalize(row, op, attrs),
         {:ok, _} <- Settings.secrets(row, Map.get(data, :secret_refs, %{}), :verify),
         do: {:ok, data}
  end

  defp preflight(row, op, attrs, rev) do
    with :ok <- check(row, op, rev),
         {:ok, data} <- prepare(row, op, attrs) do
      {:ok, data}
    else
      {:error, :secret_provider} -> {:error, :unavailable}
      error -> error
    end
  end

  @doc "Commits an authorized account or managed change under the account lock."
  def apply_change(scope, row, op, data) do
    changed = Enum.filter(Map.keys(data), &(Map.fetch!(row, &1) !== data[&1]))

    cond do
      changed == [] ->
        {:ok, project(row)}

      op == :enable and row.enabled ->
        {:error, :invalid_state}

      true ->
        next = struct!(row, data)

        with :ok <- conflicts(next) do
          generation = if next.enabled, do: Ecto.UUID.generate(), else: row.generation
          changes = Map.merge(data, %{revision: row.revision + 1, generation: generation})

          saved =
            Repo.insert_or_update!(Ecto.Changeset.change(row, changes),
              log: false,
              telemetry_event: nil
            )

          Lease.revoke(saved)
          audit(scope, op, row, saved, changed)

          Repo.after_commit(fn ->
            Reconciler.notify(saved.account_id, saved.plugin_id, saved.revision)
          end)

          {:ok, project(saved)}
        end
    end
  end

  @doc "Checks account override and dependency reservations under the activation lock."
  def conflicts(%{enabled: false} = row), do: ActivationCatalog.allow_disable(row)

  def conflicts(row) do
    case override_keys([row]) do
      {:ok, []} -> :ok
      {:ok, keys} -> check_overrides(row, keys)
      error -> error
    end
  end

  defp check_overrides(row, keys) do
    others = Enum.reject(Store.rows(row.account_id), &(&1.plugin_id == row.plugin_id))

    with {:ok, reserved} <- override_keys(others) do
      rules = ActivationCatalog.adapter(:rules)

      if Enum.uniq(keys) != keys or Enum.any?(keys, &(&1 in reserved or host?(&1))) or
           (not is_nil(rules) and rules.conflict?(row.account_id, keys)),
         do: {:error, :conflict},
         else: :ok
    end
  end

  @doc "Resolves occupied slots, failing closed for incompatible reservations."
  def override_keys(rows) do
    Enum.reduce_while(rows, {:ok, []}, fn row, {:ok, keys} ->
      case ActivationCatalog.compatible(row) do
        {:ok, entry} ->
          {:cont, {:ok, Map.values(Map.take(entry.overrides, row.capabilities)) ++ keys}}

        _ ->
          {:halt, {:error, :incompatible}}
      end
    end)
  end

  defp host?(key) do
    case Hooks.handlers(key) do
      {:ok, handlers} -> Enum.any?(handlers, &(&1.owner == :host and &1.mode == :override))
      :error -> false
    end
  end

  defp audit(scope, op, old, row, changed) do
    Audit.log(scope, "plugin.#{op}d", {"plugin_binding", row.id},
      metadata: %{
        "plugin_id" => row.plugin_id,
        "contract_id" => row.contract_id,
        "old_revision" => old.revision,
        "new_revision" => row.revision,
        "old_generation" => old.generation,
        "new_generation" => row.generation,
        "changed_fields" => Enum.map(changed, &Atom.to_string/1),
        "added" => row.capabilities -- old.capabilities,
        "removed" => old.capabilities -- row.capabilities
      }
    )
  end

  defp installation(account, id, entry) do
    row = Store.get(account, id)
    status = if row.enabled, do: readiness(row), else: :disabled

    %{
      mode: :installation,
      host_managed: true,
      id: nil,
      account_id: account,
      plugin_id: id,
      enabled: status == :ready,
      revision: nil,
      generation: nil,
      contract_id: entry.contract_id,
      settings_version: entry.settings_version,
      settings: %{},
      secret_slots: [],
      capabilities: if(status == :ready, do: row.capabilities, else: []),
      status: status
    }
  end

  defp project(row) do
    status = if row.enabled, do: readiness(row), else: :disabled

    row
    |> Map.take([
      :id,
      :account_id,
      :plugin_id,
      :enabled,
      :revision,
      :generation,
      :contract_id,
      :settings_version,
      :settings,
      :capabilities
    ])
    |> Map.put(:secret_slots, Enum.sort(Map.keys(row.secret_refs)))
    |> Map.merge(%{status: status, mode: :account, host_managed: false})
  end

  defp readiness(row) do
    case ActivationCatalog.lookup(row) do
      {:ok, _} -> :ready
      {:error, reason} -> {:blocked, reason}
    end
  end
end
