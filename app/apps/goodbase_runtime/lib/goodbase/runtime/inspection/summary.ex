defmodule GoodBase.Runtime.Inspection.Summary do
  @moduledoc "Generation overview and required local presence checks."

  alias GoodBase.Runtime.Inspection.Local

  @doc "Reports selected and started apps separately. The envelope adds the dev build gap."
  def overview(ctx) do
    selected =
      Map.get_lazy(ctx, :selected_apps, fn -> Application.fetch_env!(:goodbase, :active_apps) end)

    started =
      Map.get_lazy(ctx, :started_apps, fn ->
        Enum.map(Application.started_applications(), &elem(&1, 0))
      end)

    apps =
      selected
      |> Enum.sort()
      |> Enum.take(64)
      |> Enum.map(fn app ->
        %{"id" => Atom.to_string(app), "started" => app in started}
      end)

    data = %{
      "started_at" => ctx.identity.started_at,
      "environment" => ctx.identity.environment,
      "build_id" => ctx.identity.build_id,
      "uptime_ms" => System.monotonic_time(:millisecond) - ctx.identity.started_mono_ms,
      "elixir_version" => System.version(),
      "otp_release" => System.otp_release(),
      "schedulers_online" => :erlang.system_info(:schedulers_online),
      "process_count" => :erlang.system_info(:process_count),
      "process_limit" => :erlang.system_info(:process_limit),
      "run_queue" => :erlang.statistics(:run_queue),
      "apps" => apps,
      "returned" => length(apps),
      "total" => length(selected),
      "operations" => ctx.operations,
      "roots" => ["core", "web"],
      "component_count" => count(ctx.component_count),
      "capabilities" => Enum.sort_by(ctx.capabilities, & &1["id"])
    }

    {:ok, data, Local.gap("apps", "row_limit", length(selected) - length(apps))}
  end

  defp count(fun) when is_function(fun, 0), do: fun.()
  defp count(value), do: value

  @doc "Checks only process liveness and availability of the settings table."
  def health(ctx) do
    results = Enum.map(Local.checks(), fn {id, name} -> check(ctx, id, name) end)
    {checks, gaps} = Enum.unzip(results)

    data = %{
      "checks" => checks,
      "status" => aggregate(checks),
      "returned" => length(checks),
      "total" => length(checks)
    }

    {:ok, data, List.flatten(gaps)}
  end

  defp aggregate(checks) do
    cond do
      Enum.any?(checks, &(&1["status"] == "fail")) -> "degraded"
      Enum.any?(checks, &(&1["status"] == "unknown")) -> "unknown"
      true -> "ok"
    end
  end

  defp check(ctx, id, name) do
    case Local.lookup(ctx, name) do
      nil -> result(id, "fail", nil, [])
      pid when is_pid(pid) and node(pid) == node() -> presence(ctx, id, pid)
      _ -> unknown(id)
    end
  end

  defp presence(ctx, id, pid) do
    if Process.alive?(pid) do
      {handle, gaps} = Local.reference(ctx, pid, "checks")
      status = if available?(ctx, id), do: "pass", else: "fail"
      result(id, status, handle, gaps)
    else
      unknown(id)
    end
  end

  defp available?(ctx, "core.settings_cache") do
    Map.get_lazy(ctx, :cache_available?, fn ->
      :ets.whereis(GoodBase.Settings.Cache) != :undefined
    end)
  end

  defp available?(_, _), do: true
  defp unknown(id), do: result(id, "unknown", nil, Local.gap("checks", "unavailable", 1))

  defp result(id, status, handle, gaps),
    do: {%{"id" => id, "status" => status, "process_id" => handle}, gaps}
end
