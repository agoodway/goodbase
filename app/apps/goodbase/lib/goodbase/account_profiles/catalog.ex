defmodule GoodBase.AccountProfiles.Catalog do
  @moduledoc "Builds the policy catalog from the installed providers without modifying stored overrides."
  alias GoodBase.AccountProfiles.{Definition, Operation}
  alias GoodBase.Spending.Categories

  @doc "Returns all account operations with unambiguous stable identities."
  @spec operations() :: [Operation.t()]
  def operations do
    :extra_profile_operations
    |> extras()
    |> Enum.flat_map(& &1.operations())
    |> Enum.map(&check_operation!/1)
    |> unique!(&Operation.key/1)
  end

  defp check_operation!(%Operation{surface: surface, id: id, group: group, write: write} = op)
       when surface in [:api, :mcp] and is_binary(id) and id != "" and is_binary(group) and
              group != "" and is_boolean(write),
       do: op

  defp check_operation!(op), do: raise(ArgumentError, "invalid account operation #{inspect(op)}")

  defp extras(key) do
    :goodbase
    |> Application.get_env(key, [])
    |> Keyword.values()
    |> Enum.reject(&(&1 in [false, nil]))
  end

  @doc "All available definitions, including surface, group and individual exposure controls."
  @spec definitions() :: [Definition.t()]
  def definitions do
    ops = operations()
    groups = ops |> Enum.map(&"#{&1.surface}.group.#{&1.group}") |> Enum.uniq()

    access =
      Enum.map(["api", "mcp" | groups], &Definition.access/1) ++
        Enum.map(ops, &Definition.operation/1)

    unique!(base() ++ access, & &1.key)
  end

  defp base do
    configured =
      Application.get_env(:goodbase, GoodBase.AccountProfiles, []) |> Keyword.get(:sources, [])

    product = Enum.flat_map(extras(:extra_profile_sources) ++ configured, & &1.definitions())

    [
      %Definition{key: "usage.api", label: "API requests", kind: :limit, default: "unlimited"},
      %Definition{key: "usage.mcp", label: "MCP calls", kind: :limit, default: "unlimited"},
      %Definition{key: "alerts", label: "Alert policy", kind: :setting, type: :map, default: %{}}
      | financial() ++ Enum.map(product, &check!/1)
    ]
  end

  defp financial do
    keys = [
      "spending.monthly.total"
      | Enum.map(Categories.all(), &"spending.monthly.category.#{&1}")
    ]

    for key <- keys,
        do: %Definition{
          key: key,
          label: key,
          kind: :setting,
          type: :usd_nanos,
          default: "unlimited"
        }
  end

  defp check!(%Definition{key: key} = d) do
    if not is_binary(key) or key == "" or
         String.starts_with?(
           key,
           ~w(spending.monthly. api.operation. mcp.operation. api.group. mcp.group.)
         ) or
         not Definition.valid?(d, d.default) or not valid_meter?(d) do
      raise ArgumentError, "invalid account profile definition or default for #{inspect(key)}"
    end

    d
  end

  defp valid_meter?(%{kind: :limit} = d) do
    d.mode in [:soft, :hard, :monitor] and d.period in [:day, :month, :none] and
      d.meter in [:consumption, :resource, :concurrent] and
      (d.meter != :resource or
         (is_atom(d.provider) and Code.ensure_loaded?(d.provider) and
            function_exported?(d.provider, :count, 1) and
            function_exported?(d.provider, :counts, 1)))
  end

  defp valid_meter?(_), do: true

  defp unique!(entries, key) do
    case Enum.find(Enum.frequencies_by(entries, key), fn {_, n} -> n > 1 end) do
      nil -> entries
      {name, _} -> raise ArgumentError, "duplicate account profile key #{inspect(name)}"
    end
  end

  @doc "Looks up a definition by its exact key."
  @spec fetch(String.t()) :: {:ok, Definition.t()} | :error
  def fetch(key) do
    entries =
      if is_binary(key) and String.starts_with?(key, ~w(api. mcp.)) do
        definitions()
      else
        unique!(base() ++ Enum.map(["api", "mcp"], &Definition.access/1), & &1.key)
      end

    case Enum.find(entries, &(&1.key == key)) do
      nil -> :error
      d -> {:ok, d}
    end
  end

  @doc "Validates a proposed configured value."
  @spec validate(String.t(), term()) :: :ok | {:error, term()}
  def validate(key, value) do
    case fetch(key) do
      :error ->
        {:error, {:unknown_key, key}}

      {:ok, d} ->
        if Definition.valid?(d, value) and (key != "alerts" or Enum.all?(value, &alert?/1)),
          do: :ok,
          else: {:error, {:invalid_value, key}}
    end
  end

  defp alert?({"thresholds", ns}) when is_list(ns), do: Enum.all?(ns, &(&1 in 1..100))
  defp alert?({"reminders", ns}) when is_list(ns), do: Enum.all?(ns, &(is_integer(&1) and &1 > 0))

  defp alert?({"recipients", rs}) when is_list(rs),
    do: Enum.all?(rs, &(&1 in ~w(members admins operators)))

  defp alert?({key, v}) when key in ~w(assignment blocked expiration spending_thresholds),
    do: is_boolean(v)

  defp alert?(_), do: false
end
