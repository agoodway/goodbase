defmodule GoodBase.Support.VisitorContext.GoodAnalytics do
  @moduledoc """
  Zero-dependency read-only `GoodBase.Support.VisitorContext` adapter for
  `apps/goodbase_analytics` / `GoodAnalytics`.

  Checks `Code.ensure_loaded?(GoodAnalytics)` at runtime so `goodbase_support`
  never depends on `:good_analytics` or `:goodbase_analytics`. Performs only
  read-only visitor lookups (never mutating merge state) and wraps every call in
  `try/rescue` so analytics errors never interrupt chat.
  """
  @behaviour GoodBase.Support.VisitorContext

  require Logger

  @impl true
  @doc "Resolves GoodAnalytics visitor context from `_ga_good` / `_ga_anon` cookies when GoodAnalytics is loaded."
  @spec fetch(GoodBase.Support.VisitorContext.input()) ::
          GoodBase.Support.VisitorContext.result()
  def fetch(%{cookies: cookies} = input) when is_map(cookies) do
    mod = analytics_module()

    if Code.ensure_loaded?(mod) and function_exported?(mod, :resolve_visitor, 2) do
      do_fetch(mod, cookies, input)
    else
      :skip
    end
  end

  def fetch(_), do: :skip

  defp do_fetch(mod, cookies, input) do
    workspace_id = workspace_id(mod, input)
    signals = build_signals(cookies)

    if map_size(signals) == 0 do
      :skip
    else
      case mod.resolve_visitor(workspace_id, signals) do
        {:ok, visitor} when is_map(visitor) ->
          {:ok,
           %{
             ga_visitor_id: Map.get(visitor, :id),
             context: extract_context(visitor)
           }}

        _ ->
          :skip
      end
    end
  rescue
    exception ->
      Logger.warning(
        "GoodBase.Support.VisitorContext.GoodAnalytics failed: #{Exception.message(exception)}"
      )

      :skip
  end

  defp build_signals(cookies) do
    %{}
    |> maybe_put(:ga_id, cookies["_ga_good"])
    |> maybe_put(:anonymous_id, cookies["_ga_anon"])
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, _key, ""), do: map
  defp maybe_put(map, key, val) when is_binary(val), do: Map.put(map, key, val)
  defp maybe_put(map, _key, _val), do: map

  defp workspace_id(mod, _input) do
    analytics_app = Module.concat([GoodBase, Analytics])

    cond do
      Code.ensure_loaded?(analytics_app) and
          function_exported?(analytics_app, :app_workspace_id, 0) ->
        analytics_app.app_workspace_id()

      function_exported?(mod, :default_workspace_id, 0) ->
        mod.default_workspace_id()

      true ->
        "00000000-0000-0000-0000-000000000000"
    end
  end

  defp extract_context(visitor) do
    %{
      "landing_page" => Map.get(visitor, :first_landing_page) || Map.get(visitor, :landing_page),
      "referrer" => Map.get(visitor, :first_referrer) || Map.get(visitor, :referrer),
      "utm_source" => Map.get(visitor, :first_utm_source) || Map.get(visitor, :utm_source),
      "utm_medium" => Map.get(visitor, :first_utm_medium) || Map.get(visitor, :utm_medium),
      "utm_campaign" => Map.get(visitor, :first_utm_campaign) || Map.get(visitor, :utm_campaign),
      "device" => Map.get(visitor, :device_type) || Map.get(visitor, :device),
      "browser" => Map.get(visitor, :browser),
      "country" => Map.get(visitor, :country)
    }
    |> Enum.reject(fn {_k, v} -> is_nil(v) or v == "" end)
    |> Map.new()
  end

  defp analytics_module do
    Application.get_env(:goodbase_support, :good_analytics_module, GoodAnalytics)
  end
end
