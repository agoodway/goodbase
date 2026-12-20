import Config
# Synthetic all-package example. Set this literal to exactly the selected package dependencies.
selected =
  ~w(goodbase_webhooks goodbase_analytics goodbase_issues goodbase_search goodbase_realtime goodbase_runtime goodbase_support)a

if :goodbase_webhooks in selected do
  config :goodbase, :extra_plugin_validators,
    inbound_webhooks: GoodBase.Webhooks.Inbound.PluginExtension

  config :goodbase, :plugin_impact_providers, inbound_webhooks: GoodBase.Webhooks.Inbound
  config :goodbase_webhooks, ecto_repos: [GoodBase.Repo]
  config :goodbase_web, :webhook_receiver_plug, GoodBaseWeb.Webhooks.Inbound.Plug
  config :goodbase_webhooks, GoodBase.Webhooks, sources: []
  config :goodbase_webhooks, GoodBase.Webhooks.Inbound, handlers: []
end

if :goodbase_analytics in selected do
  config :goodbase_analytics, ecto_repos: [GoodBase.Repo]
  config :good_analytics, repo: GoodBase.Repo
  config :ua_inspector, remote_release: "6.5.2"
end

if :goodbase_issues in selected do
  config :goodbase_issues,
    ecto_repos: [GoodBase.Repo],
    local_enabled: true,
    browser_enabled: true,
    retention_days: 30,
    local_capacity: 128,
    cloud_enabled: true,
    async: true
end

if :goodbase_search in selected do
  config :goodbase_search, ecto_repos: [GoodBase.Repo]
  config :goodbase_search, limits: [suggest_max: 12]
end

if :goodbase_realtime in selected do
  config :goodbase_realtime, resources: []
end

if :goodbase_runtime in selected do
  config :goodbase_runtime,
    local_enabled: false,
    history_enabled: false,
    ecto_repos: [GoodBase.Repo]

  if config_env() == :dev do
    config :goodbase_runtime, GoodBase.Runtime.Diagnostics,
      trusted_apps: [:goodbase, :goodbase_web]
  end

  if :goodbase_issues in selected do
    config :goodbase_issues,
           :trusted_failure_provider,
           GoodBase.Runtime.Production.Collector.Callback

    config :goodbase_runtime, :extra_runtime_incident_sinks, local: GoodBase.Issues.IncidentSink
  end
end

if :goodbase_support in selected do
  config :goodbase_support, ecto_repos: [GoodBase.Repo]

  config :goodbase_support,
    bot_enabled: false,
    allow_anonymous_bot: true,
    max_anonymous_bot_turns: 10,
    on_responder_error: :handoff,
    unanswered_reminder_minutes: 10,
    responder: [
      module: GoodBase.Support.Responders.Grok,
      model: "grok-4-fast-reasoning",
      system_prompt: "You are a helpful product support assistant."
    ]
end

# Example installation IDs and registration keys. Bind the actual entry keys at installation.
policies = %{
  {"goodbase.search", :mcp_component, "search", "access"} => %{
    "list_sources" => {:member, :read},
    "search" => {:member, :read},
    "retrieve" => {:member, :read},
    "find_similar" => {:member, :read},
    "get_document" => {:member, :read},
    "get_passage" => {:member, :read}
  },
  {"goodbase.issues", :mcp_component, "issues", "access"} => %{
    "list_error_kinds" => {:superadmin, :read},
    "list_errors" => {:superadmin, :read},
    "get_error" => {:superadmin, :read},
    "resolve_error" => {:superadmin, :write},
    "reopen_error" => {:superadmin, :write},
    "set_error_muted" => {:superadmin, :write}
  },
  {"goodbase.support", :mcp_component, "support", "access"} => %{
    "get_support_stats" => {:superadmin, :read},
    "list_support_tickets" => {:superadmin, :read},
    "get_support_ticket" => {:superadmin, :read},
    "list_support_sessions" => {:superadmin, :read},
    "get_support_session" => {:superadmin, :read},
    "create_support_ticket" => {:superadmin, :write},
    "update_support_ticket" => {:superadmin, :write},
    "reply_to_support_ticket" => {:superadmin, :write},
    "send_support_session_message" => {:superadmin, :write},
    "transition_support_session" => {:superadmin, :write}
  },
  {"goodbase.analytics", :mcp_component, "analytics", "access"} => %{
    "get_analytics_report" => {:superadmin, :read},
    "get_analytics_timeseries" => {:superadmin, :read}
  }
}

config :goodbase, GoodBase.Plugins, registration_policies: policies
