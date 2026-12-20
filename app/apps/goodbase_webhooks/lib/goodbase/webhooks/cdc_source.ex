defmodule GoodBase.Webhooks.CDCSource do
  @moduledoc "A static catalog of public row-change types with synthetic examples."
  @behaviour GoodBase.Webhooks.Source
  alias GoodBase.Webhooks.EventType

  @impl true
  def key, do: "cdc"
  @impl true
  def name, do: "Database changes"
  @impl true
  def types do
    for entry <- Application.fetch_env!(:goodbase_webhooks, __MODULE__) |> Keyword.fetch!(:types) do
      {suffix, label, table, operation, fields} = expand(entry)

      %EventType{
        name: "cdc:" <> suffix,
        label: label,
        description: "#{label} (#{operation} on #{table})",
        sample: data(%{"table" => table, "operation" => operation, "fields" => fields})
      }
    end
  end

  defp expand({suffix, label, fields}) do
    opts =
      case Application.get_env(:goodbase_cdc, GoodBase.CDC) do
        config when is_list(config) ->
          config

        _ ->
          raise ArgumentError,
                "GoodBase.Webhooks.CDCSource requires :goodbase_cdc to be configured when expanding 3-tuple event types"
      end

    type = "cdc:" <> suffix

    matches =
      for {table, spec} <- opts[:tables],
          {operation, rule} <- spec[:operations],
          {_id, route} <- rule[:routes],
          route[:type] == type,
          do: {table, to_string(operation)}

    [{table, op}] = Enum.uniq(matches)
    {suffix, label, table, op, fields}
  end

  defp expand({_, _, _, _, _} = entry), do: entry

  @doc "Builds the public event data without account or replication metadata."
  @spec data(map()) :: map()
  def data(change), do: Map.take(change, ~w(table operation fields))
end
