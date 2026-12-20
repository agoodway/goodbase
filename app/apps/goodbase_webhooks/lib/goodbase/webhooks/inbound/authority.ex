defmodule GoodBase.Webhooks.Inbound.Authority do
  @moduledoc "Pins receiver ownership and checks the activation generation before use."

  alias GoodBase.Plugins.Activation
  alias GoodBase.Webhooks.Inbound.{Catalog, Endpoint, Event}

  @fields [:plugin_id, :plugin_capability, :plugin_activation, :plugin_contract_id]

  @doc "Returns the persistent owner fields for an endpoint or event."
  def owner(row), do: Map.take(row, @fields)

  @doc "Rejects ownership fields in string-keyed client input."
  def reject_owner(changeset, attrs) do
    if Enum.any?([:plugin_generation | @fields], &Map.has_key?(attrs, to_string(&1))) do
      Ecto.Changeset.add_error(changeset, :handler, "ownership is assigned by the server")
    else
      changeset
    end
  end

  @doc "Derives ownership from a currently available handler."
  def assign(%{valid?: false} = changeset), do: changeset

  def assign(changeset) do
    endpoint = Ecto.Changeset.apply_changes(changeset)

    case resolve(endpoint.handler, endpoint.account_id) do
      {:ok, fields, _} -> Ecto.Changeset.change(changeset, fields)
      _ -> Ecto.Changeset.add_error(changeset, :handler, "is unavailable")
    end
  end

  @doc "Pins the generation before verifying an inbound request."
  def capture(%Endpoint{} = endpoint) do
    with {:ok, generation} <- current(endpoint) do
      {:ok,
       %{endpoint | plugin_generation: generation, verification_started_at: DateTime.utc_now()}}
    end
  end

  @doc "Requires the same owner and generation as the original request."
  def check(row) do
    with {:ok, descriptor} <- identify(row) do
      check_binding(descriptor, row)
    end
  end

  defp check_binding(%{owner: :host}, %{plugin_generation: nil}), do: :ok
  defp check_binding(%{owner: :host}, _row), do: {:error, :stale_binding}

  defp check_binding(descriptor, row) do
    ref = %{
      target: target(row.account_id),
      plugin_id: row.plugin_id,
      mode: descriptor.activation,
      contract_id: row.plugin_contract_id,
      generation: row.plugin_generation
    }

    case Activation.check(ref, row.plugin_capability) do
      {:ok, _} -> :ok
      {:error, {:unavailable, _}} -> {:error, :unavailable}
      _ -> {:error, :stale_binding}
    end
  end

  @doc "Checks endpoint availability or replay eligibility."
  def availability(%Event{} = event), do: check(event)

  def availability(%Endpoint{} = endpoint) do
    with {:ok, _} <- current(endpoint), do: :ok
  end

  @doc "Checks each distinct binding once for display and returns results by row ID."
  def availability_by_id(rows) do
    rows
    |> Enum.group_by(
      &Map.take(&1, [:__struct__, :account_id, :handler, :plugin_generation | @fields])
    )
    |> Enum.reduce(%{}, fn {_, [first | _] = group}, results ->
      result = availability(first)
      Enum.reduce(group, results, &Map.put(&2, &1.id, result))
    end)
  end

  @doc "Maps unavailable handlers to the management error contract."
  def eligible(row) do
    if availability(row) == :ok, do: :ok, else: {:error, :handler_ineligible}
  end

  defp current(row) do
    with {:ok, descriptor} <- identify(row),
         {:ok, _, generation} <- binding(descriptor, target(row.account_id)),
         do: {:ok, generation}
  end

  defp identify(row) do
    with {:ok, descriptor} <- lookup(row.handler, row.account_id) do
      if owner(row) == fields(descriptor), do: {:ok, descriptor}, else: {:error, :stale_binding}
    end
  end

  @doc "Lists eligible handlers with their current ownership for management."
  def available(account_id) do
    scope = if account_id, do: :account, else: :installation

    for descriptor <- Catalog.descriptors_for_scope(scope),
        {:ok, fields, _} <- [binding(descriptor, target(account_id))],
        do: {descriptor, fields}
  end

  @doc "Resolves a handler against its target scope and plugin authority."
  def resolve(key, account_id) do
    with {:ok, descriptor} <- lookup(key, account_id), do: binding(descriptor, target(account_id))
  end

  defp target(nil), do: :installation
  defp target(id), do: {:account, id}

  defp lookup(key, account_id) do
    scope = if account_id, do: :account, else: :installation

    case Catalog.descriptor_for_scope(key, scope) do
      {:ok, _} = result -> result
      {:error, _} -> {:error, :stale_binding}
    end
  end

  defp fields(%{owner: :host}), do: owner(%Endpoint{})

  defp fields(%{owner: {:plugin, id, cap}, activation: mode, contract_id: contract}) do
    %{
      plugin_id: id,
      plugin_capability: cap,
      plugin_activation: to_string(mode),
      plugin_contract_id: contract
    }
  end

  defp binding(%{owner: :host} = d, _), do: {:ok, fields(d), nil}

  defp binding(%{owner: {:plugin, id, cap}, activation: mode, contract_id: contract} = d, target) do
    case Activation.resolve(target, id, cap) do
      {:ok, %{mode: ^mode, contract_id: ^contract, generation: generation}} ->
        {:ok, fields(d), generation}

      {:error, {:unavailable, _}} ->
        {:error, :unavailable}

      _ ->
        {:error, :stale_binding}
    end
  end
end
