defmodule GoodBase.MCP.Declarations do
  @moduledoc """
  Compiles optional MCP extensions for one server audience. Providers export
  `declarations/0` and may omit any of the three maps:

      %{
        server_extensions: %{"example.org/search" => %{
          value: %{"searchTool" => "find_note"}, requires: ["find_note"]
        }},
        tool_meta: %{"show_board" => %{"example.org/panel" => %{"launch" => true}}},
        resource_meta: %{"ui://notes/board.html" => %{"example.org/panel" => %{"mode" => "wide"}}}
      }

  Providers that validate a tool can include its full descriptor in a
  `:tool_bindings` list. Compilation checks every descriptor against the
  mounted catalog and discards the list before returning the three maps.

  Only compilation calls providers. The caller selects eligible descriptors
  and successful view reads before decorating their string-keyed wire maps.
  """

  alias Arbor.MCP.Apps
  alias Arbor.MCP.Protocol.Meta
  alias GoodBase.MCP.Policy

  @empty %{server_extensions: %{}, tool_meta: %{}, resource_meta: %{}}
  @type t :: %{
          server_extensions: %{String.t() => %{value: map(), requires: [String.t()]}},
          tool_meta: %{String.t() => map()},
          resource_meta: %{String.t() => map()}
        }
  @typep decorated :: {:ok, map()} | {:error, {:duplicate_meta, String.t(), String.t()}}

  @doc """
  Validates registrations against the unpaged `tools` and `resources` lists
  of Arbor definitions from all components after `Policy.build/3`. Include
  existing capability IDs in `:extensions` if the server already declares any.
  """
  @spec compile!(Policy.audience(), [module()], map()) :: t()
  def compile!(_audience, [], _catalog), do: @empty

  def compile!(audience, modules, catalog) do
    tools = index(catalog.tools, "name")
    resources = index(catalog.resources, "uri")

    views =
      Map.filter(resources, fn {uri, resource} ->
        Policy.ui_resource?(uri) and resource["mimeType"] == Apps.mime_type()
      end)

    linked = Map.filter(tools, fn {_, tool} -> Map.has_key?(views, view_uri(tool)) end)
    base = Map.get(catalog, :extensions, %{})

    Enum.reduce(modules, @empty, fn module, acc ->
      data = declarations!(audience, module, tools)

      %{
        server_extensions:
          capabilities!(audience, data.server_extensions, acc.server_extensions, tools, base),
        tool_meta: metadata!(audience, data.tool_meta, acc.tool_meta, linked),
        resource_meta: metadata!(audience, data.resource_meta, acc.resource_meta, views)
      }
    end)
  end

  @doc "Returns only capability values whose required tools are all safe to advertise."
  @spec extensions(t(), MapSet.t(String.t())) :: map()
  def extensions(compiled, names) do
    for {id, extension} <- compiled.server_extensions,
        Enum.all?(extension.requires, &(&1 in names)),
        into: %{},
        do: {id, extension.value}
  end

  @doc "Adds metadata to a selected tool only while it still links to a view."
  @spec decorate_tool(map(), t()) :: decorated()
  def decorate_tool(tool, compiled) do
    if Policy.ui_resource?(view_uri(tool)),
      do: decorate(tool, tool["name"], compiled.tool_meta),
      else: {:ok, tool}
  end

  @doc "Adds metadata to one view content item, failing the read on a key collision."
  @spec decorate_content(map(), t()) :: decorated()
  def decorate_content(item, compiled) do
    if item["mimeType"] == Apps.mime_type() and
         (is_binary(item["text"]) or is_binary(item["blob"])),
       do: decorate(item, item["uri"], compiled.resource_meta),
       else: {:ok, item}
  end

  defp decorate(item, target, additions) do
    meta = Map.get(item, "_meta", %{})
    extra = Map.get(additions, target, %{})

    cond do
      extra == %{} ->
        {:ok, item}

      key = Enum.find(Map.keys(extra), &Map.has_key?(meta, &1)) ->
        {:error, {:duplicate_meta, target, key}}

      true ->
        {:ok, Map.put(item, "_meta", Map.merge(meta, extra))}
    end
  end

  defp index(definitions, key) do
    definitions |> Jason.encode!() |> Jason.decode!() |> Map.new(&{Map.fetch!(&1, key), &1})
  end

  defp view_uri(tool),
    do: get_in(tool, ["_meta", "ui", "resourceUri"]) || get_in(tool, ["_meta", "ui/resourceUri"])

  defp declarations!(audience, module, tools) do
    unless is_atom(module) and Code.ensure_loaded?(module) and
             function_exported?(module, :declarations, 0),
           do: invalid!(audience, module, "expected a module exporting declarations/0")

    data = module.declarations()
    unless is_non_struct_map(data), do: invalid!(audience, module, "expected a declarations map")

    {bindings, data} = Map.pop(data, :tool_bindings, [])
    validate_bindings!(audience, module, bindings, tools)

    for {field, entries} <- data do
      unless Map.has_key?(@empty, field) and is_non_struct_map(entries),
        do: invalid!(audience, module, "unexpected field or invalid map for #{inspect(field)}")
    end

    Map.merge(@empty, data)
  end

  defp validate_bindings!(audience, module, bindings, tools) do
    unless is_list(bindings) and not List.improper?(bindings),
      do: invalid!(audience, module, "expected a list of :tool_bindings")

    Enum.each(bindings, fn binding ->
      {name, expected} = binding_descriptor!(audience, module, binding)

      case tools[name] do
        ^expected -> :ok
        nil -> invalid!(audience, module, "unknown required tool #{inspect(name)}")
        _ -> invalid!(audience, name, "mounted tool differs from #{inspect(module)} binding")
      end
    end)
  end

  defp binding_descriptor!(audience, module, binding) do
    with {:ok, json} <- Jason.encode(binding, maps: :strict),
         %{"name" => name} = descriptor when is_binary(name) <- Jason.decode!(json) do
      {name, descriptor}
    else
      _ -> invalid!(audience, module, "expected tool descriptors in :tool_bindings")
    end
  end

  defp capabilities!(audience, entries, existing, tools, base) do
    Enum.reduce(entries, existing, fn {id, entry}, acc ->
      namespace!(audience, id, id)

      if Map.has_key?(acc, id) or Map.has_key?(base, id),
        do: invalid!(audience, id, "duplicate extension ID")

      validate_capability!(audience, id, entry, tools)
      Map.put(acc, id, entry)
    end)
  end

  defp validate_capability!(audience, id, %{value: value, requires: names} = entry, tools)
       when map_size(entry) == 2 and is_non_struct_map(value) and is_list(names) do
    unless json?(value), do: invalid!(audience, id, "expected a JSON object")
    if List.improper?(names), do: invalid!(audience, id, "expected a list of tools")

    for name <- names do
      unless Map.has_key?(tools, name),
        do: invalid!(audience, id, "unknown required tool #{inspect(name)}")
    end
  end

  defp validate_capability!(audience, id, _, _),
    do: invalid!(audience, id, "expected only :value (JSON object) and :requires (list of tools)")

  defp metadata!(audience, entries, existing, targets) do
    Enum.reduce(entries, existing, fn {target, extra}, acc ->
      definition =
        targets[target] || invalid!(audience, target, "expected a linked tool or UI resource")

      unless is_non_struct_map(extra), do: invalid!(audience, target, "expected a metadata map")

      previous = Map.get(acc, target, %{})
      declared = Map.get(definition, "_meta", %{})
      validate_metadata!(audience, target, extra, Map.merge(declared, previous))
      Map.put(acc, target, Map.merge(previous, extra))
    end)
  end

  defp validate_metadata!(audience, target, extra, existing) do
    for {key, value} <- extra do
      namespace!(audience, target, key)

      if Map.has_key?(existing, key),
        do: invalid!(audience, target, "duplicate metadata key #{inspect(key)}")

      unless json?(value), do: invalid!(audience, target, "expected JSON for #{inspect(key)}")
    end
  end

  defp namespace!(audience, target, key) do
    unless Meta.valid_key?(key) and String.contains?(key, "/") and
             not String.contains?(key, "\n") and
             not String.starts_with?(key, "ui/") and not Meta.reserved_key?(key),
           do: invalid!(audience, target, "invalid or reserved namespace #{inspect(key)}")
  end

  defp json?(value) when is_binary(value), do: String.valid?(value)

  defp json?(value) when is_list(value),
    do: not List.improper?(value) and Enum.all?(value, &json?/1)

  defp json?(value) when is_non_struct_map(value) do
    Enum.all?(value, fn {k, v} -> is_binary(k) and String.valid?(k) and json?(v) end)
  end

  defp json?(value), do: is_number(value) or is_boolean(value) or is_nil(value)

  defp invalid!(audience, target, message) do
    raise ArgumentError, "invalid #{audience} MCP extension for #{inspect(target)}: #{message}"
  end
end
