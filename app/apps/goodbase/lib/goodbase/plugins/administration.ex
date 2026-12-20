defmodule GoodBase.Plugins.Administration do
  @moduledoc """
  Redacted plugin inventory. Transports must require browser or delegated
  human OAuth authentication before constructing a membership scope.
  """
  alias GoodBase.Accounts.Scope
  alias GoodBase.Plugins
  alias GoodBase.Plugins.{Activation, ActivationCatalog, Diagnostics, Installed, Store}

  @doc "Lists the account’s admitted plugins and retained bindings with redacted settings metadata."
  def list(scope) do
    with {:ok, rows} <- Activation.list(scope), do: {:ok, Enum.map(rows, &detail/1)}
  end

  @doc "Returns the authorized binding and installed contract for a single plugin."
  def get(scope, id) do
    with {:ok, row} <- Diagnostics.fetch(scope, id), do: {:ok, detail(row)}
  end

  @doc "Reads only redacted diagnostics, rejecting a stale screen or binding generation."
  def diagnostics(scope, id, revision, generation) do
    case Diagnostics.fetch(scope, id) do
      {:ok, %{revision: ^revision, generation: ^generation, diagnostics: status}} -> {:ok, status}
      {:ok, _} -> {:error, :stale}
      error -> error
    end
  end

  defdelegate enable(scope, id, attrs, revision), to: Activation
  defdelegate configure(scope, id, attrs, revision), to: Activation
  defdelegate disable(scope, id, revision), to: Activation

  @doc "Lists deployment versions and readiness for a superadmin without account data."
  def inventory(scope) do
    if Scope.superadmin?(scope) do
      {:ok,
       for(
         {id, p} <- Enum.sort(Plugins.catalog().by_id),
         host = Store.installation(id),
         do: %{
           id: id,
           activation: p.activation,
           enabled: host.enabled,
           assignments: Store.assignments(id, p.activation),
           version: p.version,
           ready:
             host.status not in [:blocked, :interrupted] and
               ready(fn -> Installed.ready?(nil, id) end),
           missing: get_in(Plugins.catalog().activation, [id, :surface, :missing])
         }
       )}
    else
      {:error, :unauthorized}
    end
  end

  defp detail(row) do
    id = row.plugin_id
    plugin = Plugins.catalog().by_id[id]
    entry = ActivationCatalog.entries()[id]

    installed =
      if entry do
        %{
          version: plugin && plugin.version,
          contract_id: entry.contract_id,
          settings_version: entry.settings_version,
          fields: entry.settings,
          secret_slots: entry.secret_slots,
          capabilities: entry.capabilities,
          workers: workers(row, entry),
          hooks: if(plugin, do: Enum.map(plugin.handlers, & &1.key), else: []),
          permissions: Map.new(get_in(entry, [:surface, :permissions]) || []),
          operations: get_in(entry, [:surface, :operations]),
          missing: get_in(entry, [:surface, :missing]),
          ready: ready(fn -> ActivationCatalog.adapter(:catalog).ready?(row.account_id, id) end)
        }
      end

    Map.put(row, :installed, installed)
  end

  defp workers(%{diagnostics: status}, _), do: Enum.filter(status.workers, &(&1.kind == :worker))

  defp workers(row, entry) do
    for key <- Enum.sort(Map.keys(entry.workers)) do
      %{key: key, desired: row.enabled and key in row.capabilities, observed: :unavailable}
    end
  end

  defp ready(fun) do
    fun.() == true
  catch
    _, _ -> false
  end
end
