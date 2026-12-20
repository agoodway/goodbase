defmodule GoodBase.Plugins.SurfaceCatalog do
  @moduledoc """
  Admission for string-keyed adapter extensions. Each surface is one operation
  (id, kind, channels, permission suffix, description, version, input and output
  field maps). A read may own a page (key, label, order, actions). An MCP
  operation names its tool. Workers declare id, interval and timeout in ms.
  An optional provider ID gates either kind. The host adapter explicitly lists
  surface_operations/0 and worker_keys/0 and implements surface/4 and tick/3.
  Bump contract_version/0 when changing callback semantics.
  """
  alias GoodBase.Hooks.Schema
  alias GoodBase.Plugins.Manifest
  import GoodBase.Plugins.Manifest, only: [validate!: 2, unique!: 2]

  @types %{"integer" => :integer, "string" => :string, "boolean" => :boolean}
  @reserved ~w(actor actor_id user_id account target_account target_account_id callback channel operation)
  @fields ~w(id kind channels permission description version input output)

  @doc "Validates public worker or operation rows before the host computes the contract digest."
  def normalize!(id, slot, rows) do
    path = "#{id}.#{slot}"
    validate!(Schema.proper_list?(rows), path)

    for row <- rows do
      validate!(is_non_struct_map(row) and Schema.id?(row["id"]), path <> ".id")
      key = path <> "." <> row["id"]

      validate!(
        not Map.has_key?(row, "provider") or Manifest.qualified?(row["provider"]),
        key <> ".provider"
      )

      validate_row!(slot, row, key)
      row
    end
  end

  defp validate_row!(:workers, row, path) do
    exact!(row, ~w(id interval timeout), ~w(provider), path)

    for key <- ~w(interval timeout),
        do: validate!(is_integer(row[key]) and row[key] in 1..86_400_000, path <> "." <> key)
  end

  defp validate_row!(:surfaces, r, path) do
    exact!(r, @fields, ~w(page tool provider), path)

    validate!(
      r["kind"] in ~w(read write) and Schema.positive?(r["version"]),
      path <> ".kind/version"
    )

    validate!(Schema.subset?(r["channels"], ~w(page api mcp)), path <> ".channels")
    validate!(Schema.id?(r["permission"]) and label?(r["description"]), path <> ".permission")

    fields!(r, path)
    tool!(r, path)
    page!(r, path)
  end

  defp fields!(r, path) do
    for key <- ~w(input output) do
      fields = r[key]

      validate!(
        is_non_struct_map(fields) and map_size(fields) <= 32 and
          Enum.all?(fields, fn {k, v} ->
            Schema.id?(k) and k not in @reserved and Map.has_key?(@types, v)
          end) and Schema.schema?(schema(fields)),
        path <> "." <> key
      )
    end
  end

  defp tool!(r, path) do
    if "mcp" in r["channels"] do
      validate!(Schema.id?(r["tool"]), path <> ".tool")
    else
      validate!(not Map.has_key?(r, "tool"), path <> ".tool")
    end
  end

  defp page!(r, path) do
    if Map.has_key?(r, "page") do
      page = r["page"]
      exact!(page, ~w(key label actions order), [], path <> ".page")

      validate!(
        r["kind"] == "read" and r["input"] == %{} and "page" in r["channels"] and
          Schema.id?(page["key"]) and
          label?(page["label"]) and is_integer(page["order"]) and
          Schema.proper_list?(page["actions"]),
        path <> ".page"
      )

      unique!(page["actions"], path <> ".page.actions")
    end
  end

  defp exact!(row, required, optional, path),
    do:
      validate!(
        is_non_struct_map(row) and
          Enum.sort(Map.keys(Map.drop(row, optional))) == Enum.sort(required),
        path
      )

  defp label?(s),
    do: is_binary(s) and byte_size(s) <= 256 and String.valid?(s) and String.trim(s) != ""

  defp schema(fields), do: Map.new(fields, fn {k, v} -> {k, Map.fetch!(@types, v)} end)

  @doc "Checks a request or result against the closed scalar schema and transport size limits."
  def valid?(data, fields) do
    is_non_struct_map(data) and map_size(data) == map_size(fields) and
      Enum.all?(data, fn
        {_, v} when is_binary(v) -> byte_size(v) <= 4096
        {_, v} when is_integer(v) -> abs(v) <= 9_007_199_254_740_991
        {_, v} -> is_boolean(v)
      end) and Schema.valid?(data, schema(fields))
  end

  @doc "Resolves available operations, worker callbacks, permissions and missing providers."
  def build!(plugin, installed) do
    rows = plugin.extensions["surfaces"]
    workers = plugin.extensions["workers"]
    callbacks!(plugin, rows, :surface_operations, :surface, 4)
    callbacks!(plugin, workers, :worker_keys, :tick, 3)
    pages = for r <- rows, r["page"], do: r["page"]
    unique!(Enum.map(pages, & &1["key"]), plugin.id <> ".pages")
    actions = for r <- rows, r["kind"] == "write", "page" in r["channels"], do: r["id"]
    for p <- pages, do: validate!(p["actions"] -- actions == [], plugin.id <> ".page.actions")

    permissions =
      Enum.map(rows, &{"plugin:#{plugin.id}:#{&1["permission"]}", &1["description"]})
      |> Enum.uniq()

    unique!(Enum.map(permissions, &elem(&1, 0)), plugin.id <> ".permissions")
    available = fn r -> is_nil(r["provider"]) or Map.has_key?(installed, r["provider"]) end

    operations =
      for r <- rows,
          available.(r),
          into: %{},
          do: {r["id"], Map.update!(r, "permission", &"plugin:#{plugin.id}:#{&1}")}

    specs =
      for w <- workers,
          available.(w),
          into: %{},
          do:
            {w["id"], %{callback: plugin.adapter, interval: w["interval"], timeout: w["timeout"]}}

    missing = for r <- rows ++ workers, not available.(r), do: {r["id"], r["provider"]}
    %{operations: operations, workers: specs, permissions: permissions, missing: Map.new(missing)}
  end

  defp callbacks!(_, [], _, _, _), do: :ok

  defp callbacks!(p, rows, keys, fun, arity) do
    validate!(
      function_exported?(p.adapter, fun, arity) and function_exported?(p.adapter, keys, 0),
      "#{p.id}.#{fun}"
    )

    allowed = approved!(p, keys)
    validate!(Schema.proper_list?(allowed), "#{p.id}.#{keys}")
    for row <- rows, do: validate!(row["id"] in allowed, "#{p.id}.#{fun}.#{row["id"]}")
  end

  defp approved!(p, keys) do
    apply(p.adapter, keys, [])
  catch
    _, _ -> raise ArgumentError, "invalid plugin #{p.id}.#{keys}"
  end
end
