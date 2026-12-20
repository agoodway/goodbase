:test = Mix.env()
alias GoodBase.Runtime.{Diagnostics, SourceIndex}
alias GoodBaseWeb.AccountSettingsLive

Application.put_env(:goodbase_runtime, Diagnostics, trusted_apps: [:goodbase_web])
%{"id" => original, "line" => line} = File.read!("original.json") |> Jason.decode!()
"build_" <> _ = rebuilt = Diagnostics.build_id()
true = original != rebuilt
entry = Diagnostics.source_options()[:source_entries][AccountSettingsLive]
{:ok, hint} = SourceIndex.callback(entry, "save")
true = hint.line == line + 1
