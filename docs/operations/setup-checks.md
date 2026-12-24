# Setup checks

Optional apps and plugins contribute setup checklists that superadmins see at `/admin/setup`. The PgFlow job `setup_recheck` (`GoodBase.Setup.RecheckJob`) reruns every check in the background and saves the results, so the admin banner notices drift without calling remote services on every page load.

The job ticks every minute and runs only when the last saved check, background or from `/admin/setup`, is older than `setup:recheck_interval_minutes` (15 by default, 0 turns it off). Change the interval at `/admin/settings`, or lock it with `GOODBASE_SETUP_RECHECK_MINUTES`. Each step that was done and no longer is emits `[:goodbase, :setup, :regressed]`, which shows on `/admin/debug-log`.

PgFlow runs the schedule with `pg_cron` where it is usable and with its own scheduler otherwise; see [Recurring schedules](workloads.md#recurring-schedules). Development turns that scheduler off by default, so the background check runs there only after `cron_backend: :auto` is set in `config/user_app.dev.exs`. `/admin/setup` warns when the last saved check is older than three intervals.
