defmodule GoodBase.Analytics.MCP.AdminTools do
  @moduledoc """
  Optional read-only superadmin MCP tools for querying analytics reports and
  time series (`GoodBase.Analytics` / `GoodAnalytics`).

  Include this module in an admin MCP server's `components:` (or set
  `admin_server: GoodBase.Analytics.MCP.AdminServer`):

      defmodule MyApp.MCP.AdminServer do
        use GoodBase.MCP.Server,
          admin: true,
          name: "my-app-admin",
          version: "1.0.0",
          components: [
            GoodBase.MCP.AdminTools.DebugLog,
            GoodBase.MCP.AdminTools.Workflows,
            GoodBase.MCP.AdminTools.Settings,
            GoodBase.MCP.AdminTools.FeatureFlags,
            GoodBase.MCP.AdminTools.Users,
            GoodBase.Analytics.MCP.AdminTools
          ]
      end

  All tools require `mcp:read` and a superadmin caller on `/admin/mcp`. Omit
  `account_slug` to inspect the installation-wide app workspace, or pass an
  account slug to inspect that account's workspace.
  """

  use GoodBase.MCP.Tools

  alias GoodAnalytics.Core.{Analytics, Audience}
  alias GoodAnalytics.Sources
  alias GoodBase.Accounts
  alias GoodBase.Accounts.{Account, Scope}
  alias GoodBase.Analytics, as: AppAnalytics
  alias GoodBase.MCP.{Context, Result}

  @day %{key: :day, label: "1d", seconds: 86_400}
  @week %{key: :week, label: "1w", seconds: 7 * 86_400}
  @not_set GoodAnalytics.SQL.not_set()

  access "get_analytics_report", scope: :read, superadmin: true

  tool "get_analytics_report",
       "Fetch analytics KPIs and top breakdowns (sources, entry pages, devices, countries, custom events) for the app workspace or one account's workspace over 7d, 30d, or 90d in UTC" do
    param(:range, :string,
      enum: ["7d", "30d", "90d"],
      default: "30d",
      description: "Trailing UTC day window: \"7d\", \"30d\", or \"90d\" (default \"30d\")"
    )

    param(:account_slug, :string,
      description:
        "Optional account slug to inspect that account's workspace; omit for the installation-wide app workspace"
    )

    param(:top, :integer,
      default: 8,
      minimum: 1,
      maximum: 50,
      description: "Maximum rows per ranked breakdown list (default 8)"
    )

    annotations(readOnlyHint: true)

    run(fn args, state ->
      with_superadmin(state, fn ->
        case resolve_workspace(args[:account_slug]) do
          {:ok, workspace} ->
            window = range_window(args.range)
            opts = [window: window]
            kpis = Analytics.kpis(workspace.id, opts)

            Result.ok(%{
              workspace: workspace.kind,
              account_slug: workspace.account_slug,
              range: args.range,
              start_at: window.start_at,
              end_at: window.end_at,
              kpis: format_kpis(kpis),
              sources:
                breakdown(workspace.id, :source_platform, :users, opts, args.top, &source_label/1),
              entry_pages: entry_pages(workspace.id, opts, args.top),
              devices:
                breakdown(
                  workspace.id,
                  :device_type,
                  :users,
                  opts,
                  args.top,
                  &(&1 |> other_label() |> String.capitalize())
                ),
              countries:
                breakdown(workspace.id, :country, :users, opts, args.top, &other_label/1),
              events:
                breakdown(
                  workspace.id,
                  :event_name,
                  :events,
                  opts ++ [filters: [event_type: "custom"]],
                  args.top,
                  & &1
                )
            })

          {:error, message} ->
            Result.error(message)
        end
      end)
    end)
  end

  access "get_analytics_timeseries", scope: :read, superadmin: true

  tool "get_analytics_timeseries",
       "Fetch a UTC time series of visitors, page views, or custom events for the app workspace or one account's workspace" do
    param(:metric, :string,
      enum: ["visitors", "pageviews", "events"],
      default: "visitors",
      description: "Metric to plot: \"visitors\", \"pageviews\", or \"events\" (custom events)"
    )

    param(:range, :string,
      enum: ["7d", "30d", "90d"],
      default: "30d",
      description:
        "Trailing UTC day window (7d and 30d use daily buckets; 90d uses weekly buckets)"
    )

    param(:account_slug, :string,
      description:
        "Optional account slug to inspect that account's workspace; omit for the installation-wide app workspace"
    )

    annotations(readOnlyHint: true)

    run(fn args, state ->
      with_superadmin(state, fn ->
        case resolve_workspace(args[:account_slug]) do
          {:ok, workspace} ->
            window = range_window(args.range)
            interval = if args.range == "90d", do: @week, else: @day
            {metric, filters} = metric_query(args.metric)

            points =
              workspace.id
              |> Analytics.timeseries(metric,
                window: window,
                bucket_interval: interval,
                filters: filters
              )
              |> Enum.map(fn point ->
                %{
                  date: point.bucket_start |> DateTime.to_date() |> Date.to_iso8601(),
                  value: point.value
                }
              end)

            Result.ok(%{
              workspace: workspace.kind,
              account_slug: workspace.account_slug,
              metric: args.metric,
              range: args.range,
              interval: interval.label,
              start_at: window.start_at,
              end_at: window.end_at,
              points: points
            })

          {:error, message} ->
            Result.error(message)
        end
      end)
    end)
  end

  defp with_superadmin(state, fun) do
    if Scope.superadmin?(Context.current().scope) do
      {:ok, fun.(), state}
    else
      {:ok, Result.error("Superadmin access is required"), state}
    end
  end

  defp resolve_workspace(nil) do
    {:ok, %{kind: "app", id: AppAnalytics.app_workspace_id(), account_slug: nil}}
  end

  defp resolve_workspace(raw_slug) when is_binary(raw_slug) do
    slug = String.trim(raw_slug)

    cond do
      slug == "" ->
        resolve_workspace(nil)

      String.contains?(slug, <<0>>) ->
        {:error, "Account not found: #{slug}"}

      true ->
        case Accounts.get_account_by_slug(slug) do
          %Account{} = account ->
            {:ok, %{kind: "account", id: account.id, account_slug: account.slug}}

          nil ->
            {:error, "Account not found: #{slug}"}
        end
    end
  end

  defp range_window(range) do
    days =
      case range do
        "7d" -> 7
        "30d" -> 30
        "90d" -> 90
      end

    end_at = DateTime.new!(Date.add(Date.utc_today(), 1), ~T[00:00:00])
    %{start_at: DateTime.add(end_at, -days * 86_400), end_at: end_at}
  end

  defp metric_query("visitors"), do: {:visitors, []}
  defp metric_query("pageviews"), do: {:pageviews, []}
  defp metric_query("events"), do: {:events, [{:event_type, "custom"}]}

  defp format_kpis(kpis) do
    %{
      visitors: kpis.visitors,
      new_visitors: kpis.new_visitors,
      pageviews: kpis.pageviews,
      sessions: kpis.sessions,
      engaged_rate: kpis.engaged_rate,
      bounce_rate: kpis.bounce_rate,
      avg_duration: kpis.avg_duration
    }
  end

  defp breakdown(workspace_id, dimension, metric, opts, limit, label) do
    workspace_id
    |> Audience.breakdown(dimension, opts ++ [metrics: [metric], limit: limit])
    |> Enum.map(&%{label: label.(&1.value), value: Map.fetch!(&1, metric)})
  end

  defp entry_pages(workspace_id, opts, limit) do
    Analytics.session_metrics(workspace_id, opts).entry_pages
    |> Enum.sort_by(fn {path, count} -> {-count, path} end)
    |> Enum.take(limit)
    |> Enum.map(fn {path, count} -> %{label: path, value: count} end)
  end

  defp source_label(@not_set), do: "Unknown"
  defp source_label(platform), do: Sources.platform_name(platform)

  defp other_label(@not_set), do: "Unknown"
  defp other_label(value), do: value
end
