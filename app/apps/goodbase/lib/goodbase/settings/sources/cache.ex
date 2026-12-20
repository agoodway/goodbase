defmodule GoodBase.Settings.Sources.Cache do
  @moduledoc "Whether read-through caching is enabled and how long cached entries live."
  @behaviour GoodBase.Settings.Source

  alias GoodBase.Settings.Setting

  @impl true
  def key, do: "cache"

  @impl true
  def name, do: "Cache"

  @impl true
  def description, do: "In-memory read-through caching and per-feature time-to-live bounds."

  @impl true
  def settings do
    [
      %Setting{
        key: "cache:enabled",
        label: "Enable cache",
        description:
          "Cache read-through lookups in memory across the app. Turning it off flushes the cache on every node.",
        type: :boolean,
        default: true,
        config: [:goodbase, :cache_enabled],
        env: "CACHE_ENABLED",
        on_change: &GoodBase.Cache.sync_enabled/0
      },
      %Setting{
        key: "cache:feature_flags_ttl_seconds",
        label: "Feature flags TTL (seconds)",
        description:
          "How long feature flag checks stay cached. Set to 0 to query the database on every check.",
        type: :integer,
        default: 300,
        config: [:goodbase, GoodBase.FeatureFlags, :cache_ttl_seconds],
        min: 0,
        max: 86_400
      },
      %Setting{
        key: "cache:feature_flags_stale_ttl_seconds",
        label: "Feature flags stale fallback TTL (seconds)",
        description:
          "How long expired feature flag cache entries may still be served if Postgres is temporarily unreachable. Set to 0 to disable stale fallback.",
        type: :integer,
        default: 3_600,
        config: [:goodbase, GoodBase.FeatureFlags, :stale_ttl_seconds],
        min: 0,
        max: 86_400
      },
      %Setting{
        key: "cache:feature_flags_fail_closed_on_error",
        label: "Feature flags fail closed on cold error",
        description:
          "When on, a cold cache miss during a transient database error returns false instead of raising.",
        type: :boolean,
        default: false,
        config: [:goodbase, GoodBase.FeatureFlags, :fail_closed_on_error]
      },
      %Setting{
        key: "cache:email_templates_ttl_seconds",
        label: "Templates TTL (seconds)",
        description:
          "How long template overrides, layouts, and parsed ASTs stay cached. Set to 0 to query the database on every render.",
        type: :integer,
        default: 300,
        config: [:goodbase, GoodBase.Templates, :cache_ttl_seconds],
        min: 0,
        max: 86_400
      },
      %Setting{
        key: "cache:oauth_metadata_ttl_seconds",
        label: "OAuth metadata TTL (seconds)",
        description:
          "How long OAuth client metadata documents stay cached. Set to 0 to fetch on every request.",
        type: :integer,
        default: 60,
        config: [:goodbase, GoodBase.Oauth, :cimd_cache_ttl_seconds],
        min: 0,
        max: 86_400
      }
    ]
  end
end
