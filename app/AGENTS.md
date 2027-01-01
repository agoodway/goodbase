This is an Elixir umbrella built on Goodbase using the Phoenix web framework. Put all product code in your own app under `apps/<your_app>` and configuration in `config/user_app.exs`; leave `apps/goodbase*` and upstream config files unmodified.

> **Working on Goodbase itself?** Load the **`gb-develop`** skill ([`../.agents/skills/gb-develop/SKILL.md`](../.agents/skills/gb-develop/SKILL.md)) and read [`references/elixir.md`](../.agents/skills/gb-develop/references/elixir.md) before modifying upstream apps (`apps/goodbase*`).

## Downstream extension guides

- [Account profiles, operation exposure and usage](../docs/features/account-profiles.md)
- [Account lifecycle, metadata, audit sinks, roles and policy checks](../docs/extensibility/domain.md)
- [Browser and API routing, authentication, settings sections, channels and test helpers](../docs/extensibility/web.md)
- [OAuth, MCP, notifications and templates](../docs/extensibility/platform.md)
- [Views, command palette, caches, settings, rate limits and storage](../docs/extensibility/registries.md)

## Project guidelines

- For local debugging on Linux with `goodbase_runtime` selected, start Phoenix with `GOODBASE_RUNTIME=1 mix phx.server` and run `goodbase runtime discover --json` from the same checkout. Pin the VM with `--instance`, check coverage, and verify the actual app outcome independently. The [Runtime guide](../docs/runtime/README.md) covers single-tab recording, diagnosis and offline comparisons.

