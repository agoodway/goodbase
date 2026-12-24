defmodule Mix.Tasks.Goodbase.Setup do
  @shortdoc "Checks setup providers and runs their automatic fixes"
  @moduledoc """
  Runs the setup checklist that superadmins see at `/admin/setup`.

      mix goodbase.setup --as EMAIL     # print the report, run every pending :auto step
      mix goodbase.setup --check        # print the report only
      mix goodbase.setup --only payments --check --json

  Options:

    * `--as EMAIL` - the superadmin fixes run as. The task refuses when that
      user is not a superadmin. Without it, any pending `:auto` step fails as
      `unauthorized`.
    * `--check` - print the report without running fixes.
    * `--only KEY` - limit the report and fixes to one provider, such as
      `payments`. An unknown key fails.
    * `--json` - print the result as one line of JSON instead of text.

  Fixes repeat while one of them makes another step `:auto`, so a step that
  depends on an earlier fix runs in the same invocation. Every run saves the
  results of all providers, which the admin banner reads.

  In a release, run `bin/setup-check [--json] [--only KEY]` for `--check`, or
  `bin/goodbase eval 'GoodBase.Release.setup!(as: "EMAIL")'` to run fixes.

  ## Exit codes

  | Mode | Condition | Exit |
  | --- | --- | --- |
  | any | the report ran and no fix failed | 0 |
  | default | a fix returned an error or crashed | 1 |
  | default | a check ended in `error`, such as a provider that crashed | 1 |
  | default | `--as` names a user who is not a superadmin | 1 |
  | `--check` | `GOODBASE_SETUP_STRICT=1` and a required step is pending | 1 |
  | `--check` | pending steps without `GOODBASE_SETUP_STRICT=1` | 0 |
  | any | `--only` names a provider that is not configured | 1 |

  A required step is pending when its status is `todo`, `blocked` or `error`.
  `todo` and `blocked` steps alone never fail the default mode. An `error`
  step does, because a check that crashed hides the `:auto` steps its fixes
  would have run.

  ## JSON output

  With `--json`, stdout is exactly one line, a JSON object, and logs go to
  stderr. Version 1 has these keys, and later versions only add keys:

      {
        "version": 1,
        "mode": "check" | "fix",
        "strict": true | false,          // GOODBASE_SETUP_STRICT=1 was set
        "error": null | "message",       // set when the run was refused
        "providers": [
          {"key": "payments", "label": "Payments", "steps": [
            {"id": "stripe_key", "label": "...",
             "status": "done" | "todo" | "blocked" | "error" | "unknown",
             "required": true, "detail": null | "text",
             "action": null | "auto" | "link", "link": null | "/path"}
          ]}
        ],
        "pending": [{"provider": "payments", "step": "prices"}],
        "fixes": [{"provider": "payments", "step": "webhook_endpoint",
                   "ok": false, "error": null | "message"}]
      }

  `providers` and `pending` show the state after the last fix ran. When
  `error` is set, `providers`, `pending` and `fixes` are empty.
  """
  use Mix.Task

  alias GoodBase.Release

  @switches [as: :string, check: :boolean, only: :string, json: :boolean]

  @impl Mix.Task
  def run(args) do
    {opts, _rest} = OptionParser.parse!(args, strict: @switches)

    if opts[:json], do: Logger.configure(level: :warning)

    code =
      Release.with_setup_logs(opts, fn ->
        Mix.Task.run("app.start")
        {code, output} = Release.setup(opts)
        IO.puts(output)
        code
      end)

    if code != 0, do: exit({:shutdown, code})
  end
end
