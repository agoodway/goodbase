unless Code.ensure_loaded?(GoodBase.UmbrellaApps) do
  Code.require_file("umbrella_apps.exs", __DIR__)
end

user_apps_inputs =
  if File.exists?(Path.join(__DIR__, "user_apps.exs")), do: ["user_apps.exs"], else: []

[
  plugins: [Phoenix.LiveView.HTMLFormatter],
  inputs: ["mix.exs", "umbrella_apps.exs", "config/*.exs"] ++ user_apps_inputs,
  subdirectories: GoodBase.UmbrellaApps.active_app_paths(__DIR__)
]
