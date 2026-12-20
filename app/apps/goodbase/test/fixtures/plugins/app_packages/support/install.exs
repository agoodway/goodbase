import Config
config :goodbase_support, ecto_repos: [GoodBase.Repo]

if System.get_env("PACKAGE_SCENARIO") != "excluded" do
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

  config :goodbase, :extra_plugins,
    support: %{
      id: "goodbase.support",
      app: :goodbase_support,
      entry: GoodBase.Support.Plugin,
      activation: :installation,
      grants: [],
      allowed_kinds:
        ~w(workload_source pgflow_group runtime hook_source permission_feature notification_source email_template_source feature_flag_source storage_uploader browser_plug root_body admin_router admin_navigation browser_router navigation mcp_component)a
    }

  if config_env() == :test do
    config :goodbase, PgFlow, repo: GoodBase.Repo, max_concurrency: 10
  end

  config :goodbase, GoodBase.Plugins.Runtime,
    provider_deadline_ms: 30_000,
    host_shutdown_ms: 5_000

  config :goodbase, GoodBase.Plugins,
    registration_policies: %{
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
      }
    }
end
