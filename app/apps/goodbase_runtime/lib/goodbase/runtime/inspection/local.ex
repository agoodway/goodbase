defmodule GoodBase.Runtime.Inspection.Local do
  @moduledoc "Fixed local registrations and shared projection rules for P1 reads."

  @checks [
    {"core.supervisor", GoodBase.Supervisor},
    {"web.supervisor", GoodBaseWeb.Supervisor},
    {"core.repo", GoodBase.Repo},
    {"web.endpoint", GoodBaseWeb.Endpoint},
    {"core.settings_cache", GoodBase.Settings.Cache}
  ]
  @components @checks ++ [{"core.debug_log", GoodBase.DebugLog.Supervisor}]

  @doc "Required checks in stable health order."
  def checks, do: @checks

  @doc "Look up a known registration on this node."
  def lookup(ctx, name), do: Map.get(ctx, :whereis, &Process.whereis/1).(name)

  @doc "Map live local registrations to public component IDs."
  def components(ctx) do
    for {id, name} <- @components,
        pid = lookup(ctx, name),
        is_pid(pid),
        node(pid) == node(),
        into: %{},
        do: {pid, id}
  end

  @doc "Attach a handle only to a returned row. Reference loss does not discard the sample."
  def reference(_ctx, nil, _section), do: {nil, []}

  def reference(ctx, pid, section) do
    case ctx.identify.(pid) do
      {:ok, id} ->
        {id, []}

      {:error, reason} when reason in [:process_gone, :reference_limit, :timeout] ->
        {nil, gap(section, Atom.to_string(reason), 1)}

      {:error, _} ->
        {nil, gap(section, "unavailable", 1)}
    end
  end

  @doc "An omission group for the envelope, skipping exact zero counts."
  def gap(_, _, 0), do: []
  def gap(section, code, count), do: [%{"section" => section, "code" => code, "count" => count}]
end
