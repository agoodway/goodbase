defmodule GoodBase.Runtime.Inspection.Supervision do
  @moduledoc "Breadth-first local snapshots of two fixed roots and two reviewed subtrees."

  alias GoodBase.Runtime.Inspection.Local
  alias GoodBase.Runtime.Inspection.Worker

  @roots [{"core", GoodBase.Supervisor}, {"web", GoodBaseWeb.Supervisor}]
  @subtrees %{"core" => GoodBase.DebugLog.Supervisor, "web" => GoodBaseWeb.Telemetry}
  @max_children 128

  @doc "Preserve OTP sibling order and assign indexes before clipping the trailing rows."
  def collect(ctx, %{"root" => root, "depth" => depth, "limit" => limit}) do
    roots =
      for {key, name} <- @roots, root in ["all", key] do
        pid = Local.lookup(ctx, name)
        entry(key, nil, :supervisor, pid, key <> ".supervisor")
      end

    {nodes, gaps} = walk(ctx, roots, depth, {[], [], MapSet.new()})
    {rows, refs} = nodes |> Enum.take(limit) |> Enum.map(&project(ctx, &1)) |> Enum.unzip()

    data = %{
      "nodes" => rows,
      "returned" => length(rows),
      "total" => if(gaps == [], do: length(nodes))
    }

    {:ok, data,
     gaps ++ Local.gap("nodes", "row_limit", length(nodes) - length(rows)) ++ List.flatten(refs)}
  end

  defp walk(ctx, layer, depth, {previous, gaps, visited}) do
    indexed = Enum.with_index(layer, length(previous))
    nodes = previous ++ indexed
    gone = Enum.count(layer, &(&1.state == "gone"))
    gaps = gaps ++ Local.gap("nodes", "process_gone", gone)

    if depth == 0 or layer == [] do
      {nodes, gaps}
    else
      {children, {gaps, visited}} =
        Enum.flat_map_reduce(indexed, {gaps, visited}, fn item, acc ->
          expand(ctx, item, acc)
        end)

      walk(ctx, children, depth - 1, {nodes, gaps, visited})
    end
  end

  defp expand(ctx, {%{kind: :supervisor, state: "running"} = parent, index}, {gaps, visited}) do
    name =
      if is_nil(parent.parent),
        do: root_name(parent.root),
        else: Map.fetch!(@subtrees, parent.root)

    if Local.lookup(ctx, name) == parent.pid and not MapSet.member?(visited, name) do
      {children, omissions} = children(ctx, parent, index)
      {children, {gaps ++ omissions, MapSet.put(visited, name)}}
    else
      {[], {gaps ++ Local.gap("nodes", "unsupported_subtree", 1), visited}}
    end
  end

  defp expand(_, _, acc), do: {[], acc}

  defp root_name(root), do: elem(List.keyfind(@roots, root, 0), 1)

  defp children(ctx, parent, index) do
    deadline = min(ctx.deadline_ms - 1, System.monotonic_time(:millisecond) + 50)
    read = Map.get(ctx, :which_children, &Supervisor.which_children/1)

    case Worker.run(deadline, fn -> bounded_children(read.(parent.pid)) end) do
      {:ok, children, gaps} ->
        components = Local.components(ctx)

        nodes =
          Enum.map(children, fn {pid, kind} ->
            entry(parent.root, index, kind, pid, components[pid])
          end)

        {nodes, gaps}

      {:error, :timeout} ->
        {[], Local.gap("nodes", "timeout", nil)}

      {:error, _} ->
        {[], Local.gap("nodes", "unavailable", nil)}
    end
  end

  defp bounded_children(children) do
    {prefix, rest} = Enum.split(children, @max_children)
    gaps = if rest == [], do: [], else: Local.gap("nodes", "scan_limit", nil)

    {rows, remote} =
      Enum.flat_map_reduce(prefix, 0, fn
        {_, pid, _, _}, count when is_pid(pid) and node(pid) != node() -> {[], count + 1}
        {_, pid, kind, _}, count when kind in [:supervisor, :worker] -> {[{pid, kind}], count}
      end)

    {:ok, rows, gaps ++ Local.gap("nodes", "remote_child", remote)}
  end

  defp entry(root, parent, kind, target, component) do
    state = state(target)

    %{
      root: root,
      parent: parent,
      kind: kind,
      state: state,
      component: component,
      pid: if(state == "running", do: target)
    }
  end

  defp state(:undefined), do: "undefined"
  defp state(:restarting), do: "restarting"
  defp state(nil), do: "gone"

  defp state(pid) when is_pid(pid) and node(pid) == node(),
    do: if(Process.alive?(pid), do: "running", else: "gone")

  defp state(_), do: "unknown"

  defp project(ctx, {entry, index}) do
    {id, gaps} = Local.reference(ctx, entry.pid, "nodes")

    row = %{
      "index" => index,
      "parent_index" => entry.parent,
      "root" => entry.root,
      "kind" => Atom.to_string(entry.kind),
      "state" => entry.state,
      "component_id" => entry.component,
      "process_id" => id
    }

    {row, gaps}
  end
end
