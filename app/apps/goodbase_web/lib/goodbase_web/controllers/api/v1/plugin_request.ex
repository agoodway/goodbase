defmodule GoodBaseWeb.Api.V1.PluginRequest do
  @moduledoc "Decodes transport scalars and closed configuration commands without interning user keys."
  alias GoodBase.Plugins

  @doc "Casts flat query strings using the installed schema. Surfaces checks authorization and validates the result."
  @spec query(String.t(), String.t(), map()) :: map()
  def query(id, op, params) do
    fields = get_in(Plugins.catalog().activation, [id, :surface, :operations, op, "input"]) || %{}
    Map.new(params, fn {key, value} -> {key, cast(fields[key], value)} end)
  end

  defp cast("boolean", "true"), do: true
  defp cast("boolean", "false"), do: false

  defp cast("integer", value) when is_binary(value) and byte_size(value) <= 17 do
    case Integer.parse(value) do
      {n, ""} -> n
      _ -> value
    end
  end

  defp cast(_, value), do: value

  @doc "Requires an opaque generation and a separate input object."
  @spec action(map()) :: {:ok, String.t(), map()} | {:error, term()}
  def action(%{"generation" => generation, "input" => input} = body)
      when map_size(body) == 2 and is_binary(generation) and byte_size(generation) in 1..128 and
             is_map(input),
      do: {:ok, generation, input}

  def action(_), do: {:error, {:invalid, :action}}

  @doc "Translates only the fixed command keys. The activation context validates plugin fields."
  @spec change(map()) :: {:ok, String.t(), non_neg_integer(), map() | nil} | {:error, term()}
  def change(%{"revision" => rev, "change" => "disable"} = body)
      when map_size(body) == 2 and is_integer(rev) and rev >= 0,
      do: {:ok, "disable", rev, nil}

  def change(%{"revision" => rev, "change" => op, "config" => config} = body)
      when map_size(body) == 3 and is_integer(rev) and rev >= 0 and op in ["enable", "configure"] do
    with {:ok, attrs} <- config(config), do: {:ok, op, rev, attrs}
  end

  def change(_), do: {:error, {:invalid, :change}}

  defp config(
         %{
           "contract_id" => id,
           "settings_version" => version,
           "settings" => settings,
           "capabilities" => caps,
           "secret_refs" => refs
         } = config
       )
       when map_size(config) == 5 and is_binary(id) and is_integer(version) and is_map(settings) and
              is_list(caps) and is_map(refs) do
    {:ok,
     %{
       contract_id: id,
       settings_version: version,
       settings: settings,
       capabilities: caps,
       secret_refs: Map.new(refs, fn {key, action} -> {key, reference(action)} end)
     }}
  end

  defp config(_), do: {:error, {:invalid, :config}}

  defp reference("keep"), do: :keep
  defp reference("clear"), do: :clear

  defp reference(%{"replace" => version} = action) when map_size(action) == 1,
    do: {:replace, version}

  defp reference(_), do: :invalid
end
