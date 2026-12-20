defmodule GoodBase.Plugins.ActivationCatalog do
  @moduledoc """
  Host bridge to the admitted installation. Entries are indexed by stable plugin ID.
  Readiness includes account eligibility and schema and application readiness.
  """
  alias GoodBase.Plugins
  alias GoodBase.Plugins.{Activation, Installation, Installed, LiveSubscription, Store}
  @doc "Returns validated descriptors keyed by stable plugin ID."
  @callback entries() :: %{String.t() => map()}
  @doc "Checks eligibility and local application and schema readiness."
  @callback ready?(Ecto.UUID.t(), String.t()) :: boolean()

  @doc "Returns a configured host adapter."
  def adapter(key) do
    Keyword.get_lazy(Application.get_env(:goodbase, Activation, []), key, fn -> default(key) end)
  end

  defp default(:rules), do: GoodBase.Hooks.RuleEngine
  defp default(:catalog), do: Installed

  defp default(:live) do
    if match?({GoodBase.Hooks.DeliveryAdapter, _}, GoodBase.Hooks.runtime().delivery),
      do: LiveSubscription
  end

  defp default(_), do: nil

  @doc "Reads the local installation snapshot."
  def entries do
    case adapter(:catalog) do
      nil ->
        %{}

      Installed ->
        Installed.entries()

      module ->
        entries = module.entries()
        Installed.validate_custom!(Plugins.catalog(), entries)
        entries
    end
  end

  @doc "Rejects a node whose local admission disagrees with the deployed policy."
  def mode(id) do
    catalog = Plugins.catalog()
    plugin = catalog.by_id[id]
    local = if plugin, do: plugin.activation, else: :account
    contract = plugin && (plugin[:contract_id] || catalog.activation[id].contract_id)

    case Store.policy(id) do
      nil -> local
      %{status: :removed} -> nil
      %{mode: ^local, contract_id: ^contract} -> local
      _ -> nil
    end
  end

  @doc "Checks the current authority before using any account projection."
  def current?(%Installation{plugin_id: id, mode: :installation}),
    do: match?(%{activation: :installation}, Plugins.catalog().by_id[id])

  def current?(%{mode: :installation, plugin_id: id} = row) do
    source = Store.installation(id)

    mode(id) == :installation and source.enabled and
      source.generation == row.source_generation and
      source.contract_id == row.contract_id
  end

  def current?(row), do: mode(row.plugin_id) == row.mode

  @doc "Checks compatibility before probing readiness."
  def lookup(row) do
    with {:ok, entry} <- compatible(row) do
      if ready?(row) and providers_ready?(row),
        do: {:ok, entry},
        else: {:error, :catalog}
    end
  catch
    _, _ -> {:error, :catalog}
  end

  defp ready?(row), do: adapter(:catalog).ready?(row.account_id, row.plugin_id)

  defp providers_ready?(row) do
    catalog = Plugins.catalog()

    case Map.get(catalog.requires, row.plugin_id, []) do
      [] ->
        true

      providers ->
        rows = if row.account_id, do: Map.new(Store.rows(row.account_id), &{&1.plugin_id, &1})

        required = transitive_providers(catalog, providers)

        Enum.all?(required, &provider_ready?(rows, &1))
    end
  end

  defp provider_ready?(rows, id) do
    provider = if rows, do: rows[id], else: Store.installation(id)

    not is_nil(provider) and provider.enabled and match?({:ok, _}, compatible(provider)) and
      ready?(provider)
  end

  defp transitive_providers(catalog, providers) do
    Enum.reduce(Enum.reverse(catalog.order), MapSet.new(providers), fn id, acc ->
      if MapSet.member?(acc, id), do: Enum.into(catalog.requires[id], acc), else: acc
    end)
  end

  @doc "Prevents disabling a provider while an account still uses a dependent."
  def allow_disable(row) do
    dependents = Map.get(Plugins.catalog().dependents, row.plugin_id, [])

    if dependents != [] and Enum.any?(Store.rows(row.account_id), &(&1.plugin_id in dependents)),
      do: {:error, :conflict},
      else: :ok
  end

  @doc "Checks whether local declarations can account for the approved capabilities."
  def compatible(row) do
    if current?(row), do: compatible_entry(row), else: {:error, :stale_binding}
  catch
    _, _ -> {:error, :catalog}
  end

  defp compatible_entry(row) do
    case entries()[row.plugin_id] do
      nil ->
        {:error, :catalog}

      entry
      when entry.contract_id != row.contract_id or entry.settings_version !== row.settings_version ->
        {:error, :incompatible}

      entry ->
        dormant = Map.keys(get_in(entry, [:surface, :missing]) || %{})

        if row.capabilities -- (entry.capabilities ++ dormant) == [],
          do: {:ok, entry},
          else: {:error, :capabilities}
    end
  catch
    _, _ -> {:error, :catalog}
  end
end
