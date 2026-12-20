defmodule GoodBase.Plugins.Settings do
  @moduledoc false
  alias GoodBase.Hooks.Schema
  alias GoodBase.Plugins.ActivationCatalog
  alias GoodBase.Repo
  @fields [:settings, :contract_id, :settings_version, :capabilities, :secret_refs]

  @doc "Validates a complete replacement and materializes settings defaults."
  def normalize(row, attrs) when is_non_struct_map(attrs) do
    with true <- Enum.sort(Map.keys(attrs)) == Enum.sort(@fields),
         true <- Schema.proper_list?(attrs.capabilities),
         candidate = struct!(row, attrs),
         {:ok, entry} <- ActivationCatalog.lookup(candidate),
         :ok <- available(entry, attrs.capabilities),
         :ok <- dependencies(entry, attrs.capabilities),
         {:ok, settings} <- object(upgrade(row, attrs, entry), entry.settings, ["settings"]),
         {:ok, refs} <- slots(attrs.secret_refs, entry.secret_slots, row.secret_refs) do
      {:ok,
       %{
         attrs
         | capabilities: Enum.sort(attrs.capabilities),
           settings: settings,
           secret_refs: refs
       }}
    else
      false -> invalid([], :fields)
      {:error, :capabilities} -> invalid(["capabilities"], :unknown)
      {:error, :catalog} -> {:error, :unavailable}
      error -> error
    end
  end

  def normalize(_, _), do: invalid([], :fields)

  defp upgrade(row, attrs, %{settings_version: version, settings: fields})
       when is_integer(row.settings_version) and row.settings_version < version and
              is_non_struct_map(attrs.settings) do
    row.settings |> Map.take(Map.keys(fields)) |> Map.merge(attrs.settings)
  end

  defp upgrade(_, attrs, _), do: attrs.settings

  @doc "Call only for fields that declare a `:default`. An invalid default prevents plugin admission."
  @spec valid_default?(map()) :: boolean()
  def valid_default?(spec), do: match?({:ok, _}, field(spec.default, spec, []))

  defp available(entry, caps) do
    if caps -- entry.capabilities == [], do: :ok, else: {:error, :capabilities}
  end

  defp dependencies(entry, caps) do
    required = Enum.flat_map(caps, &Map.get(entry.dependencies, &1, []))
    if Enum.all?(required, &(&1 in caps)), do: :ok, else: invalid(["capabilities"], :dependency)
  end

  defp object(values, fields, path) when is_non_struct_map(values) do
    if Map.keys(values) -- Map.keys(fields) == [] do
      collect(fields, fn {key, spec} ->
        setting(Map.fetch(values, key), spec, path ++ [key])
      end)
    else
      invalid(path, :unknown)
    end
  end

  defp object(_, _, path), do: invalid(path, :type)
  defp setting({:ok, value}, spec, path), do: field(value, spec, path)
  defp setting(:error, %{default: default} = spec, path), do: field(default, spec, path)
  defp setting(:error, %{required: false}, _), do: :omit
  defp setting(:error, _, path), do: invalid(path, :required)
  defp field(value, %{type: :object, fields: fields}, path), do: object(value, fields, path)

  defp field(value, %{type: :integer} = spec, path) when is_integer(value) do
    bounded(value, value, spec, path)
  end

  defp field(value, %{type: :boolean}, _) when is_boolean(value), do: {:ok, value}

  defp field(value, %{type: :string} = spec, path) when is_binary(value) do
    if String.valid?(value),
      do: bounded(value, String.length(value), spec, path),
      else: invalid(path, :type)
  end

  defp field(_, _, path), do: invalid(path, :type)

  defp bounded(value, n, spec, path) do
    if n >= Map.get(spec, :min, n) and n <= Map.get(spec, :max, n),
      do: {:ok, value},
      else: invalid(path, :range)
  end

  defp slots(input, slots, old) when is_non_struct_map(input) do
    if Enum.sort(Map.keys(input)) == Enum.sort(Map.keys(slots)) do
      collect(slots, fn {key, required} -> slot(input, old, key, required) end)
    else
      invalid(["secret_refs"], :fields)
    end
  end

  defp slots(_, _, _), do: invalid(["secret_refs"], :type)

  defp slot(input, old, key, required) do
    case input[key] do
      :keep when is_map_key(old, key) -> {:ok, old[key]}
      {:replace, v} when is_binary(v) and byte_size(v) > 0 -> {:ok, v}
      action when action in [:clear, :keep] and not required -> :omit
      _ -> invalid(["secret_refs", key], :invalid)
    end
  end

  defp invalid(path, code), do: {:error, %{path: path, code: code}}

  defp collect(entries, fun) do
    Enum.reduce_while(entries, {:ok, %{}}, fn {key, _} = pair, {:ok, acc} ->
      case fun.(pair) do
        {:ok, value} -> {:cont, {:ok, Map.put(acc, key, value)}}
        :omit -> {:cont, {:ok, acc}}
        error -> {:halt, error}
      end
    end)
  end

  @doc "Verifies or resolves scoped immutable versions outside the transaction."
  def secrets(row, refs, mode) do
    collect(refs, fn {key, version} ->
      fetch(row, key, version, mode)
    end)
  catch
    _, _ -> {:error, :secret_provider}
  end

  defp fetch(row, key, version, mode) do
    provider = ActivationCatalog.adapter(:secrets)

    if provider && !Repo.in_transaction?() do
      target = if row.mode == :installation, do: :installation, else: row.account_id

      case provider.fetch(target, row.plugin_id, key, version, mode) do
        {:ok, :verified} when mode == :verify -> {:ok, :verified}
        {:ok, value} when mode == :resolve -> {:ok, value}
        _ -> {:error, :secret_provider}
      end
    else
      {:error, :secret_provider}
    end
  end
end