- Scaffold a new user app (plus `config/user_app.exs`) from `app/` with `mix goodbase.gen.app <name>` (`--mcp`, or `--with-routines` when `goodbase-plugin-routines` is installed). Releases (`mix release goodbase`), `app/Dockerfile`, `app/fly.toml`, `PHX_SERVER=true`, and `MAILER_ADAPTER=disabled` work out of the box.
- Generate an account-scoped record type with `mix goodbase.gen.resource Request title:string --app my_app` (`--api` for `/api/v1`, `--mcp` for MCP tools). It writes the migration, context, schema, permissions, dashboard page and tests, and prints the routes and config to add (navigation, permissions and the API router for `config/user_app.runtime.exs`, MCP components for `config/user_app.exs`); it never edits existing files.
- An app with its own tables sets `config :my_app, ecto_repos: [GoodBase.Repo]` in `config/user_app.exs` and keeps migrations in its `priv/repo/migrations`; the umbrella `mix ecto.migrate` and `GoodBase.Release.migrate/0` run them. Generate each one from `app/` with `mix ecto.gen.migration create_orders --migrations-path apps/my_app/priv/repo/migrations`. Without `--migrations-path` it writes into `apps/goodbase`, from any directory, because `GoodBase.Repo` belongs to `:goodbase`.
- In a worktree, `scripts/setup_branch_db.sh` creates its own databases and saves their name as `BRANCH_DB` in `.env.dev.local`; every `mix` command then uses them. To run a dev command on another database, such as a scratch one, write `BRANCH_DB= DATABASE_URL=ecto://postgres:postgres@localhost/scratch mix ecto.migrate`, and put the same prefix on `ecto.create`, `ecto.rollback` and `ecto.drop`. With `DATABASE_URL` alone the command stops and names both databases.
- To roll back only your app's newest migration, run `mix ecto.rollback --migrations-path apps/<your_app>/priv/repo/migrations --step 1`. Without the path it rolls back the newest migration of any app.
- Installing a plugin gives its permissions only to Owners and to accounts created later. Admins and Members of existing accounts get nothing until your app grants them, as in the next rule, with each permission's `default_roles` as the guide. A test that creates its account won't show this.
- To give a new permission to roles that already exist, call `GoodBase.Authorization.grant_to_template_roles("member", ["orders:view"])` in a migration in your app; don't write SQL for it. [Giving a new permission to existing roles](../docs/auth/authentication.md#giving-a-new-permission-to-existing-roles) has the whole migration.
- Layered user config (never shipped upstream): `config/user_app.exs` loads before `config/{dev,test,prod}.exs`, `config/user_app.{dev,test,prod}.exs` loads after the matching env file so per-env user overrides win, and `config/user_app.runtime.exs` is evaluated at the end of `config/runtime.exs` (and copied into OTP releases and `app/Dockerfile` automatically). Never edit upstream `config/runtime.exs` for product secrets or env vars.
- `GoodBase.PgFlow` merges upstream jobs with keyword-merged `config :goodbase, :extra_pgflow_jobs` / `:extra_pgflow_flows` and user-app `config :goodbase, GoodBase.PgFlow, jobs: [...], flows: [...]` at boot. See [Background and scheduled jobs](#background-and-scheduled-jobs) for adding one. Apps that start workers dynamically after boot use `GoodBase.PgFlow.enabled?/0` and `GoodBase.PgFlow.start_worker/2`, which handles `NOTIFY` registration cleanly.
- `GoodBase.Release.migrate/0` discovers all configured Ecto repos (`GoodBase.Release.repos/0`, respecting `config :goodbase, GoodBase.Release, exclude_repos: [...]`), runs migrations, provisions OAuth, and executes post-migration `{Mod, :fun}` / `{Mod, :fun, args}` hooks from `:extra_release_tasks` and `config :goodbase, GoodBase.Release, post_migrate: [...]` inside `Ecto.Migrator.with_repo(GoodBase.Repo, ...)` (each hook must return `:ok` or `{:ok, _}` or deployment raises).
- `apps/goodbase/priv/repo/seeds.exs` runs `GoodBase.Seeds.run_user_seeds/0`, executing `run/0` modules from `:extra_seeds` / `config :goodbase, GoodBase.Seeds, modules: [...]` and auto-discovered `priv/repo/seeds.exs` in loaded sibling apps whose `:ecto_repos` lists `GoodBase.Repo`.
- Dev live reload watches sibling apps (`apps/*/lib/**/*.{ex,heex}`) automatically and appends `config :goodbase_web, :extra_live_reload_patterns`. `EndpointPlugs` and `BrowserPlugs` cache `plug.init/1` results in `:persistent_term` via `GoodBaseWeb.Plugs.PlugCache`.
- In umbrella tests, use `GoodBase.TestEnv.merge_keyword_env/3` (in `test_helper.exs`) and `GoodBase.TestEnv.put_env_on_exit/3` so optional/user apps never clobber shared keyword config. `GoodBase.FeatureTags.configure_exclusions/0` auto-excludes `:mcp`, `:horde`, `:oauth`, and `:durex` tests when those features are disabled.
- Use `mix precommit` (or `just check` from repo root) when you are done with all changes and fix any pending issues.
- Use the already included `:req` (`Req`) library for HTTP requests; **avoid** `:httpoison`, `:tesla`, and `:httpc`.

### Phoenix v1.8 guidelines

- **Always** wrap page LiveView templates with `<Layouts.app flash={@flash} ...>` (or `<Layouts.admin ...>` for `/admin` pages). Pages inside `account_scope` already get the dashboard layout, so they don't wrap.
- `GoodBaseWeb.Layouts` is aliased when using `GoodBaseWeb, :live_view` / `:html`, so you can use `<Layouts.app>` without re-aliasing it.
- Anytime you run into errors with no `current_scope` assign, you placed the route outside the right router scope/`live_session` or forgot to pass `current_scope` to `<Layouts.app>`.
- You are **forbidden** from calling `<.flash_group>` outside of `Layouts`.
- **Always** use `<.icon name="hero-x-mark" class="w-5 h-5"/>` for icons; **never** use `Heroicons` modules or similar.
- **Always** use the imported `<.input>` component from `GoodBaseWeb.Components.Forms` for form inputs. If you override `class` on `<.input>`, no default classes are inherited, so your classes must fully style the input.

### JS and CSS guidelines

- **Use Tailwind CSS classes and custom CSS rules** (in `apps/goodbase_web/assets/css/user_app.css`) to style interfaces.
- **Never** use `@apply` when writing raw CSS.
- Build controls from the shared components in [../DESIGN.md](../DESIGN.md), not daisyUI component classes. daisyUI supplies only the theme tokens.
- Only the Mix-managed `app.js` and `app.css` bundles are supported — do not add external `<script src>` or `<link href>` tags in layouts, and **never write inline `<script>custom js</script>` tags within templates** (use colocated hooks or `user_app.js`).

### UI/UX & design guidelines

- Follow [../DESIGN.md](../DESIGN.md): theme tokens, one accent, sentence-case labels, visible focus, and AA contrast. Its design system governs any general design guidance or skill.
- Before writing markup, check Goodbase's shared components (`GoodBaseWeb.Components.Actions`, `Forms`, `Dialogs`, `Data`, `Status`, `Page`).
- A page passes `class` to a shared component for layout only (width, margin).
- Use `<.button>` for buttons, `<.input>` for form fields, `<.table>` for tables, `<.editor_dialog>` and `<.confirm_dialog>` for modals, `<.notice>` for messages that stay, and `<.icon>` for icons.

## Brand and a user app's hooks

- Configure your product's name, mark, and logo with `config :goodbase_web, :brand, name: "Acme", mark: "AC", logo: "/images/logo.svg"` (`GoodBaseWeb.Brand`). Put it, and the `:dashboard_nav`, `:admin_nav`, `:user_menu` and `:dashboard_top_bar` entries below, in `config/user_app.runtime.exs`: they are read only at runtime, and editing them in `config/user_app.exs` recompiles `goodbase_web`. Never hardcode the product name in templates; call `GoodBaseWeb.Brand.name()` or render `<Layouts.brand_mark />`.
- Put your LiveView JS hooks in `apps/goodbase_web/assets/js/user_app.js`. For colocated hooks, export `{hooks}` from `"phoenix-colocated/<your_otp_app>"`; `app.js` registers them after upstream's.
- Add items to the dashboard account menu (between Admin and Log out) with `config :goodbase_web, :user_menu, billing: [label: "Billing", icon: "hero-credit-card-mini", path: "/dashboard/accounts/:account_slug/billing", permission: "billing:view"]`. Items take the sidebar's options (`Notifications` and `Settings` are defaults; `key: false` removes one).
- Add widgets to the dashboard top bar (left of the notification bell) with `config :goodbase_web, :dashboard_top_bar, plan_badge: {MyAppWeb.TopBar, :plan_badge}`. Each function component receives `current_scope` and `current_account` (`nil` outside an account); see `GoodBaseWeb.Layouts.top_bar_widgets/1`.
- Put your CSS in `apps/goodbase_web/assets/css/user_app.css`. For colocated CSS, add `@import "phoenix-colocated/<your_otp_app>/colocated.css";`. Rules there are unlayered, so they win over upstream's `@layer components`. Never write `*/` inside a comment (e.g., a glob path): it closes the comment and breaks the build.

## Telemetry and the debug log

Emit `:telemetry` events to report what your app did. The debug log (`GoodBase.DebugLog`, screen at `/admin/debug-log` for superadmins) stores registered events; producers only emit.

When emitting an event:

- Name it `[:app, :context, :thing, :start | :stop | :exception]`.
- Include `account_id` in metadata when known, and keep metadata free of secrets.
- In a background job, set `Logger.metadata(request_id: id)` or pass `:correlation_id` in metadata so entries share an id (requests and LiveViews already get one).

Register your handlers and metrics from your app's `Application.start/2`, before its supervisor starts:

    GoodBase.DebugLog.register(
      handlers: [MyApp.DebugLog.StripeHandler],
      capture: [[:my_app, :mailer, :send, :stop]],
      redact_keys: ["ssn"]
    )

    GoodBaseWeb.Telemetry.register_metrics(MyApp.Metrics)

- `capture:` stores an event as-is; implement `GoodBase.DebugLog.Handler` when an entry needs a custom shape.
- `MyApp.Metrics` exports `metrics/0`. To ship metrics, start your own reporter with `metrics: GoodBaseWeb.Telemetry.metrics()`.
- Add `on_mount GoodBaseWeb.CorrelationHook` to your app's `live_view` macro.

## Add a unit: wrap, declare, tag, check

A unit is one thing your product does for someone through a page, an API route or a job, such as placing an order. Every unit takes the same four steps, all in `apps/<your_app>` and `config/user_app.runtime.exs`. They replace hand-written event tests, operation catalogs and drift tests, so don't write those.

1. **Wrap the business call** in the context function every entry point calls: `GoodBase.Instrumentation.operation(scope, "orders.checkout", [classify: &checkout_outcome/1], fn -> ... end)`. Use a constant dotted name. `classify` maps each return value to `:success`, `:accepted`, `:invalid` (bad input, or the record's state doesn't allow it, such as cancelling a shipped order), `:rejected` (the person isn't permitted) or `:cancelled`, or to the faults `:failed` and `:unknown`. Without `classify`, `:ok` and `{:ok, _}` are `:success` and everything else is `:unknown`.
2. **Declare the unit** in a `GoodBase.Features.Source` module, such as `apps/<your_app>/lib/<your_app>/features/orders.ex`, and list it in `config/user_app.runtime.exs` as `config :goodbase, :extra_feature_sources, <your_app>: [MyApp.Features.Orders]`. [members.ex](apps/goodbase_web/lib/goodbase_web/features/members.ex) is the worked example, about 15 lines per unit. Tests tag the unit's `id`; `operations` lists the names passed to `operation`, first the one the tests check, as `members.add` runs `members.invite`. Declare each outcome a caller can cause, with one sentence saying what is stored afterwards. Never declare faults. Declare `rejected` only when the operation itself can refuse: an API route's `access` rule refuses a caller before the operation starts, so prove that refusal with an ordinary test.
3. **Tag one test per declared outcome**, run the entry point inside `run_unit`, then assert the stored state that the outcome's sentence promises. `GoodBase.DataCase` and `GoodBaseWeb.ConnCase` import `run_unit`:

   ```elixir
   @tag unit: "orders.checkout", outcome: :rejected
   test "someone without the permission orders nothing", ctx do
     run_unit(ctx, fn -> Orders.checkout(ctx.scope, attrs()) end)
     assert Orders.list(ctx.account) == []
   end
   ```

   `run_unit` fails unless the unit's first operation ended exactly once with the tagged outcome. It also counts the queries `fun` makes, including those of the LiveViews and tasks the test started, and the units report shows the count. Drive the entry point a person uses: submit the LiveView form, call the API route through `conn`, or run the job with `MyApp.NightlyReport.perform(%{}, %{})`. When a page turns someone away before it loads, prove `rejected` by calling the context function. End a LiveView `fun` with `render(view)` unless the save leaves the page, and keep other LiveViews on the same account closed during it. Read the stored state back from the database; a flash or a return value proves nothing. Give the person a second account with its own data and assert it is unchanged after every outcome, or code that writes to their other account passes.
4. **Run the check** from `app/`: commit, because results belong to the commit they ran on, then `mix test`, then `mix goodbase.units` (`--json` for the same report as JSON). It lists every outcome without a passing test and every catalog or recipe problem, and exits 1 while any remain. `mix test apps/<your_app>/test` is a partial run, so other apps' outcomes show `not run`. Finish with a full `mix test` that exits 0; the report judges only tagged tests.

- **To keep examples of a unit in production** with GoodBase Runtime, declare the page event that runs it on the unit, the LiveView or component module and its event:

  ```elixir
  entrypoints: [{GoodBaseWeb.AccountUserFormComponent, "save"}]
  ```

  Then name the unit in the Runtime policy, beside `accounts: :all` or in one account's settings, with the triggers that keep an example: a page event of at least `slow_ms`, an exception, or both.

  ```elixir
  capture: %{
    "members.add" => [slow_ms: 750, exceptions: true]
  }
  ```

  Name the event that runs the operation, such as `save`, not `validate`. Each page event belongs to one unit, and a unit with more than one operation can't be captured. A policy that names a module renamed since stops Runtime at boot and logs the unit. Rules you write yourself, aliases and `capture_units` remain for advanced cases; see [Capture a unit's operation](../docs/runtime/production.md#capture-a-units-operation).
- **Prove each test can fail.** Before you commit, take each condition in the outcome's sentence in turn, such as which item, how many, whose account, which accounts and which night. Break the code for that condition alone, watch a test fail, and revert. When none fails, the test's data can't show the difference: submit values other than the form's defaults, add a row that each condition must leave out, and run a repeating job for two dates.
- When you change code a unit's entry point calls, rerun step 4.
- **Watch for one query per row.** When an entry point lists or works through many records, add an ordinary test that measures it with one record and with several, using `{_, queries} = GoodBase.QueryBudget.measure(fn -> ... end)`, and assert `length(queries)` is the same for both. To hold one call to a fixed limit as well, pass it: `run_unit(ctx, [max_queries: 15], fn -> ... end)`. An upstream update or a new plugin can then fail that test, so set a limit only where the count matters.
- When an API route or a job reuses a page's operation, give it its own unit, so its outcomes are tested through that entry point. Production counts belong to the operation, so the two units share them, and each unit's page says so. A job that works through many accounts wraps the whole run in an operation of its own, because `run_unit` expects the operation to end once.
- When an outcome's meaning changes, pass `revision: 2` to `operation` and declare `{"orders.checkout", 2}`, so old and new measurements never mix.
- **Plugins can add units too.** To show an installed plugin's units, admit `:feature_source` in its `:extra_plugins` entry in `config/user_app.exs`. A full `mix test` copies the results the plugin ships while they match its installed code. The units pages mark those outcomes "Tested by plugin" in gray; green "Tested" means your own test passed. A plugin's missing test doesn't fail `mix goodbase.units`. To prove one of its outcomes yourself, tag your test with the plugin's unit ID; your result replaces the plugin's, and a failure fails your check. To write a plugin's units, see [plugin testing](../docs/extensibility/plugin-testing.md#units).
- A test that needs a plugin's permissions needs the plugin installed in the test database, or its routes answer 403. After `ExUnit.start()` in `apps/<your_app>/test/test_helper.exs`, add `{:ok, _} = Ecto.Adapters.SQL.Sandbox.unboxed_run(GoodBase.Repo, &GoodBase.Plugins.Host.sync/0)`.
- Never assert a duration in ExUnit.
- A `:telemetry` handler runs in the caller's process. Do no I/O in it and never raise into the caller. Test that input it can't process returns `:ok` and leaves the caller's result unchanged.
- **To prove a page in a real browser**, use the `verify-goodbase` skill. Product recipes live in `apps/<your_app>/verify/`. Name each one `<your-app>-<name>.md`, starting with your app's name and using `-` for `_`, such as `shop-checkout.md`. Label each step that proves an outcome, such as `(orders.checkout: success)`. When the code a recipe covers moves or is renamed, update the recipe's `paths` front matter. When a page's URL changes, also update the unit's `routes`, the sidebar item's `path` in `config/user_app.runtime.exs` and the recipe's steps; `mix test` fails on a unit route or sidebar path that no router serves, and names the file to change. The [recipe contract](../.claude/skills/verify-goodbase/features/README.md) has the format.

Never edit upstream files to make a test pass. Propose an extension point with the `gb-rfc-issue-open` skill instead.

## Background and scheduled jobs

Every PgFlow job needs a migration that compiles it into the database. For a job with a `cron:` in `@job`, the same migration registers its schedule. Write the job in your app, then from `app/`:

1. Generate the migration: `mix pgflow.gen.job_migration MyApp.NightlyReport --migrations-path apps/my_app/priv/repo/migrations`. Without `--migrations-path` it writes into `priv/repo/migrations`, which nothing migrates.
2. List the job in `config/user_app.exs`: `config :goodbase, GoodBase.PgFlow, jobs: [MyApp.NightlyReport]`.
3. Run `mix ecto.migrate`.

- The job's slug is its `queue:` value, such as `:my_app_nightly_report`, and must differ from every other job's.
- Schedules run with or without `pg_cron`, except in development and tests, where PgFlow's own scheduler is off. To see one fire in development, set `config :goodbase, GoodBase.PgFlow, cron_backend: :auto` in `config/user_app.dev.exs`.
- To change a schedule, edit `cron:` and add a migration by hand. Generating the job's migration again gives a duplicate name, and `mix ecto.migrate` stops. Create the file with `mix ecto.gen.migration reschedule_nightly_report --migrations-path apps/my_app/priv/repo/migrations` and give it the new and the old schedule:

  ```elixir
  def change do
    execute "SELECT pgflow.schedule_cron('my_app_nightly_report', '45 4 * * *', '{}'::jsonb, 'Etc/UTC', 'auto')",
            "SELECT pgflow.schedule_cron('my_app_nightly_report', '30 2 * * *', '{}'::jsonb, 'Etc/UTC', 'auto')"
  end
  ```

- Old runs stay until you delete them. To have Goodbase's daily prune job delete finished runs older than seven days, list the queue in `config/user_app.exs`: `config :goodbase, :extra_pgflow_prune, my_app: ~w(my_app_nightly_report)`.
- Once a job has run, rolling back its migration fails on a foreign key. At the top of the generated `down`, delete the job's rows from `pgflow.step_tasks`, `pgflow.step_states` and `pgflow.runs`, in that order, each `WHERE flow_slug = 'my_app_nightly_report'`.

## Is it working in production?

When someone reports that a feature is failing, start at **Admin → System → Units** (`/admin/units`), then open the unit. Its page says when failures began and on which build, and whether the deployed commit's tests passed (see [test results](../docs/operations/deployment.md#test-results)). Counts need Observability: `mix goodbase.observability.setup` turns it on in development, and its [README](apps/goodbase_observability/README.md) covers releases. Read the metrics tables directly only for what the page doesn't show. To stop recording one operation, set `config :goodbase, GoodBase.Features, observe: %{"orders.checkout" => false}`.

## Error tracking

If `apps/goodbase_issues` is enabled:

- Report caught exceptions manually with `GoodBase.Issues.report/3` or `GoodBase.Issues.report_message/2`.
- Keep secrets out of context; `:phoenix, :filter_parameters` and `:goodbase_issues, :filter_parameters` redact matching keys automatically.
- Optional cloud forwarding (`GOODISSUES_API_URL`, `GOODISSUES_API_KEY`, `GOODISSUES_PROJECT_ID`) and optional monitors (`SystemMonitor`, `NetworkScanner`, `HeartbeatMonitor`, `Otel`, `CloudIPBlocker`, `HealthRouter`) are configured under `:goodbase_issues` in `config/user_app.exs`.

## Audit log

`GoodBase.Audit` wraps `goodaudit_ex`. See [Audit log](../docs/core/platform-services.md#audit-log) for a worked example.

- Record security- or business-relevant writes with `GoodBase.Audit.log(scope, "thing.verbed", {"thing", id}, metadata: %{...})` inside the transaction of the change, after the permission check passes. Never call `GoodauditEx.create_audit_log` directly (it bypasses the queue and retries).
- Name actions `"<resource>.<past-tense verb>"` in lowercase. Use string keys in `metadata` and keep tokens, passwords, and secrets out.
- `log/4` is a no-op returning `:ok` when `GOODAUDIT_API_KEY` or `GOODAUDIT_URL` is unset (such as in tests). To assert queued entries in tests, set `config :goodbase, GoodBase.Audit`, run with `async: false`, and inspect `audit_deliver` runs in `pgflow.runs`.
- Add `on_mount GoodBaseWeb.AuditRequestInfo` to your app's `live_view` macro so LiveView audit entries include client IP and user agent.

## Rate limiting

`GoodBase.RateLimit` wraps Hammer with a PubSub-synced ETS store. See [Rate limiting](../docs/core/distributed.md#rate-limiting) for a worked example.

- Use `GoodBaseWeb.Plugs.RateLimit` on HTTP routes and `GoodBase.RateLimit.check/3` or `check_all/2` in LiveViews and contexts. Keep keys as strings so swapping to a Redis backend requires no caller changes.
- Configure custom bucket defaults under `config :goodbase, GoodBase.RateLimit, buckets: [...]`. Superadmins can tune upstream buckets at `/admin/settings`.
- Rate limiting is `enabled: false` in `config/test.exs` so `async: true` tests stay isolated. Tests exercising rate limits run with `async: false`, enable it in `setup`, and call `GoodBase.RateLimit.reset/0`.

## Account-scoped routes

An account is named in URLs by its slug, never its id.

- Put your product's browser routes in your own router (`use GoodBaseWeb.BrowserRouter`, configured via `config :goodbase_web, :browser_router, MyAppWeb.Router`), inside `account_scope MyAppWeb do ... end`. It mounts them under `/dashboard/accounts/:account_slug` in the dashboard layout, loads `@current_account` for members, and redirects non-members to `/dashboard`. Never add user routes to `GoodBaseWeb.Router`.
- Replace the account home page (`/dashboard/accounts/:account_slug`) with `config :goodbase_web, :dashboard_home, MyAppWeb.HomeLive` in `config/user_app.exs` (read at compile time, so do not put it in `runtime.exs`). Your LiveView joins the account `live_session` with `@current_scope` and `@current_account`, and assigns `active_nav: :dashboard` and `page_title` itself.
- Add sidebar items with `config :goodbase_web, :dashboard_nav, account: [items: [widgets: [label: "Widgets", icon: "hero-cube", path: "/dashboard/accounts/:account_slug/widgets", permission: "widgets:view"]]]` and assign `active_nav: :widgets` in the LiveView. Config merges by key; `key: false` removes an item or section. See `GoodBaseWeb.Layouts.sidebar_content/1` for options.
- Build links with `account.slug`: `~p"/dashboard/accounts/#{@current_account.slug}/things"`.
- Look up an account from a URL with `GoodBase.AccountContext.get_account_for_user_by_slug/2`. Use ids only for foreign keys, session, and internal lookups.
- Slugs are lowercase letters and digits joined by single hyphens, unique, and derived from the name when omitted.

## Account members and roles

A membership (`AccountUser`) holds roles, and roles grant permissions. Every account is seeded with Owner, Admin, and Member; Owner is locked and holds the catalog (capped by `account_permissions` when an account uses `permission_mode: :custom`). Register your product's `GoodBase.Authorization.Feature` modules under `config :goodbase, GoodBase.Authorization, features: [...]` (list only your own modules; listing an upstream one raises). See [Roles and permissions](../docs/auth/authentication.md#roles-and-permissions) for a worked example.

- Gate a LiveView with `on_mount {GoodBaseWeb.UserAuth, {:require_permission, "billing:view"}}` after `:load_account_context`. Gate UI controls with `GoodBase.Authorization.can?(@current_scope, name)` (display only).
- Guard every write with `Authorization.permission_transaction/3`, or `change_permissions/3` for role, assignment, and ownership changes. Both re-check permissions against the database. Hiding a button does not stop a forged event.
- Failures return `{:error, :unauthorized}`. Unknown permission names raise `ArgumentError`.
- Existing Admin and Member roles receive newly added permissions only via `Authorization.grant_to_template_roles/2` in a data migration.
- A LiveView may export `permissions_changed/1` to reload data when roles change.

## Notifications

Register your `GoodBase.Notifications.Source` modules under `config :goodbase, GoodBase.Notifications, sources: [...]` (do not list upstream's Members source). Each kind defines defaults for `in_app` (`:immediate | :off`) and `email` (`:immediate | :digest | :off`), overridable per member at notification settings. See [Notifications](../docs/features/notifications.md#notifications) for a worked example.

- Send notifications with `GoodBase.Notifications.notify/4` inside the transaction of the change it reports. Pass candidate user ids; it drops the actor, non-members, users lacking the kind's `permission`, and users with both channels off. Never insert `notifications` rows directly.
- Kind names are `"<source key>:<name>"` in lowercase, and each kind's `permission` must be in the permission catalog (validated at startup).
- `render/2` runs on every read (and at digest send time) with the reader's current scope. Keep it cheap, re-check access there (returning `path: nil` when denied), and never raise on older `params`. Store `params` with string keys.
- Do not send both a product email and an immediate notification email for the same event: default that kind's email channel to `:off`.
- Render notifications in custom UI with `GoodBaseWeb.Components.Notifications.notification_item/1`.
- In tests, `GoodBase.NotificationsFixtures` provides `notification_fixture/3`.

## Impersonation

During impersonation (`GoodBase.Accounts.Impersonation`), `scope.user` (and `scope.account_user`) are the target's and `scope.impersonator` names the real person.

- Act as the target by default by reading `scope.user`. Read `Scope.real_user/1` only where a record must name the person at the keyboard (`GoodBase.Audit.log/4` handles this automatically when given `scope`).
- Refuse with `Scope.impersonating?/1` any action that would outlive impersonation as the target (credentials, service accounts and their keys, grants to outside clients). Enforce the refusal in the context/action, not only in the UI.
- Guard writes with `permission_transaction/3` as usual: it rejects scopes whose impersonation has ended or expired.

## MCP tools

An MCP endpoint serves each account at `/accounts/:account_slug/mcp` (and an optional superadmin endpoint at `/admin/mcp` when `config :goodbase, GoodBase.MCP, admin_server: ...` is set). See [OAuth and MCP](../docs/mcp/overview.md) for a worked example.

- Define tools in your app with `use GoodBase.MCP.Tools` (scaffold with `mix goodbase.gen.mcp_tool`). Register each tool component under its own key with `config :goodbase, :extra_mcp_components, "my_app.tool_name": MyApp.MCP.ToolNameTools` (the key is keyword-merged, so registrations from different files and environments add up instead of replacing each other; `key: false` removes one). Components registered this way also mount alongside a custom server (`use GoodBase.MCP.Server, components: [...]`) pointed to by `config :goodbase, GoodBase.MCP, server: MyApp.MCP.Server` (or `admin: true` for `admin_server:`). Never edit `GoodBase.MCP.*` or `GoodBaseWeb.MCP.*`.
- Every tool must declare `access "tool_name", scope: :read | :write, permission: "feature:name" | nil` (or `superadmin: true` on an admin server). Use `permission: nil` only for tools any member may call. Service accounts may call a tool that has a permission, unless you add `service_account: false`. With `permission: nil` they are refused unless you add `service_account: true`. Values must be literals, and permissions must be in the catalog. Add `import_deps: [:goodbase]` to your app's `.formatter.exs` so `mix format` keeps `access` without parentheses.
- Read the caller via `GoodBase.MCP.Context.current().scope` inside the tool's `run` callback (never in a spawned process) and pass it to the same context functions your pages call. `scope.user` is `nil` for a service account.
- Guard writes with `Authorization.permission_transaction/3` inside the context function; `access` is the first gate, not the only one.
- For MCP Apps views, declare a `ui://` resource with `mime_type "text/html;profile=mcp-app"`, its own `access "ui://...", scope: ..., permission: ...` rule, and a `read` returning `GoodBase.MCP.Result.view(uri, html, ui)`. Link a tool with `meta %{"ui" => %{"resourceUri" => "ui://..."}}` and return view-only data via `Result.ok(value, meta)` while keeping `value` meaningful for clients without a view. Do not declare tools or views inline in the server module.
- Optional Agent Skills: set `config :goodbase, GoodBase.MCP, skills: {:my_app, "priv/skills"}`. Skills are served to any OAuth token or service account credential with `mcp:read` without a permission check, so keep account data out of them.
- Test tools by POSTing `tools/call` to `/accounts/<slug>/mcp` with an OAuth bearer token or a service account API key (`mcp:read`/`mcp:write`); see [Testing your server](../docs/mcp/overview.md#testing-your-server).
- In production, narrow `config :goodbase_web, GoodBaseWeb.ClientIP` (`headers:`, `trusted_proxies:`) to your deployment's proxy so DCR rate limiting keys on the real client IP.

## Change data capture

[CDC](../docs/features/cdc/README.md) ships in the umbrella. Select it in `user_apps.exs`, migrate, and register `GoodBase.CDC.Plugin` through `:extra_plugins` in `config/user_app.exs`. Keep capture disabled until the source, routes and reader are provisioned. Use the [gb-cdc skill](../.agents/skills/gb-cdc/SKILL.md) for setup and troubleshooting.

## Routines (Plugin: `agoodway/goodbase-plugin-routines`)

If `goodbase-plugin-routines` (`:goodbase_routines`) is installed and admitted via `:extra_plugins`:

- Place your flows (`use PgFlow.Flow`), actions (`use Jido.Action`), and agents (`use Jido.Agent`) in your app under `<Namespace>.Flows.*`, `.Actions.*`, and `.Agents.*`, and register your app and namespace in `config :goodbase_routines, GoodBase.Routines.Registry, apps: [...], namespaces: [...]`. Never edit `GoodBase.Routines.*`.
- An action receives `%{scope: scope}` as its context. Pass `scope` to context functions and guard writes with `Authorization.permission_transaction/3` (`routines:run` only gates invoking actions).
- Start flows from actions via `GoodBase.Routines.Runs.start_flow(flow, input, context)` passing the action's `context`, otherwise the run belongs to no account and cannot be read over MCP.
- In tests calling routine MCP tools, use `GoodBaseWeb.MCPCase` with `GoodBase.MCPEnv.put_mcp_server(GoodBase.Routines.MCP.Server)` and compile flows with `PgFlow.Worker.Bootstrap.prepare/2`.

## Webhooks

If `apps/goodbase_webhooks` is enabled (see [Webhooks](../docs/features/webhooks.md)):

- **Outbound**: declare event types in a `GoodBase.Webhooks.Source` module listed under `config :goodbase_webhooks, GoodBase.Webhooks, sources: [...]`, and call `GoodBase.Webhooks.emit/4` inside the transaction of the change it reports so a rollback sends nothing.
- **Inbound**: implement one `GoodBase.Webhooks.Inbound.Handler` module per integration listed under `config :goodbase_webhooks, GoodBase.Webhooks.Inbound, handlers: [...]`, keeping signature verification (`verify/3`), metadata extraction (`extract_metadata/2`), challenge handling (`handle_challenge/3`), and `handle_event/1` in that module. Handlers declare `scope: :installation | :account | :both` (default `:installation`); account-capable handlers must scope lookups and writes to `event.account_id`. Configure `config :goodbase_web, :webhook_receiver_plug, GoodBaseWeb.Webhooks.Inbound.Plug` and mount the inbound routes (`inbound_webhook_admin_routes()` / `inbound_webhook_api_routes()`, or `account_inbound_webhook_routes()` before `webhook_routes()` / `account_inbound_webhook_api_routes()`) with `GoodBase.Webhooks.Inbound.Permissions`.
- Never edit `GoodBase.Webhooks.*` or insert/update webhook rows directly; go through `GoodBase.Webhooks` or `GoodBase.Webhooks.Inbound`.
- Never log, render, or return signing secrets outside the create/reveal/rotate APIs.

## Support

If `apps/goodbase_support` is enabled (see [Support](../docs/features/support.md)):

- Use [Support hooks](../docs/features/support.md#support-hooks) for account chat and ticket events and responder instructions. Configure `GoodBase.Support.Responder` for a custom backend and `GoodBase.Support.ResponderContext` for extra tools and fallback instructions under `config :goodbase_support`.
- Permissions are `support:view`, `support:create`, and `support:manage`. Guard any custom support writes with `Authorization.permission_transaction/3` and refuse impersonated scopes.

## CRM (Plugin: `agoodway/goodbase-plugin-crm`)

Install `goodbase-plugin-crm` as a Mix dependency, admit it under `config :goodbase, :extra_plugins` in `app/config/user_app.exs` with `:feature_source` in `allowed_kinds` so its units show. If accounts already exist, add a migration in your app that grants `crm:view`, `crm:edit`, `crm:delete`, `crm:import` and `crm:export` to `"admin"` and `crm:view` and `crm:edit` to `"member"` with `GoodBase.Authorization.grant_to_template_roles/2`. Then run `mix ecto.migrate` followed by `mix run -e '{:ok, _} = GoodBase.Plugins.Host.sync()'` from `app/` on install and upgrade before starting import workers. The dashboard lives under `/dashboard/accounts/:slug/crm` and the authenticated API under `/api/v1/crm`.

**Upgrading from flat contacts is a breaking change.** Back up the database and coordinate the application and client upgrade before migrating. Migration `20261215140000` keeps contact IDs and opt-outs, moves names and property values into the vCard model, then drops the old columns. Restoring the old schema and data requires the backup. Migration `20261215140100` marks existing queued imports as CSV.

### Reading and writing contacts

Call `GoodBase.CRM` with the account scope. Use `get_contact/2` for a full card. `list_contacts/2` sorts by `formatted_name` and ID and preloads emails, phones, categories and organizations with their companies. Pass `preload: :all` to include every collection. Search covers formatted names, email addresses and organization names.

The API changed in place. Use `given_name`, `family_name` and `formatted_name` in place of `first_name`, `last_name` and `display_name`. A contact needs a name, nickname or email. If blank, the formatted name comes from the name parts, then nickname, then preferred email. Contact JSON includes all 13 arrays — `emails`, `phones`, `addresses`, `urls`, `organizations`, `titles`, `instant_messaging`, `relations`, `categories`, `languages`, `crypto_keys`, `notes` and `custom_properties`. It also includes the preferred `email` and category values as `tags`. Lowest `pref` (1–100) wins, then earliest insertion. Unranked entries come last.

For example, send this body to `POST /api/v1/crm/contacts/upsert`.

```json
{
  "given_name": "Ada",
  "emails": [
    {"address": "ada@example.org", "type": "work", "pref": 1},
    {"address": "ada@home.example"}
  ],
  "phones": [{"number": "+1 555 0100", "types": ["voice"]}],
  "tags": ["partner"]
}
```

- **Upsert** (`upsert_contact_by_email/2`) matches any address case-insensitively within the account. If addresses match several contacts, it returns `{:error, {:ambiguous_match, ids}}` (HTTP 409 with `errors.contact_ids`) without writing. An update overwrites supplied core fields and appends new properties. Matching properties keep their metadata. Notes and custom properties always append, so replaying them can create duplicates.
- **PATCH** (`update_contact/3`) keeps omitted collections, replaces supplied collections and clears a collection on `[]`. Include each retained row's `id` to update it in place. Unknown or repeated IDs return 422. The JSON shorthand fields `email`, `phone`, `company_id` and `tags` also supply collections. Use `POST /contacts/tags` under the API prefix for incremental tag changes.
- **Companies** have separate CRUD routes at `/api/v1/crm/companies`. Each contact can have several `organizations` with an optional account-local `company_id`. Create and upsert may attach an existing company by preferred email domain when no company is linked. Configured free-mail domains are excluded. Send `organizations: []` on create to suppress matching. Deleting a company clears links and retains organization names.
- **Notes** added via `POST /api/v1/crm/contacts/:id/notes` with `{"content":"Called today"}` record the current user or service account (`service_account_id`). Only that author may change the text. Notes sent inside a contact payload, and the `note` of the MCP upsert, record no author, and anyone with `crm:edit` may change those. Delete via `DELETE /api/v1/crm/contacts/:id/notes/:note_id`. The context functions are `add_note/3` and `delete_note/2`.
- **MCP** `crm.upsert_contact` accepts `email` or an `emails` array of strings, plus shorthand such as `phone`, `title` and `note`. Search and get return preferred-first email and phone strings. In the dashboard contact form, separate tags with commas and escape a literal comma with a backslash, as in `london\, uk, vip`.

### CSV and vCard transfers

`import_contacts/2` detects CSV and UTF-8 vCard 3.0/4.0. Each contact with email uses additive upsert. A contact without email is created each time. Company cards (`KIND:org`) match by domain, falling back to exact name when no domain is supplied. Each CSV row commits independently, including company changes. Failures use spreadsheet row numbers (header is row 1) or one-based card numbers. CSV uses semicolons for additional emails, phones and tags, and flattens notes into one cell. It accepts legacy name headers and `notes`.

Defaults under `config :goodbase_crm, :import` cap files at 10,000,000 bytes and 50,000 rows or cards. Above 1,000, PgFlow runs the import and `get_import/2` reads the result. Import requires `crm:import` and writes require `crm:edit`. Unsupported partial dates fail the card. Base64 photos and photo data URIs over 2,048 bytes produce per-card warnings and are dropped.

`export_contacts/2` streams CSV by default or vCard 4.0 with `format: :vcard`. Dashboard downloads require `crm:view` and `crm:export`. Under the dashboard CRM prefix use `/export.csv`, `/export.vcf`, `/contacts/:id/contact.vcf` or `/companies/:id/company.vcf`. For one API contact, `GET /api/v1/crm/contacts/:id/vcard` requires read scope and `crm:view`. Send `Accept: text/vcard` for the card. A CRM-only plug accepts this media type on that GET route. Other routes keep the shared JSON pipeline unchanged.

### Building on the CRM

Extend it from your own app with `GoodBase.Hooks`; never edit upstream or plugin sources. A provider module returns handlers from `handlers/0`, and you register it in `config/user_app.exs`:

```elixir
config :goodbase, GoodBase.Hooks, providers: [MyApp.Outreach]
```

Registrations are read at boot, so restart to change them. Hook keys, all account-scoped, with flat ID-map inputs:

- `crm.contact.panels`, `crm.company.panels` (`:contribute`): add a section to the contact or company page. Return `GoodBase.CRMWeb.Panels.panel_handler(__MODULE__, "id", kind: :contact)` (option `priority`, lower first) and implement `GoodBase.CRMWeb.Panel`: `panel(id)` returns `%{title: ..., component: LiveComponent}`. The component gets `@contact` or `@company` and `@current_scope`.
- `crm.contact.before_delete`, `crm.company.before_delete` (`:check`): return `{:error, reason}` to veto; callers see `{:error, {:vetoed, reason}}`.
- `crm.contact.merge` runs your action inside the merge transaction with `from_id` and `into_id`. Resolve your own duplicates here. The generic step then moves remaining external single-column foreign keys to the survivor. A unique conflict aborts with `{:merge_conflict, table}`. It skips the CRM schema's `crm_contacts`, `crm_companies` and 13 property tables. CRM moves those properties separately, drops duplicates against the survivor, preserves every note and custom property, and redirects `related_contact_id`. Either contact's opt-out carries over. Merge requires `crm:edit` and `crm:delete`.
- Events include `crm.contact.created`, `.updated`, `.merged`, `.deleted`, `.do_not_contact_changed`, and `crm.company.created`, `.updated`, `.deleted`. Delivery follows commit. The `fields` value on `crm.contact.updated` is a sorted comma-separated string of changed core columns and collection names, for example `emails,formatted_name`. Tag changes use `categories`. A merge emits an update for a changed survivor alongside `crm.contact.merged`. Company deletion emits `organizations` for each detached contact.

Foreign keys to CRM tables:

- Use `on_delete: :delete_all` for rows that only make sense with the contact, or `:nilify_all` for optional links. A key with the default `:nothing` makes delete fail with `{:error, :referenced}`.
- Vetoes do not run on account deletion, so use `:delete_all` or `:nilify_all` to keep your tables from blocking account deletion.

Worked example: an `outreach_touches` table (`contact_id` references `crm_contacts` with `on_delete: :delete_all`, plus a `status`). The provider shows the touches as a panel and vetoes delete while one is `scheduled`. It has no merge handler, so the generic repoint moves the touches. This mirrors `test/support/outreach_example.ex` in the CRM plugin, which `worked_example_test.exs` exercises:

```elixir
defmodule MyApp.Outreach do
  @behaviour GoodBase.Hooks.Provider
  @behaviour GoodBase.Hooks.Callback
  @behaviour GoodBase.CRMWeb.Panel

  alias GoodBase.CRMWeb.Panels
  alias GoodBase.Hooks.Handler
  alias GoodBase.Repo

  @impl GoodBase.Hooks.Provider
  def handlers do
    [
      Panels.panel_handler(__MODULE__, "outreach.touches", kind: :contact),
      %Handler{
        key: "crm.contact.before_delete",
        kind: :check,
        version: 1,
        id: "outreach.scheduled_touches",
        callback: __MODULE__
      }
    ]
  end

  @impl GoodBase.CRMWeb.Panel
  def panel("outreach.touches"),
    do: %{title: "Outreach", component: MyApp.Outreach.Touches}

  @impl GoodBase.Hooks.Callback
  def call(%{handler_id: "outreach.scheduled_touches"}, %{"contact_id" => contact_id}) do
    %{rows: [[scheduled]]} =
      Repo.query!(
        "SELECT count(*) FROM outreach_touches WHERE contact_id = $1 AND status = 'scheduled'",
        [Ecto.UUID.dump!(contact_id)]
      )

    if scheduled == 0, do: :ok, else: {:error, "#{scheduled} outreach touches are scheduled"}
  end
end

defmodule MyApp.Outreach.Touches do
  @moduledoc "The example panel body: how many touches the contact has."
  use Phoenix.LiveComponent

  alias GoodBase.Repo

  @impl true
  def render(assigns) do
    %{rows: [[count]]} =
      Repo.query!("SELECT count(*) FROM outreach_touches WHERE contact_id = $1", [
        Ecto.UUID.dump!(assigns.contact.id)
      ])

    assigns = assign(assigns, :count, count)

    ~H"""
    <p id="outreach-touch-count">{@count} outreach touches</p>
    """
  end
end
```

## PgRest (Plugin: `agoodway/goodbase-plugin-pgrest`)

`goodbase-plugin-pgrest` is off by default (`config :goodbase_pgrest, enabled: false`). Install it as a Mix dependency and admit it via `:extra_plugins` in `config/user_app.exs`.

- Enable it in `config/user_app.exs` and register `pgrest: {GoodBase.PgRestWeb.Plug, []}` under `config :goodbase_web, :pre_parser_plugs` (mounts on `/rest/v1` by default, never under `/api/v1`).
- Declare resources with `use GoodBase.PgRest.Resource, permissions: [...]` (enforces `account_scoped: true` on `account_id` and removes `account_id` from client-writable fields). Custom `changeset/3` callbacks must not cast or `validate_required` the account field. `context.user` is `nil` for a service account.
- Declare RPC functions with `use GoodBase.PgRest.Function, ..., scope: :read | :write, permission: "feature:action" | nil`. Introspected functions are denied unless listed in `config :goodbase_pgrest, :function_permissions`.
- Requests use a service account's API key or OAuth token, or a person's OAuth token with `X-Goodbase-Account: <slug>`. Admin keys are refused. Resources, functions and `:function_permissions` entries take `service_account: true | false`, with the same default as `access` rules.

## JSON API

`/api/v1` authenticates people with OAuth tokens, software with a service account's API keys or OAuth clients, and installation admins with admin API keys. It exposes an OpenAPI spec at `/api/v1/openapi` (Swagger UI at `/api/v1/docs`). See [JSON API](../docs/clients/json-api.md) for a worked example.

- Put your `/api/v1` routes in your own router (`use GoodBaseWeb.ApiRouter`, named by `config :goodbase_web, :api_router, MyAppWeb.ApiRouter`), never in `GoodBaseWeb.Router`.
- Write paths in full (`scope "/api/v1", MyAppWeb.Api`) and pipe every route through `:api_authenticated` (do **not** pipe through `:api`; upstream already runs `:api` before forwarding).
- Every API controller uses `use GoodBaseWeb.ApiAccess` and declares each action with `access :action, scope: :read | :write, permission: "feature:action" | nil` (or `superadmin: true` for installation-wide admin routes, `superadmin_login: true` to admit only a superadmin's own OAuth login for a named account, member or not, or `cross_account: true` to opt into `X-Goodbase-Account: <slug>`). The token needs `api:read` or `api:write` (write does not imply read), and the caller needs the permission. A service account may call an action with a permission unless you add `service_account: false`, and an action with `permission: nil` only if you add `service_account: true`. `access` is the first gate; still guard writes in context functions.
- The auth plug assigns `current_auth`, `current_scope`, `current_account`, `current_user` and `current_account_user`, plus one of `current_service_credential`, `current_oauth_token` or `current_admin_api_key`. `current_user` is `nil` for a service account. Scope every query to `current_account`.
- Declare each action with `operation` (`use OpenApiSpex.ControllerSpecs`), put response schemas in your app's schemas module, and test responses with `OpenApiSpex.TestAssertions.assert_schema/3`. Restart the dev server to see new routes in `/api/v1/openapi`, and run `just cli spec-app` (admin CLI) and `just export-client-contract <dir>` followed by `just spec-app <dir>` in the web checkout to refresh client specs.
- Return `{:error, :not_found | :forbidden | :unauthorized | changeset}` and set `action_fallback GoodBaseWeb.FallbackController`.
- Never store or log raw tokens. `GoodBase.ServiceAccounts.Credentials.create_api_key/3` and `GoodBase.Accounts.create_admin_key/2` return theirs once. Customize prefixes via `config :goodbase, GoodBase.ServiceAccounts.Credential, api_key_prefix:` (default `sk_sa_`) and `config :goodbase, GoodBase.Accounts.AdminApiKey, token_prefix:` (default `sk_adm_`).
- To let service accounts use your permissions, list them under `config :goodbase, GoodBase.ServiceAccounts`: `external_permissions:` for requests with an API key or OAuth token, `safe_permissions:` for internal executions. Setting `external_permissions:` replaces its default of `files:view`, `files:upload` and `files:delete`. See [Service accounts](../docs/auth/service-accounts.md).
- To check a bearer token in your own plug, call `GoodBase.Credentials.authenticate_bearer/2`. Answer 503 for `{:error, :unavailable}` and 401 for other errors.
- Configure allowed browser origins via `config :goodbase_web, :cors_origins` (`CORS_ORIGINS` in prod).

## Filtering lists

Use [LiveFilter](https://hexdocs.pm/livefilter) for every filterable list; never hand-build filter forms or parse filter params by hand. Your LiveViews need no extra asset setup — hooks and styles are already in the upstream bundles.

- Declare filters in a private `filter_config` (`LiveFilter.select/2`, `text/2`, `datetime/2`, etc.) with supported `operators` and a `default_operator` from that list (`text` defaults to `:ilike` otherwise).
- A removable `text` or `number` filter needs `mode: :command` to render an input; `always_on: true` filters are always shown.
- In `handle_params`, parse string-only query values with `LiveFilter.from_params/2`, then keep only filters whose operator is in `config.operators` (replacing invalid always-on filters with `LiveFilter.Filter.new(config)`) before calling `LiveFilter.init/3`.
- Render `<LiveFilter.bar filter={@livefilter} theme={:neutral} variant={:neutral} />`.
- Handle `{:livefilter, :updated, params}` in `handle_info` with `push_patch` to the same path so URLs remain shareable.
- Translate filters into plain options for your context function and keep queries in the context, never in the LiveView. Drop unparseable values without raising while keeping half-typed values visible in the bar.

## Saved views

For lists where members save named filter/column/sort presets, use `GoodBase.Views`. See [Saved views](../docs/core/platform-services.md#saved-views) for a worked example.

- Define a page type with `use GoodBase.Views.Page` and register it under `config :goodbase, GoodBase.Views, pages: [...]` (never re-list upstream's Members page). Never rename a page key once persisted.
- Use `filters/0` (with `GoodBase.Views.Param` matching LiveFilter params; `ilike` keeps `*` wildcards) as the allowlist for both URL params and saved views.
- When a filter references records, implement `validate_refs/2` (rejects cross-account records on save) and `resolve/2` (drops deleted records on load and reports them).
- In `mount`, attach `GoodBaseWeb.ViewsHook.attach/3` with the page type, list path, and column/filter labels; do not copy its handlers into your LiveView.
- In `handle_params`, call `ViewsHook.load/1` first, then build the list from `@saved_views.state` (feeding `filters` to `LiveFilter.from_params/2`). Call `load/1` again from `permissions_changed/1`.
- Render `<ViewsHook.bar>` above the filter bar and `<ViewsHook.dialogs>` once. Render columns with `:for` over `@saved_views.state.columns`, `sort={ViewsHook.sort(@saved_views, column)}`, and a private cell component. Return from dialogs to `ViewsHook.url/1`.
- `ViewsHook` handles and halts view events, `{:livefilter, :updated, _}`, and `{:views_changed, page}`; do not reuse those event names. Use `ViewsHook.patch/2` to update state from custom controls.

## Templates

User-editable Liquid (`Solid`) templates across `"email"`, `"sms"`, `"component"`, and custom kinds live in `GoodBase.Templates`, with superadmin overrides at `/admin/templates`. See [Templates](../docs/core/platform-services.md#templates-email-sms-components-and-custom-kinds) for worked examples.

- Never build an email body in Elixir. Register templates in a `GoodBase.Templates.Source` under `config :goodbase, GoodBase.Templates, sources: [...]` (and optional custom `GoodBase.Templates.Kind` modules under `kinds: [...]`). Never list upstream sources or kinds.
- Send emails with `GoodBase.EmailTemplates.deliver/3` (or `render/2` when adding headers/footers), render SMS/other kinds with `GoodBase.Templates.render/3` or `render_part/4`, and render `"component"` templates in HEEx via `<.template_block key="..." variables={%{...}} />`.
- Keys are `"<source key>:<name>"` and must never be renamed once persisted.
- Pass variables as a string-keyed data map. Declare every passed key (including `nil` keys) in the template's `sample` (defaults to `%{}` for static templates): save validation checks overrides strictly against `sample`.
- Liquid drops a block whose body is only whitespace, so `{% unless forloop.first %}` + a blank line prints nothing — put separators in a block containing text.
- An email HTML body is a fragment wrapped by the layout template: never put `<html>` or `<body>` in an email template. Append non-removable links (unsubscribe, settings) after the template with `EmailTemplates.append_footer/3`.
- For `:html` component templates that accept a caller slot, declare `meta: %{format: :html, supports_slot: true}` with `"content"` in `sample` so `<.template_block>` preserves `@inner_block` LiveView bindings.

## Cache

`GoodBase.Cache` is the shared cluster-coherent Nebulex cache.

- For cache-aside reads, use `GoodBase.Cache.read_through/3` (with a `:ttl`) so local misses do not broadcast peer invalidations.
- On writes, call `GoodBase.Cache.delete!/1` (or `put!/3`) so every node drops stale entries.
- Caching is bypassed in `config/test.exs` (`bypass_mode: true`) to keep `async: true` tests isolated. Tests that verify caching start a dynamic cache with `start_supervised!({GoodBase.Cache, name: ..., bypass_mode: false})` and run inside `GoodBase.Cache.with_dynamic_cache/2`.

## Feature flags

Flags live in `feature_flags`, managed at `/admin/feature-flags` and via admin MCP tools.

- Check flags with `GoodBase.FeatureFlags.enabled?(:name, target)` (accepts `Scope`, `Account`, `User`, or `nil`) or inspect reasons with `evaluate/2`. Pass the full `Scope` whenever available so user, account, group, and rollout rules all apply. Missing flags evaluate to `false`, so ship checks before creating flags.
- Add custom targeting groups by implementing `GoodBase.FeatureFlags.GroupSource` and listing modules under `config :goodbase, GoodBase.FeatureFlags, group_sources: [...]` in `config/user_app.exs`.
- Optionally declare a flag catalog (descriptions, owners, `sunset_on` dates) by implementing `GoodBase.FeatureFlags.Source` and listing modules under `config :goodbase, GoodBase.FeatureFlags, sources: [...]`.
- In tests, create flags with `GoodBase.FeatureFlags.create_flag/1` and configure overrides with `add_account/2`, `set_account_override/3`, `set_user_override/3`, `set_group_override/3`, or `set_rollout/3`.

## App settings

Installation-wide runtime settings live in `GoodBase.Settings`, editable by superadmins at `/admin/settings` without a deploy. See [App settings](../docs/core/platform-services.md#app-settings) for a worked example.

- Read settings with `GoodBase.Settings.get("source:name")` (ETS-backed, safe to call on every render). Resolution order: environment variable lock → superadmin override → app config → default.
- Add product settings in a `GoodBase.Settings.Source` listed under `config :goodbase, GoodBase.Settings, sources: [...]` (never list upstream sources). Each `GoodBase.Settings.Setting` has type `:boolean`, `:integer`, or `:string` (optional `options:` for `<select>`, `allow_blank: true` for empty strings). Keys are `"<source key>:<name>"` and must never be renamed.
- Keep secrets and boot-time values (database, ports, hosts) in environment variables, not `GoodBase.Settings`.
- Mutate settings only via `Settings.put/3` and `reset/2` (audited and broadcast across nodes). Use `on_change` for settings that must take effect immediately on every node.

## Encryption at rest

`GoodBase.Vault` encrypts secrets stored in the database. See [Encryption at rest (vault)](../docs/core/platform-services.md#encryption-at-rest-vault) for keys and rotation, and [Platform extensions](../docs/extensibility/platform.md#encryption-at-rest) for a worked example.

- Declare your namespaces in a `GoodBase.Vault.Source` module listed under `config :goodbase, GoodBase.Vault, sources: [...]` in `config/user_app.exs`. Name them `<your_app>.<name>`, such as `"my_app.api_tokens"`. The first segment must not be a Goodbase app name (`core`, `webhooks`, `goodbase` and so on), an `:extra_vault_sources` key, or the first segment of a plugin ID that declares namespaces, and an ID must never change once data is stored under it.
- Store secrets in `GoodBase.Vault.Encrypted.Binary` or `GoodBase.Vault.Encrypted.Map` fields (`:binary` columns) with `namespace:` and `redact: true`, and list them under the namespace's `reencrypt:` so rotation rewrites them. Call `GoodBase.Vault.encrypt/2` and `decrypt/2` directly only for values outside Ecto.
- Never log, render, or return plaintext secrets, and never put them in error messages or telemetry.
- Do not build your own Cloak vault or encryption helper; declare a namespace instead.
- Test with `use GoodBase.VaultCase, async: false`: `declare/1` registers namespaces, `put_vault_config/1` and `put_os_env/2` set keys, and `load_vault!/0` applies them.

## File storage

`GoodBase.Storage` provides managed local and S3-compatible cloud file storage (`local`, `s3`, `r2`, `tigris`, `custom`, `memory` in test) tracked in `stored_files`.

- Define typed uploaders with `use GoodBase.Storage.Uploader` and register them under `config :goodbase, GoodBase.Storage, uploaders: [...]` in `config/user_app.exs` (do not re-list upstream's `"general"` uploader). An uploader whose `permission/0` or `read_permission/0` is `nil` refuses service accounts unless it returns `true` from `service_account_upload?/0` or `service_account_read?/0`.
- Put storage credentials in environment variables (`STORAGE_ACCESS_KEY_ID` / `AWS_ACCESS_KEY_ID`, `STORAGE_SECRET_ACCESS_KEY` / `AWS_SECRET_ACCESS_KEY`, `STORAGE_R2_ACCOUNT_ID`); configure non-secret storage settings at `/admin/settings?section=storage`.
- Permissions are `files:view`, `files:upload`, `files:delete`, and `files:manage`. Guard writes with `Authorization.permission_transaction/3`.
- Wire LiveView uploads to `GoodBaseWeb.Components.Forms.upload/1` using `GoodBaseWeb.Storage.Upload` (`allow_storage_upload/4`, `consume_storage_uploads/4`, `cancel_storage_upload/4`, `present_file/3`).
- Opt into file MCP tools by including `GoodBase.Storage.MCP.FileTools` in your MCP server's `components:`.

## Distributed processes (Horde)

`GoodBase.Horde` provides the shared distributed registry and dynamic supervisor. See [Distributed processes (Horde)](../docs/core/distributed.md#distributed-processes-horde) for a worked example.

- Name distributed processes with `GoodBase.Horde.via({:domain_tag, id})` (prefix keys with a domain tag to avoid collisions) and look them up with `GoodBase.Horde.whereis/1` or `lookup/1`.
- Start workers with `GoodBase.Horde.start_child/1` or idempotent singletons/keyed workers with `GoodBase.Horde.ensure_started/2`.
- Restrict allowed worker modules with `config :goodbase, GoodBase.Horde, allowed_modules: [MyApp.Worker]` in `config/user_app.exs`, and restrict joining BEAM nodes with `CLUSTER_TRUSTED_SUFFIXES` (or `trusted_suffixes:`). Pass extra Horde options via `registry_options:` / `supervisor_options:`, or disable via `enabled: false`. Never edit `GoodBase.Horde.*`.
- Scaffold workers or singletons with `mix goodbase.gen.horde_worker MyApp.Worker --app my_app` (`--singleton`, `--durex`).

## Checkpointing GenServer state (Durex)

`GoodBase.Durex` configures [Durex](https://github.com/agoodway/durex) against PostgreSQL so user-app GenServers and Horde workers persist and recover state across crashes and node migrations. See [Checkpointing GenServer state (Durex)](../docs/core/distributed.md#checkpointing-genserver-state-durex) for a worked example.

- Pass `store: GoodBase.Durex.Store` in `use Durex` so workers inherit the configured backend (`config :goodbase, GoodBase.Durex, store: ...`) and `:enabled` switch (`DUREX_ENABLED`).
- Set `config :durex, :app_name, :my_app` in `config/user_app.exs` to namespace checkpoint keys. Place `use Durex` before any catch-all `handle_info/2` clause, and treat `:__durex__` as reserved in state maps.
- Pass `GoodBase.Durex.events()` to `GoodBase.DebugLog.register(capture: ...)` to capture Durex telemetry. In tests with spawned PostgreSQL-backed workers, use `GoodBase.DataCase, async: false` so workers share the SQL sandbox.

## Admin section

Superadmin screens live under `/admin`.

- Link into `/admin` using `Layouts.admin_home_path/0` (returns `nil` when empty), never a hardcoded admin path.
- Render admin LiveViews inside `<Layouts.admin flash={@flash} current_scope={@current_scope} title="..." active={:key}>`, with an optional `<:actions>` slot.
- Route user-app admin pages inside `admin_scope MyAppWeb.Admin do ... end` in your browser router (`use GoodBaseWeb.BrowserRouter`) so they inherit superadmin enforcement (404 for non-superadmins).
- Add admin nav items (top-level or inside an existing dropdown group) via config:

      config :goodbase_web, :admin_nav,
        billing: [label: "Billing", path: "/admin/billing"]

      # Or inside an existing dropdown group (deep-merged by key):
      config :goodbase_web, :admin_nav,
        system: [items: [inbound_webhooks: [label: "Inbound webhooks", path: "/admin/inbound-webhooks"]]]

  Use `key: false` to remove an item or group.
- Add custom configuration sections to `/admin/accounts/:id` via `config :goodbase_web, :admin_account_sections, billing: [label: "Billing", component: MyAppWeb.Admin.AccountBillingComponent]`. `component` is a `Phoenix.LiveComponent` module or `{Module, :function}` 1-arity component receiving `account` and `current_scope`. A LiveComponent may send `{:account_section_flash, :info | :error, message}` or `:account_updated` to `self()`. Use `key: false` to remove an entry.

## Authentication & `current_scope`

- Goodbase assigns `current_scope` (not `current_user`) on Plug connections and LiveView sockets.
- Always pass `current_scope` as the first argument to context functions and filter queries using `current_scope.user` (and `current_scope.account` for account-scoped data).
- In templates and LiveViews, **always use `@current_scope.user`** — never `@current_user`.
- Handle authentication at the router level using your app's `use GoodBaseWeb.BrowserRouter` (`account_scope` for account member pages, `admin_scope` for superadmin pages) rather than editing `GoodBaseWeb.Router`.
- Never duplicate `live_session` names in a router. If you hit `current_scope` errors, verify the route is inside the proper router scope and `live_session` and that `<Layouts.app>` receives `current_scope={@current_scope}`.


<!-- usage-rules-start -->

<!-- phoenix:elixir-start -->
## Elixir guidelines

- Elixir lists **do not support index based access via the access syntax**

  **Never do this (invalid)**:

      i = 0
      mylist = ["blue", "green"]
      mylist[i]

  Instead, **always** use `Enum.at`, pattern matching, or `List` for index based list access, ie:

      i = 0
      mylist = ["blue", "green"]
      Enum.at(mylist, i)

- Elixir variables are immutable, but can be rebound, so for block expressions like `if`, `case`, `cond`, etc
  you *must* bind the result of the expression to a variable if you want to use it and you CANNOT rebind the result inside the expression, ie:

      # INVALID: we are rebinding inside the `if` and the result never gets assigned
      if connected?(socket) do
        socket = assign(socket, :val, val)
      end

      # VALID: we rebind the result of the `if` to a new variable
      socket =
        if connected?(socket) do
          assign(socket, :val, val)
        end

- **Never** nest multiple modules in the same file as it can cause cyclic dependencies and compilation errors
- **Never** use map access syntax (`changeset[:field]`) on structs as they do not implement the Access behaviour by default. For regular structs, you **must** access the fields directly, such as `my_struct.field` or use higher level APIs that are available on the struct if they exist, `Ecto.Changeset.get_field/2` for changesets
- Elixir's standard library has everything necessary for date and time manipulation. Familiarize yourself with the common `Time`, `Date`, `DateTime`, and `Calendar` interfaces by accessing their documentation as necessary. **Never** install additional dependencies unless asked or for date/time parsing (which you can use the `date_time_parser` package)
- Don't use `String.to_atom/1` on user input (memory leak risk)
- Predicate function names should not start with `is_` and should end in a question mark. Names like `is_thing` should be reserved for guards
- Elixir's builtin OTP primitives like `DynamicSupervisor` and `Registry`, require names in the child spec, such as `{DynamicSupervisor, name: MyApp.MyDynamicSup}`, then you can use `DynamicSupervisor.start_child(MyApp.MyDynamicSup, child_spec)`
- Use `Task.async_stream(collection, callback, options)` for concurrent enumeration with back-pressure. The majority of times you will want to pass `timeout: :infinity` as option

## Mix guidelines

- Read the docs and options before using tasks (by using `mix help task_name`)
- To debug test failures, run tests in a specific file with `mix test test/my_test.exs` or run all previously failed tests with `mix test --failed`
- `mix deps.clean --all` is **almost never needed**. **Avoid** using it unless you have good reason

## Test guidelines

- **Always use `start_supervised!/1`** to start processes in tests as it guarantees cleanup between tests
- **Avoid** `Process.sleep/1` and `Process.alive?/1` in tests
  - Instead of sleeping to wait for a process to finish, **always** use `Process.monitor/1` and assert on the DOWN message:

      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}

   - Instead of sleeping to synchronize before the next call, **always** use `_ = :sys.get_state/1` to ensure the process has handled prior messages
<!-- phoenix:elixir-end -->

<!-- phoenix:phoenix-start -->
## Phoenix guidelines

- Remember Phoenix router `scope` blocks include an optional alias which is prefixed for all routes within the scope. **Always** be mindful of this when creating routes within a scope to avoid duplicate module prefixes.

- You **never** need to create your own `alias` for route definitions! The `scope` provides the alias, ie:

      scope "/admin", AppWeb.Admin do
        pipe_through :browser

        live "/users", UserLive, :index
      end

  the UserLive route would point to the `AppWeb.Admin.UserLive` module

- `Phoenix.View` no longer is needed or included with Phoenix, don't use it
<!-- phoenix:phoenix-end -->

<!-- phoenix:ecto-start -->
## Ecto Guidelines

- **Always** preload Ecto associations in queries when they'll be accessed in templates, ie a message that needs to reference the `message.user.email`
- Remember `import Ecto.Query` and other supporting modules when you write `seeds.exs`
- `Ecto.Schema` fields always use the `:string` type, even for `:text`, columns, ie: `field :name, :string`
- `Ecto.Changeset.validate_number/2` **DOES NOT SUPPORT the `:allow_nil` option**. By default, Ecto validations only run if a change for the given field exists and the change value is not nil, so such as option is never needed
- You **must** use `Ecto.Changeset.get_field(changeset, :field)` to access changeset fields
- Fields which are set programmatically, such as `user_id`, must not be listed in `cast` calls or similar for security purposes. Instead they must be explicitly set when creating the struct
- **Always** invoke `mix ecto.gen.migration migration_name_using_underscores --migrations-path apps/<your_app>/priv/repo/migrations` when generating migration files, so the correct timestamp, conventions and folder are applied
<!-- phoenix:ecto-end -->

<!-- phoenix:html-start -->
## Phoenix HTML guidelines

- Phoenix templates **always** use `~H` or .html.heex files (known as HEEx), **never** use `~E`
- **Always** use the imported `Phoenix.Component.form/1` and `Phoenix.Component.inputs_for/1` function to build forms. **Never** use `Phoenix.HTML.form_for` or `Phoenix.HTML.inputs_for` as they are outdated
- When building forms **always** use the already imported `Phoenix.Component.to_form/2` (`assign(socket, form: to_form(...))` and `<.form for={@form} id="msg-form">`), then access those forms in the template via `@form[:field]`
- **Always** add unique DOM IDs to key elements (like forms, buttons, etc) when writing templates, these IDs can later be used in tests (`<.form for={@form} id="product-form">`)
- For "app wide" template imports, you can import/alias into the `my_app_web.ex`'s `html_helpers` block, so they will be available to all LiveViews, LiveComponent's, and all modules that do `use MyAppWeb, :html` (replace "my_app" by the actual app name)

- Elixir supports `if/else` but **does NOT support `if/else if` or `if/elsif`**. **Never use `else if` or `elseif` in Elixir**, **always** use `cond` or `case` for multiple conditionals.

  **Never do this (invalid)**:

      <%= if condition do %>
        ...
      <% else if other_condition %>
        ...
      <% end %>

  Instead **always** do this:

      <%= cond do %>
        <% condition -> %>
          ...
        <% condition2 -> %>
          ...
        <% true -> %>
          ...
      <% end %>

- HEEx require special tag annotation if you want to insert literal curly's like `{` or `}`. If you want to show a textual code snippet on the page in a `<pre>` or `<code>` block you *must* annotate the parent tag with `phx-no-curly-interpolation`:

      <code phx-no-curly-interpolation>
        let obj = {key: "val"}
      </code>

  Within `phx-no-curly-interpolation` annotated tags, you can use `{` and `}` without escaping them, and dynamic Elixir expressions can still be used with `<%= ... %>` syntax

- HEEx class attrs support lists, but you must **always** use list `[...]` syntax. You can use the class list syntax to conditionally add classes, **always do this for multiple class values**:

      <a class={[
        "px-2 text-white",
        @some_flag && "py-5",
        if(@other_condition, do: "border-red-500", else: "border-blue-100"),
        ...
      ]}>Text</a>

  and **always** wrap `if`'s inside `{...}` expressions with parens, like done above (`if(@other_condition, do: "...", else: "...")`)

  and **never** do this, since it's invalid (note the missing `[` and `]`):

      <a class={
        "px-2 text-white",
        @some_flag && "py-5"
      }> ...
      => Raises compile syntax error on invalid HEEx attr syntax

- **Never** use `<% Enum.each %>` or non-for comprehensions for generating template content, instead **always** use `<%= for item <- @collection do %>`
- HEEx HTML comments use `<%!-- comment --%>`. **Always** use the HEEx HTML comment syntax for template comments (`<%!-- comment --%>`)
- HEEx allows interpolation via `{...}` and `<%= ... %>`, but the `<%= %>` **only** works within tag bodies. **Always** use the `{...}` syntax for interpolation within tag attributes, and for interpolation of values within tag bodies. **Always** interpolate block constructs (if, cond, case, for) within tag bodies using `<%= ... %>`.

  **Always** do this:

      <div id={@id}>
        {@my_assign}
        <%= if @some_block_condition do %>
          {@another_assign}
        <% end %>
      </div>

  and **Never** do this – the program will terminate with a syntax error:

      <%!-- THIS IS INVALID NEVER EVER DO THIS --%>
      <div id="<%= @invalid_interpolation %>">
        {if @invalid_block_construct do}
        {end}
      </div>
<!-- phoenix:html-end -->

<!-- phoenix:liveview-start -->
## Phoenix LiveView guidelines

- **Never** use the deprecated `live_redirect` and `live_patch` functions, instead **always** use the `<.link navigate={href}>` and  `<.link patch={href}>` in templates, and `push_navigate` and `push_patch` functions LiveViews
- **Avoid LiveComponent's** unless you have a strong, specific need for them
- LiveViews should be named like `AppWeb.WeatherLive`, with a `Live` suffix. When you go to add LiveView routes to the router, the default `:browser` scope is **already aliased** with the `AppWeb` module, so you can just do `live "/weather", WeatherLive`

### LiveView streams

- **Always** use LiveView streams for collections for assigning regular lists to avoid memory ballooning and runtime termination with the following operations:
  - basic append of N items - `stream(socket, :messages, [new_msg])`
  - resetting stream with new items - `stream(socket, :messages, [new_msg], reset: true)` (e.g. for filtering items)
  - prepend to stream - `stream(socket, :messages, [new_msg], at: -1)`
  - deleting items - `stream_delete(socket, :messages, msg)`

- When using the `stream/3` interfaces in the LiveView, the LiveView template must 1) always set `phx-update="stream"` on the parent element, with a DOM id on the parent element like `id="messages"` and 2) consume the `@streams.stream_name` collection and use the id as the DOM id for each child. For a call like `stream(socket, :messages, [new_msg])` in the LiveView, the template would be:

      <div id="messages" phx-update="stream">
        <div :for={{id, msg} <- @streams.messages} id={id}>
          {msg.text}
        </div>
      </div>

- LiveView streams are *not* enumerable, so you cannot use `Enum.filter/2` or `Enum.reject/2` on them. Instead, if you want to filter, prune, or refresh a list of items on the UI, you **must refetch the data and re-stream the entire stream collection, passing reset: true**:

      def handle_event("filter", %{"filter" => filter}, socket) do
        # re-fetch the messages based on the filter
        messages = list_messages(filter)

        {:noreply,
         socket
         |> assign(:messages_empty?, messages == [])
         # reset the stream with the new messages
         |> stream(:messages, messages, reset: true)}
      end

- LiveView streams *do not support counting or empty states*. If you need to display a count, you must track it using a separate assign. For empty states, you can use Tailwind classes:

      <div id="tasks" phx-update="stream">
        <div class="hidden only:block">No tasks yet</div>
        <div :for={{id, task} <- @streams.tasks} id={id}>
          {task.name}
        </div>
      </div>

  The above only works if the empty state is the only HTML block alongside the stream for-comprehension.

- When updating an assign that should change content inside any streamed item(s), you MUST re-stream the items
  along with the updated assign:

      def handle_event("edit_message", %{"message_id" => message_id}, socket) do
        message = Chat.get_message!(message_id)
        edit_form = to_form(Chat.change_message(message, %{content: message.content}))

        # re-insert message so @editing_message_id toggle logic takes effect for that stream item
        {:noreply,
         socket
         |> stream_insert(:messages, message)
         |> assign(:editing_message_id, String.to_integer(message_id))
         |> assign(:edit_form, edit_form)}
      end

  And in the template:

      <div id="messages" phx-update="stream">
        <div :for={{id, message} <- @streams.messages} id={id} class="flex group">
          {message.username}
          <%= if @editing_message_id == message.id do %>
            <%!-- Edit mode --%>
            <.form for={@edit_form} id="edit-form-#{message.id}" phx-submit="save_edit">
              ...
            </.form>
          <% end %>
        </div>
      </div>

- **Never** use the deprecated `phx-update="append"` or `phx-update="prepend"` for collections

### LiveView JavaScript interop

- Remember anytime you use `phx-hook="MyHook"` and that JS hook manages its own DOM, you **must** also set the `phx-update="ignore"` attribute
- **Always** provide an unique DOM id alongside `phx-hook` otherwise a compiler error will be raised

LiveView hooks come in two flavors, 1) colocated js hooks for "inline" scripts defined inside HEEx,
and 2) external `phx-hook` annotations where JavaScript object literals are defined and passed to the `LiveSocket` constructor.

#### Inline colocated js hooks

**Never** write raw embedded `<script>` tags in heex as they are incompatible with LiveView.
Instead, **always use a colocated js hook script tag (`:type={Phoenix.LiveView.ColocatedHook}`)
when writing scripts inside the template**:

    <input type="text" name="user[phone_number]" id="user-phone-number" phx-hook=".PhoneNumber" />
    <script :type={Phoenix.LiveView.ColocatedHook} name=".PhoneNumber">
      export default {
        mounted() {
          this.el.addEventListener("input", e => {
            let match = this.el.value.replace(/\D/g, "").match(/^(\d{3})(\d{3})(\d{4})$/)
            if(match) {
              this.el.value = `${match[1]}-${match[2]}-${match[3]}`
            }
          })
        }
      }
    </script>

- colocated hooks are automatically integrated into the app.js bundle
- colocated hooks names **MUST ALWAYS** start with a `.` prefix, i.e. `.PhoneNumber`

#### External phx-hook

External JS hooks (`<div id="myhook" phx-hook="MyHook">`) must be placed in `assets/js/` and passed to the
LiveSocket constructor:

    const MyHook = {
      mounted() { ... }
    }
    let liveSocket = new LiveSocket("/live", Socket, {
      hooks: { MyHook }
    });

#### Pushing events between client and server

Use LiveView's `push_event/3` when you need to push events/data to the client for a phx-hook to handle.
**Always** return or rebind the socket on `push_event/3` when pushing events:

    # re-bind socket so we maintain event state to be pushed
    socket = push_event(socket, "my_event", %{...})

    # or return the modified socket directly:
    def handle_event("some_event", _, socket) do
      {:noreply, push_event(socket, "my_event", %{...})}
    end

Pushed events can then be picked up in a JS hook with `this.handleEvent`:

    mounted() {
      this.handleEvent("my_event", data => console.log("from server:", data));
    }

Clients can also push an event to the server and receive a reply with `this.pushEvent`:

    mounted() {
      this.el.addEventListener("click", e => {
        this.pushEvent("my_event", { one: 1 }, reply => console.log("got reply from server:", reply));
      })
    }

Where the server handled it via:

    def handle_event("my_event", %{"one" => 1}, socket) do
      {:reply, %{two: 2}, socket}
    end

### LiveView tests

- `Phoenix.LiveViewTest` module and `LazyHTML` (included) for making your assertions
- Form tests are driven by `Phoenix.LiveViewTest`'s `render_submit/2` and `render_change/2` functions
- Come up with a step-by-step test plan that splits major test cases into small, isolated files. You may start with simpler tests that verify content exists, gradually add interaction tests
- **Always reference the key element IDs you added in the LiveView templates in your tests** for `Phoenix.LiveViewTest` functions like `element/2`, `has_element/2`, selectors, etc
- **Never** tests again raw HTML, **always** use `element/2`, `has_element/2`, and similar: `assert has_element?(view, "#my-form")`
- Instead of relying on testing text content, which can change, favor testing for the presence of key elements
- Focus on testing outcomes rather than implementation details
- Be aware that `Phoenix.Component` functions like `<.form>` might produce different HTML than expected. Test against the output HTML structure, not your mental model of what you expect it to be
- When facing test failures with element selectors, add debug statements to print the actual HTML, but use `LazyHTML` selectors to limit the output, ie:

      html = render(view)
      document = LazyHTML.from_fragment(html)
      matches = LazyHTML.filter(document, "your-complex-selector")
      IO.inspect(matches, label: "Matches")

### Form handling

#### Creating a form from params

If you want to create a form based on `handle_event` params:

    def handle_event("submitted", params, socket) do
      {:noreply, assign(socket, form: to_form(params))}
    end

When you pass a map to `to_form/1`, it assumes said map contains the form params, which are expected to have string keys.

You can also specify a name to nest the params:

    def handle_event("submitted", %{"user" => user_params}, socket) do
      {:noreply, assign(socket, form: to_form(user_params, as: :user))}
    end

#### Creating a form from changesets

When using changesets, the underlying data, form params, and errors are retrieved from it. The `:as` option is automatically computed too. E.g. if you have a user schema:

    defmodule MyApp.Users.User do
      use Ecto.Schema
      ...
    end

And then you create a changeset that you pass to `to_form`:

    %MyApp.Users.User{}
    |> Ecto.Changeset.change()
    |> to_form()

Once the form is submitted, the params will be available under `%{"user" => user_params}`.

In the template, the form form assign can be passed to the `<.form>` function component:

    <.form for={@form} id="todo-form" phx-change="validate" phx-submit="save">
      <.input field={@form[:field]} type="text" />
    </.form>

Always give the form an explicit, unique DOM ID, like `id="todo-form"`.

#### Avoiding form errors

**Always** use a form assigned via `to_form/2` in the LiveView, and the `<.input>` component in the template. In the template **always access forms this**:

    <%!-- ALWAYS do this (valid) --%>
    <.form for={@form} id="my-form">
      <.input field={@form[:field]} type="text" />
    </.form>

And **never** do this:

    <%!-- NEVER do this (invalid) --%>
    <.form for={@changeset} id="my-form">
      <.input field={@changeset[:field]} type="text" />
    </.form>

- You are FORBIDDEN from accessing the changeset in the template as it will cause errors
- **Never** use `<.form let={f} ...>` in the template, instead **always use `<.form for={@form} ...>`**, then drive all form references from the form assign as in `@form[:field]`. The UI should **always** be driven by a `to_form/2` assigned in the LiveView module that is derived from a changeset
<!-- phoenix:liveview-end -->

<!-- usage-rules-end -->
