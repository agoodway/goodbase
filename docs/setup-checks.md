# Setup checks

Optional apps and plugins contribute setup checklists that superadmins see at `/admin/setup`. The PgFlow job `setup_recheck` (`GoodBase.Setup.RecheckJob`) reruns every check in the background and saves the results, so the admin banner notices drift without calling remote services on every page load.

The job ticks every minute and runs only when the last saved check, background or from `/admin/setup`, is older than `setup:recheck_interval_minutes` (15 by default, 0 turns it off). Change the interval at `/admin/settings`, or lock it with `GOODBASE_SETUP_RECHECK_MINUTES`. Each step that was done and no longer is emits `[:goodbase, :setup, :regressed]`, which shows on `/admin/debug-log`.

## Hosts without pg_cron

The schedule is installed through pg_cron, so it never fires where pg_cron is not installed. On those hosts, call `GoodBase.Setup.RecheckJob.run()` from an external scheduler every minute, for example `bin/goodbase rpc 'GoodBase.Setup.RecheckJob.run()'`. Run it from one place per installation, as the job checks the interval itself and returns at once when nothing is due.
