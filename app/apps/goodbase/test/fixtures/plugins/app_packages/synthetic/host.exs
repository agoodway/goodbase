import Config

config :goodbase, :extra_plugins,
  proof: %{
    id: "compat.proof",
    app: :compat_proof,
    activation: :installation,
    entry: Proof.Entry,
    grants: [],
    allowed_kinds:
      ~w(public_router admin_router admin_navigation user_menu pre_parser_plug browser_plug account_on_mount socket root_head root_body hook_provider hook_source rule_provider command_palette_provider notification_source settings_source feature_flag_source email_template_source storage_uploader workload_source pgflow_group runtime)a
  }

config :goodbase_web, :plugin_sockets, [
  {"compat.proof", "proof", "/proof-socket", Proof.Socket, :guest}
]

config :goodbase, GoodBase.Plugins.Runtime, provider_deadline_ms: 9000, host_shutdown_ms: 1500
