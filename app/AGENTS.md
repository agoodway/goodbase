This is a web application written using the Phoenix web framework.

## Project guidelines

- Use `mix precommit` alias when you are done with all changes and fix any pending issues
- Use the already included and available `:req` (`Req`) library for HTTP requests, **avoid** `:httpoison`, `:tesla`, and `:httpc`. Req is included by default and is the preferred HTTP client for Phoenix apps

### Phoenix v1.8 guidelines

- **Always** begin your LiveView templates with `<Layouts.app flash={@flash} ...>` which wraps all inner content
- The `MyAppWeb.Layouts` module is aliased in the `my_app_web.ex` file, so you can use it without needing to alias it again
- Anytime you run into errors with no `current_scope` assign:
  - You failed to follow the Authenticated Routes guidelines, or you failed to pass `current_scope` to `<Layouts.app>`
  - **Always** fix the `current_scope` error by moving your routes to the proper `live_session` and ensure you pass `current_scope` as needed
- Phoenix v1.8 moved the `<.flash_group>` component to the `Layouts` module. You are **forbidden** from calling `<.flash_group>` outside of the `layouts.ex` module
- Out of the box, `core_components.ex` defines an `<.icon name="hero-x-mark" class="w-5 h-5"/>` component for hero icons. **Always** use the `<.icon>` component for icons, **never** use `Heroicons` modules or similar
- **Always** use the imported `<.input>` component for form inputs from `GoodBaseWeb.Components.Forms` when available. `<.input>` is imported and using it will save steps and prevent errors
- If you override the default input classes (`<.input class="myclass px-2 py-1 rounded-lg">)`) class with your own values, no default classes are inherited, so your
custom classes must fully style the input

### JS and CSS guidelines

- **Use Tailwind CSS classes and custom CSS rules** to create polished, responsive, and visually stunning interfaces.
- Tailwindcss v4 **no longer needs a tailwind.config.js** and uses a new import syntax in `app.css`:

      @import "tailwindcss" source(none);
      @source "../css";
      @source "../js";
      @source "../../lib/my_app_web";

- **Always use and maintain this import syntax** in the app.css file for projects generated with `phx.new`
- **Never** use `@apply` when writing raw css
- Build controls from the shared components in [../DESIGN.md](../DESIGN.md), not daisyUI component classes. daisyUI supplies only the theme tokens
- Out of the box **only the app.js and app.css bundles are supported**
  - You cannot reference an external vendor'd script `src` or link `href` in the layouts
  - You must import the vendor deps into app.js and app.css to use them
  - **Never write inline <script>custom js</script> tags within templates**

### UI/UX & design guidelines

- Follow [../DESIGN.md](../DESIGN.md): theme tokens, one accent, sentence-case labels, visible focus, and AA contrast. Its design system governs any general design guidance or skill.
- Before writing markup, check the shared components DESIGN.md lists. Shared modules are drawn around UI patterns (`GoodBaseWeb.Components.Actions`, `Forms`, `Dialogs`, `Data`, `Status`, `Page`), not features. Place a repeated control by DESIGN.md's "Where a component goes": the page, then a pattern module, and a feature module only for UI truly specific to a feature. A feature that needs a difference adds a variant to the pattern.
- A page passes `class` to a component for layout only (width, margin).
- Use `<.button>` for buttons, `<.input>` for form fields, `<.table>` for tables, `<.editor_dialog>` and `<.confirm_dialog>` for modals, `<.notice>` for messages that stay, and `<.icon>` for icons.
- `apps/goodbase_web/test/goodbase_web/design/` holds a contrast test and a visual-system guard. Both must pass.


## Brand and a user app's hooks

- The product's name, mark and logo come from `config :goodbase_web, :brand, name: "Acme", mark: "AC", logo: "/images/logo.svg"` (`GoodBaseWeb.Brand`). Never write the product name into a template; call `GoodBaseWeb.Brand.name()` or render `<Layouts.brand_mark />`.
- A user app's LiveView hooks go in `apps/goodbase_web/assets/js/user_app.js`, which upstream ships empty and never edits. For colocated hooks it exports `{hooks}` from `"phoenix-colocated/<its otp app>"`; `app.js` adds them after upstream's.
- A user app adds items to the dashboard's account menu, between Admin and Log out, with `config :goodbase_web, :user_menu, billing: [label: "Billing", icon: "hero-credit-card-mini", path: "/dashboard/accounts/:account_slug/billing", permission: "billing:view"]`. Items take the sidebar's options. Notifications and Settings are its defaults; `key: false` removes one. Tailwind scans `config/`, so a `hero-*` icon named only in config still gets its class.
- A user app adds widgets to the dashboard top bar, left of the notification bell, with `config :goodbase_web, :dashboard_top_bar, plan_badge: {MyAppWeb.TopBar, :plan_badge}`. Each is a function component that gets `current_scope` and `current_account` (nil outside an account). `GoodBaseWeb.Layouts.top_bar_widgets/1` documents it.
- A user app's styles go in `apps/goodbase_web/assets/css/user_app.css`, likewise shipped empty. For colocated CSS it does `@import "phoenix-colocated/<its otp app>/colocated.css";`. Its rules are unlayered, so they win over upstream's `@layer components` rules. Never write `*/` in a comment there, as in a glob path: it ends the comment and breaks the build.

## Telemetry and the debug log

Code reports what it did by emitting `:telemetry` events. The debug log (`GoodBase.DebugLog`, screen at `/admin/debug-log` for superadmins) stores the events an app registers; producers only emit.

When emitting an event:

- Name it `[:app, :context, :thing, :start | :stop | :exception]`.
- Put `account_id` in the metadata when it is known.
- Keep metadata free of secrets. Generic capture redacts by key name, as a net.
- In a background job, set `Logger.metadata(request_id: id)` or put `:correlation_id` in the metadata, so the job's entries share an id. Requests and LiveViews get one already.

A user app plugs in from its own `Application.start/2`, before its supervisor starts:

    GoodBase.DebugLog.register(
      handlers: [MyApp.DebugLog.StripeHandler],
      capture: [[:my_app, :mailer, :send, :stop]],
      redact_keys: ["ssn"]
    )

    GoodBaseWeb.Telemetry.register_metrics(MyApp.Metrics)

- `capture:` stores an event as it is. Write a `GoodBase.DebugLog.Handler` module when an entry deserves a chosen shape.
- `MyApp.Metrics` exports `metrics/0`. To ship metrics, the user app starts its own reporter with `metrics: GoodBaseWeb.Telemetry.metrics()`.
- A user app's own web module adds `on_mount GoodBaseWeb.CorrelationHook` to its `live_view` definition.

## Error tracking

`apps/goodbase_issues` (optional, upstream) captures unhandled Phoenix, LiveView, PgFlow and OTP crashes plus browser JS errors (`POST /gi/errors/report`), groups them locally in `issues_errors` / `issues_occurrences` (superadmin screen at `/admin/errors`), and forwards the same normalized payload to GoodIssues Cloud via `goodissues_ex` when `GOODISSUES_API_URL`, `GOODISSUES_API_KEY` and `GOODISSUES_PROJECT_ID` are set.

- Report caught exceptions manually with `GoodBase.Issues.report/3` or `GoodBase.Issues.report_message/2`.
- Keep secrets out of context; `:phoenix, :filter_parameters` and `:goodbase_issues, :filter_parameters` redact matching keys automatically.
- Optional cloud monitors (`SystemMonitor`, `NetworkScanner`, `HeartbeatMonitor`), OpenTelemetry auto-instrumentation (`Otel`, defaulting `ecto_repo_prefix: [:goodbase, :repo]` and populating `trace_id` automatically), `CloudIPBlocker` (reusing `GoodBaseWeb.ClientIP`), and `HealthRouter` are all off by default and configured under `:goodbase_issues`.
- `apps/goodbase` and `apps/goodbase_web` never reference `GoodBase.Issues`; `goodbase_web` exposes generic `:extra_browser_routers`, `:pre_parser_plugs` and `:root_head` hooks instead.

## Audit log

`GoodBase.Audit` wraps the `goodaudit_ex` client. The README's "Audit log" section has a worked example.

- Record a security- or business-relevant write with `GoodBase.Audit.log(scope, "thing.verbed", {"thing", id}, metadata: %{...})` inside the transaction of the change, after the permission check passed. Never call `GoodauditEx.create_audit_log` directly for an event: it bypasses the queue and the retries.
- Name actions `"<resource>.<past-tense verb>"` in lowercase. Store `metadata` with string keys, and keep tokens, passwords and other secrets out.
- `log/4` returns `:ok` and does nothing when `GOODAUDIT_API_KEY` or `GOODAUDIT_URL` is unset, as in test. A test that asserts entries sets `config :goodbase, GoodBase.Audit` itself, runs with `async: false`, and reads the `audit_deliver` runs in `pgflow.runs`; `apps/goodbase/test/goodbase/audit_test.exs` is the reference.
- A user app's own web module adds `on_mount GoodBaseWeb.AuditRequestInfo` to its `live_view` definition, so its LiveViews' entries carry the client IP and user agent.

## Rate limiting

`GoodBase.RateLimit` wraps Hammer with an ETS store synced across nodes over `GoodBase.PubSub`. The README's "Rate limiting" section has a worked example.

- Use `GoodBaseWeb.Plugs.RateLimit` on HTTP routes and `GoodBase.RateLimit.check/3` or `check_all/2` in LiveViews and contexts. Keep keys as strings so swapping to a Redis backend works without changing callers.
- Upstream settings (`rate_limit:enabled`, plus `<bucket>_limit` and `<bucket>_window_seconds` for `:login_ip`, `:login_email`, `:magic_link_ip`, `:magic_link_email`, `:registration_ip`, `:registration_email`, `:api`, `:oauth_token`, `:mcp`) live in `GoodBase.Settings` (`GoodBase.Settings.Sources.RateLimit`), so superadmins can tune or disable them (`limit: 0`) at `/admin/settings`. Defaults can also be set under `config :goodbase, GoodBase.RateLimit, buckets: [...]`, and `RATE_LIMIT_ENABLED` locks `rate_limit:enabled`. OAuth DCR keeps its Postgres-backed limiter in `GoodBase.Oauth.RateLimit`.
- Denials emit `[:goodbase, :rate_limit, :denied]` telemetry (with `bucket` and optional `account_id`; never raw IPs or emails) and set `retry-after` via `GoodBase.RateLimit.retry_after_seconds/1`.
- Rate limiting is `enabled: false` in `config/test.exs` so `async: true` tests do not share ETS state. Tests that exercise rate limits run with `async: false`, enable it in `setup`, and call `GoodBase.RateLimit.reset/0`.

## Account-scoped routes

An account is named in URLs by its slug, never its id.

- A user app puts account pages in its own browser router (`use GoodBaseWeb.BrowserRouter`, named by `config :goodbase_web, :browser_router, MyAppWeb.Router`), inside `account_scope MyAppWeb do ... end`. It mounts them under `/dashboard/accounts/:account_slug` in the dashboard layout, loads `@current_account` for a member and sends anyone else to `/dashboard`. Never add user routes to `GoodBaseWeb.Router`; it sends every `/dashboard` and `/admin` request it does not match to that router, and nothing else, so `~p` still checks other paths. `UserAppWeb.Router` in `apps/goodbase_web/test/support/user_app_web/` is the reference.
- A user app replaces the account home page (`GoodBaseWeb.DashboardLive`, at `/dashboard/accounts/:account_slug`) with `config :goodbase_web, :dashboard_home, MyAppWeb.HomeLive` in `config/user_app.exs`. It is read at compile time, so set it there, not in `runtime.exs`. The LiveView joins upstream's account `live_session`: it gets `@current_scope` and `@current_account`, and assigns `active_nav: :dashboard` and `page_title` itself.
- Add the page's sidebar item with `config :goodbase_web, :dashboard_nav, account: [items: [widgets: [label: "Widgets", icon: "hero-cube", path: "/dashboard/accounts/:account_slug/widgets", permission: "widgets:view"]]]` and assign `active_nav: :widgets` in the LiveView. Config merges by key; `key: false` removes an item or section. `GoodBaseWeb.Layouts.sidebar_content/1` documents the item options.
- Build links with `account.slug`: `~p"/dashboard/accounts/#{@current_account.slug}/things"`.
- Look an account up from a URL with `GoodBase.AccountContext.get_account_for_user_by_slug/2`. Ids stay for foreign keys, the session and internal lookups.
- A slug is lowercase letters and digits joined by single hyphens, unique, and derived from the name when not given.

## Account members and roles

A membership (`AccountUser`) holds roles, and roles grant permissions. Every account is seeded with Owner, Admin and Member; Owner is locked and holds the whole catalog. The catalog is the upstream features (Members, Roles) in code, followed by the additional feature modules listed under `config :goodbase, GoodBase.Authorization, features: [...]`. A user app lists only its own modules there; listing an upstream one raises.

- Gate a page with `on_mount {GoodBaseWeb.UserAuth, {:require_permission, "billing:view"}}`, after `:load_account_context`. Gate a control with `GoodBase.Authorization.can?(@current_scope, name)`, which reads the loaded scope and is for display only.
- Guard every write with `Authorization.permission_transaction/3`, or `change_permissions/3` for role, assignment and ownership changes. Both re-check the permission from the database. Hiding a button does not stop a forged event.
- Failures are `{:error, :unauthorized}`. A permission name outside the catalog raises `ArgumentError`.
- A new permission reaches Owner automatically. Existing Admin and Member roles get it only through `Authorization.grant_to_template_roles/2` in a data migration.
- Do not gate on the old `AccountUser.admin?/1` and `owner?/1`; they no longer exist.
- `GoodBaseWeb.AccountUsersLive` (`/dashboard/accounts/:account_slug/users`) and `GoodBaseWeb.AccountRolesLive` (`/dashboard/accounts/:account_slug/roles`) are the reference pages. A LiveView may export `permissions_changed(socket)` to reload data when roles change.
- The README's "Roles and permissions" section has a worked example.

## Notifications

Kinds come from sources: the upstream Members source in code, followed by the user app's `GoodBase.Notifications.Source` modules listed under `config :goodbase, GoodBase.Notifications, sources: [...]`. Each kind has defaults for two channels, `in_app` (`:immediate | :off`) and `email` (`:immediate | :digest | :off`); members override them per account on `GoodBaseWeb.NotificationSettingsLive`. The README's "Notifications" section has a worked example.

- Send with `GoodBase.Notifications.notify/4` inside the transaction of the change it reports. Pass candidate user ids; it drops the actor, non-members, users without the kind's `permission` and users with both channels off. Never insert `notifications` rows yourself.
- Kind names are `"<source key>:<name>"` in lowercase. A kind's `permission` must be in the permission catalog. The catalog is checked at start and raises `ArgumentError`; listing the Members source raises too.
- `render/2` runs on every read with the reader's scope. Keep it cheap, re-check access there (return `path: nil`), and never raise on old `params`. Store `params` with string keys.
- Do not send a product email and an immediate notification email for the same event: default that kind's email to `:off`, as `members:added` does.
- `:digest` notifications go out in each member's digest (`GoodBase.Notifications.Digest`, run by `DigestJob` and `SendDigestJob`), on the schedule they set per account. A digest re-checks the kind's permission at send time, so `render/2` still runs with the reader's current scope.
- Keep `config :elixir, :time_zone_database` set to `Tz.TimeZoneDatabase` or another full database: digest schedules are local times.
- Email links come from the `GoodBase.Notifications.Links` behaviour (`GoodBaseWeb.NotificationLinks`). Unsubscribe links are signed tokens; their GET only asks, their POST turns the kind's email off.
- `GoodBaseWeb.NotificationBell` (the header bell, kept live by `GoodBaseWeb.NotificationHook`), `GoodBaseWeb.NotificationsLive` and `NotificationSettingsLive` are the reference UI. Render a notification with `GoodBaseWeb.Components.Notifications.notification_item/1`.
- Tests: `GoodBase.NotificationsFixtures` (`apps/goodbase/test/support/fixtures/notifications_fixtures.ex`) has `notification_fixture/3` and a `fixture:` source that both test helpers install.

## Impersonation

A browser session can act as another user (`GoodBase.Accounts.Impersonation`): a member with `members:impersonate` inside one account, or a superadmin across the installation. While it does, `scope.user` (and `scope.account_user`) are the target's and `scope.impersonator` names the real person. The README's "Impersonation" section has the details.

- Act as the target by default: read `scope.user` as you always do. Read `Scope.real_user/1` only where a record must name the person at the keyboard. `GoodBase.Audit.log/4` already does: pass it the scope.
- Refuse with `Scope.impersonating?/1` anything that would outlive the impersonation as the target: credentials, keys, grants to outside clients. Put the refusal where the action happens, not only on the button.
- Guard writes with `permission_transaction/3` as usual: it refuses a scope whose impersonation ended or expired.
- Never store anything about an impersonation in the session. The session finds it through its login token, so a copied cookie can't bring one back.
- Start and stop only through `GoodBaseWeb.ImpersonationController`. Both are recorded in the audit log (`impersonation.started`, `impersonation.ended`) and emit `[:goodbase, :impersonation, :start | :stop]` telemetry.

## MCP tools

An MCP endpoint serves each account at `/accounts/:account_slug/mcp`. The upstream apps own the OAuth server, the endpoint and one tool, `whoami`. Your tools are yours. The README's "OAuth and MCP" section has a worked example.

- Tools live in a user-app module that does `use GoodBase.MCP.Tools` (scaffold with `mix goodbase.gen.mcp_tool`). Register components with `config :goodbase, GoodBase.MCP, components: [...]`, with keyword-merged `config :goodbase, :extra_mcp_components, ...` for optional apps (such as routines or webhooks), or inside a user-app server module (`use GoodBase.MCP.Server, components: [...]`) named by `config :goodbase, GoodBase.MCP, server: MyApp.MCP.Server`. Never edit `GoodBase.MCP.DefaultServer` or anything under `GoodBase.MCP.*` or `GoodBaseWeb.MCP.*`.
- Optional upstream apps register permissions, notifications, email templates, settings, routers, and MCP components through keyword-merged `:extra_*` keys (`:extra_permission_features`, `:extra_notification_sources`, `:extra_email_template_sources`, `:extra_settings_sources`, `:extra_browser_routers`, `:extra_mcp_components`), so a user app's own `features:` or `sources:` in `config/user_app.exs` never clobbers them and any optional app entry can be disabled with `key: false`.
- Scaffold a new user app (plus `config/user_app.exs`) from `app/` with `mix goodbase.gen.app <name>` (`--mcp`, `--with-routines`). Releases (`mix release goodbase`), `app/Dockerfile`, `app/fly.toml`, `PHX_SERVER=true`, and `MAILER_ADAPTER=disabled` are wired out of the box.
- Every tool needs an `access "tool_name", scope: :read | :write, permission: "feature:name" | nil` line (or `scope: :read | :write, superadmin: true` for admin MCP tools). Use `permission: nil` only for a tool any connected member may call. The values must be literals, unknown options fail at compile time, and a second rule for one tool fails at compile time. Add `import_deps: [:goodbase]` to the user app's `.formatter.exs` so `mix format` leaves `access` without parentheses.
- An optional superadmin MCP endpoint lives at `/admin/mcp` (no account in the URL or scope; separate OAuth resource binding via `/admin/oauth/*`). It is off (404) until `config :goodbase, GoodBase.MCP, admin_server: ...` is set (for example `GoodBase.MCP.DefaultAdminServer` for `DebugLog` + `Workflows` + `Settings` + `FeatureFlags` + `Users`, an optional-app admin server such as `GoodBase.Issues.MCP.AdminServer` / `GoodBase.Support.MCP.AdminServer` / `GoodBase.Analytics.MCP.AdminServer`, or a user-app module with `use GoodBase.MCP.Server, admin: true, components: [...]` combining whichever optional-app `AdminTools` you keep). Every tool on an admin server must declare `superadmin: true`; every tool on an account server must declare `permission:`. Startup refuses mismatches.
- The permission in `access` must be in the catalog: put it in a feature module listed under `config :goodbase, GoodBase.Authorization, features: [...]`.
- Get the caller with `GoodBase.MCP.Context.current().scope` and pass it to the same context functions pages call. `current/0` raises outside an MCP request, so call it inside the tool's `run`, not in a spawned process.
- Guard writes with `Authorization.permission_transaction/3`, as a page would. `access` is the first gate (scope and permission on every call); the transaction re-checks in the context function.
- Tools, plus MCP Apps views. A view is a `ui://` resource with `mime_type "text/html;profile=mcp-app"`, its own `access "ui://...", scope: ..., permission: ...` rule, and a `read` that returns `GoodBase.MCP.Result.view(uri, html, ui)`; a tool links to it with `meta %{"ui" => %{"resourceUri" => "ui://..."}}` and returns view-only data with `Result.ok(value, meta)`, keeping `value` meaningful for clients without a view. Any other resource, a template, a prompt, a tool or view declared inline in the server module, a view with no rule, or a tool linked to an undeclared view fails at startup, as does a tool with no `access` rule.
- A permission the user lacks is a JSON-RPC error with code `-32003`; a missing OAuth scope is HTTP 403.
- Only tools with an `access` rule run. The endpoint refuses a call to any other tool (including one added at runtime with `Arbor.MCP.Server.add_tool/3`) with `-32602`, a `resources/read` of anything but a declared view or a `skill://` file, or a `resources/directory/read` outside `skill://`, with `-32002`, and every other `resources/` (except `resources/list`), `prompts/` and `tasks/` request with `-32601`, before the server sees it.
- Agent Skills are optional: `config :goodbase, GoodBase.MCP, skills: {:my_app, "priv/skills"}` loads every skill under it at boot (an invalid one stops the boot) and serves `skills/list`, `skills/get` and `skill://` reads to any token with `mcp:read`, with no permission check. Keep account data out of skills. Without the setting, `skills/*` answers `-32601`.
- Every authorized MCP message emits `[:goodbase, :mcp, :request]` with `conversation_id` and `tool_call_id` taken from `params._meta` (`gen_ai.conversation.id`, `gen_ai.tool.call.id`); `GoodBaseWeb.DebugLog.MCPHandler` stores requests in the debug log correlated by conversation.
- Your server module is named in `config/user_app.exs`, so tests serve it too. Test a tool by POSTing a `tools/call` to `/accounts/<slug>/mcp` with a bearer token from the OAuth flow; the README's "Testing your server" says how.
- The endpoint also accepts an API key of the account with `mcp:read` or `mcp:write` in place of an OAuth token; its member needs `api_keys:use` and `mcp:connect`. Members copy the URL, see which tools their roles allow, and revoke connected OAuth clients at `/dashboard/accounts/:account_slug/mcp` (`GoodBaseWeb.MCPLive`, `GoodBase.Oauth.Grants`).
- Narrow `config :goodbase_web, GoodBaseWeb.ClientIP` (`headers:`, `trusted_proxies:`) to the deployment's proxy: the client-registration rate limit keys on that IP.

## Routines

`apps/goodbase_routines` (optional, upstream) exposes flows, actions and agents over MCP through nine generic tools. The README's "Routines" section has a worked example.

- A user's flows (`use PgFlow.Flow`), actions (`use Jido.Action`) and agents (`use Jido.Agent`) live in the user app under `<Namespace>.Flows.*`, `.Actions.*` and `.Agents.*`, with the app and namespace listed in `config :goodbase_routines, GoodBase.Routines.Registry, apps: [...], namespaces: [...]`. Never edit `GoodBase.Routines.*`.
- An action's context is `%{scope: scope}`. Pass the scope to context functions, and guard writes with `Authorization.permission_transaction/3`: `routines:run` only gates calling actions.
- Start a flow from an action with `GoodBase.Routines.Runs.start_flow(flow, input, context)`, passing the action's `context`, or the run belongs to no account and no MCP caller can read it.
- Tests that call the tools use `GoodBaseWeb.MCPCase` with `GoodBase.MCPEnv.put_mcp_server(GoodBase.Routines.MCP.Server)` and compile flows with `PgFlow.Worker.Bootstrap.prepare/2`; `apps/goodbase_routines/test/goodbase/routines/mcp_tools_test.exs` is the reference.
- An app with its own tables sets `config :my_app, ecto_repos: [GoodBase.Repo]` and keeps migrations in its `priv/repo/migrations`; the root `mix ecto.migrate` and `GoodBase.Release.migrate/0` run them.

## Webhooks

`apps/goodbase_webhooks` (optional, upstream) delivers a user app's events to each account's signed HTTPS endpoints and receives verified inbound webhooks at `/webhooks/in/whin_<random>`. The README's "Webhooks" section covers turning either half on.

- Outbound: declare event types in a `GoodBase.Webhooks.Source` module in the user app, listed in `config :goodbase_webhooks, GoodBase.Webhooks, sources: [...]`, and call `GoodBase.Webhooks.emit/4` inside the transaction of the change it reports so a rollback sends nothing.
- Inbound: implement one `GoodBase.Webhooks.Inbound.Handler` module per integration in the user app, listed in `config :goodbase_webhooks, GoodBase.Webhooks.Inbound, handlers: [...]`, keeping integration-specific verification (`verify/3`), metadata extraction (`extract_metadata/2`), challenge handling (`handle_challenge/3`), and `handle_event/1` in that module. Handlers declare `scope: :installation | :account | :both` (default `:installation`); account-capable handlers must scope domain lookups and writes to `event.account_id`. Set `config :goodbase_web, :webhook_receiver_plug, GoodBaseWeb.Webhooks.Inbound.Plug` and mount `inbound_webhook_admin_routes()` / `inbound_webhook_api_routes()` (installation-wide) or `account_inbound_webhook_routes()` (before `webhook_routes()`) / `account_inbound_webhook_api_routes()` with `GoodBase.Webhooks.Inbound.Permissions` (`inbound_webhooks:view`, `inbound_webhooks:manage`).
- Never edit `GoodBase.Webhooks.*` or insert/update webhook rows directly; go through `GoodBase.Webhooks` or `GoodBase.Webhooks.Inbound`, which scope, authorize, and audit. Rejected inbound requests must never write to Postgres; they emit `[:goodbase_webhooks, :inbound, :rejected]` telemetry only.
- Never log, render or return a signing secret outside `create_endpoint/2`/`create_account_endpoint/2`'s result, `reveal_secret/2`/`reveal_account_secret/2` and `rotate_secret/2`/`rotate_account_secret/2`. MCP returns one only from `create_webhook_endpoint`.

## Support

`apps/goodbase_support` (optional, upstream) provides a sticky LiveView chat widget (anonymous and signed-in), customer ticket portal (`/dashboard/accounts/:account_slug/support`), superadmin console (`/admin/support` and `/admin/support/chats`), and an optional AI responder (built-in xAI Grok via `Req`). The README's "Support" section has the setup snippet and options.

- Nothing in `goodbase` or `goodbase_web` depends on `goodbase_support`. It plugs in purely through `config :goodbase_web, :extra_browser_routers`, `:browser_plugs`, `:root_body`, `:dashboard_nav`, `:admin_nav`, and `goodbase`'s `Authorization`, `Notifications`, and `EmailTemplates` registries.
- Public and internal chat/ticket events stay on separate PubSub topics (`:public` vs `:internal`). Never broadcast or query `:internal` notes on customer/widget channels.
- Extend bot behaviour via `GoodBase.Support.Responder` (custom bot backend) and `GoodBase.Support.ResponderContext` (product-specific prompt text and extra tools), configured under `config :goodbase_support`.
- Optional analytics enrichment uses `GoodBase.Support.VisitorContext` (`GoodBase.Support.VisitorContext.GoodAnalytics` soft-detects `GoodAnalytics` via `Code.ensure_loaded?/1` with no compile dependency).
- Permissions are `support:view` (Admin, Member), `support:create` (Admin, Member), and `support:manage` (Admin). Writes go through `Authorization.permission_transaction/3`, and impersonated scopes are refused on support writes and widget rendering.

## PgRest

`apps/goodbase_pgrest` (optional, upstream, default off) embeds a PostgREST v14-compatible REST API (`pgrest`) over registered Ecto schemas on its own mount path (`/rest/v1` by default, never under `/api/v1`). The README's "PgRest" section has a worked example.

- Off by default (`config :goodbase_pgrest, enabled: false`). Enable in `config/user_app.exs` and register `pgrest: {GoodBase.PgRestWeb.Plug, []}` under `config :goodbase_web, :pre_parser_plugs`.
- Declare resources with `use GoodBase.PgRest.Resource, permissions: [...]` (derives `allow:` from `permissions:`, enforces `account_scoped: true` by default on `account_id`, removes `account_id` from client-writable fields, and composes with custom `scope/2` and `changeset/3`). Custom `changeset/3` callbacks must not cast or `validate_required` the account field.
- Declare RPC functions with `use GoodBase.PgRest.Function, ..., scope: :read | :write, permission: "feature:action" | nil`. Introspected functions are denied unless listed in `config :goodbase_pgrest, :function_permissions`.
- Every named permission is validated against `GoodBase.Authorization.Catalog` at startup, and both API key scopes (`api:read`, `api:write`; write does not imply read) and member permissions are enforced on every touched resource, embed, write read-channel, and RPC call.
- `apps/goodbase` and `apps/goodbase_web` never reference `GoodBase.PgRest`.

## JSON API

The API lives under `/api/v1`, authenticates with API keys, and documents itself with `open_api_spex` (spec at `/api/v1/openapi`, Swagger UI at `/api/v1/docs`).

- A user app's routes live in its own router, never in `GoodBaseWeb.Router`. The router does `use GoodBaseWeb.ApiRouter` and is named by `config :goodbase_web, :api_router, MyAppWeb.ApiRouter`. The upstream router forwards every `/api/v1` request that its own routes do not take to it, after the `:api` pipeline (JSON, CORS, spec). The README's "JSON API" section has a worked example.
- In the user router, write paths in full (`scope "/api/v1", MyAppWeb.Api`) and pipe every route through `:api_authenticated`. Do not pipe through `:api`. Upstream routes win a clash of verb and path, and the upstream preflight route answers every `OPTIONS`.
- Every API controller does `use GoodBaseWeb.ApiAccess` and declares each action with `access :action, scope: :read | :write, permission: "feature:action" | nil` (or `access :action, scope: :read | :write, superadmin: true` for installation-wide admin routes), the same rule shape as an MCP tool (`GoodBase.Authorization.Rule`). The key needs `api:read` or `api:write` (write does not imply read); the member needs the permission (or superadmin status). `:goodbase_web` refuses to start if a keyed route reaches an action without a rule or names a permission outside the catalog.
- The user router's `/api/v1` routes are part of `GoodBaseWeb.ApiSpec`, the one spec served at `/api/v1/openapi` and written by `just cli spec`. The served spec is cached on first request: restart the dev server to see a new route.
- Upstream's own routes pipe through `[:api, :api_authenticated]` in `GoodBaseWeb.Router`.
- The plug assigns `current_api_key`, `current_account_user`, `current_user`, `current_account` and `current_scope`. Scope every query to `current_account`.
- A key's scopes limit the key; they grant nothing. `api:read`/`api:write` cover `/api/v1`; `mcp:read`/`mcp:write` cover the account's MCP endpoint. `access` is the first gate; guard writes in the context function as a page would.
- Declare each action with `operation` (`use OpenApiSpex.ControllerSpecs`) and put response schemas in `GoodBaseWeb.Schemas` (a user app: its own schemas module). Test a response against its schema with `OpenApiSpex.TestAssertions.assert_schema/3`.
- Return errors as `{:error, :not_found | :forbidden | :unauthorized | changeset}` and set `action_fallback GoodBaseWeb.FallbackController`.
- Never store or log a token. `Accounts.create_api_key/2` returns it once; only its hash is kept.
- Members create and revoke their own keys at `/dashboard/accounts/:account_slug/api-keys` (`GoodBaseWeb.ApiKeysLive`). The page and every API request need `api_keys:use` (Admin and Member by default), as MCP needs `mcp:connect`; a key whose member lost it answers 403. `api_keys:manage` (Admin by default) adds every member's keys to the page, revocable.
- New tokens start with `sk_` or `config :goodbase, GoodBase.Accounts.ApiKey, token_prefix:`. `sk_` and `pk_` tokens always verify.
- Browser origins allowed to call the API are `config :goodbase_web, :cors_origins` (`CORS_ORIGINS` in production, none by default). Do not pass origins to `CORSPlug` in the router: router plugs are initialised at compile time in production.
- `GoodBaseWeb.Api.V1.MeController` is the reference controller. `UserAppWeb.ApiRouter` in `apps/goodbase_web/test/support/user_app_web/` is a reference user router; its tests are `user_api_router_test.exs`.

## Filtering lists

Use [LiveFilter](https://hexdocs.pm/livefilter) for every list a user can filter. Never hand-build a filter form or parse filter params by hand. `GoodBaseWeb.Admin.DebugLogLive.Index` is the reference.

- Declare the filters in a private `filter_config` in the LiveView, one `LiveFilter.select/2`, `text/2`, `datetime/2` (and so on) per field. Give each the operators the list supports, and a `default_operator` from that list: `text` defaults to `:ilike` otherwise.
- A removable `text` or `number` filter needs `mode: :command` to get an input. Filters with `always_on: true` are always shown.
- In `handle_params`, parse with `LiveFilter.from_params/2`. Pass it string values only (`?field[]=a` is not a filter).
- `from_params/2` returns any operator the URL names, whatever the config offers. Before `LiveFilter.init/3`, keep only the filters whose operator is in their `config.operators`, and replace an always-on one with `LiveFilter.Filter.new(config)`. Otherwise the bar shows filters the list ignores, and an operator with a tuple or list value can crash an input. See `offered_filters/1` in the reference.
- Render `<LiveFilter.bar filter={@livefilter} theme={:neutral} variant={:neutral} />`. The bar has its own "Clear all".
- Handle `{:livefilter, :updated, params}` in `handle_info` with `push_patch` to the same path and those params. The URL is the state, so a filtered list can be shared.
- Translate the filters into the context function's options, and keep the query in the context, scoped as usual. The LiveView never builds a query. `apps/goodbase` does not depend on `livefilter`.
- Trust nothing from the URL. Apply a filter only when its operator is one you offered and its value parses; skip the rest without raising. A value that does not parse yet stays in the bar, so a half-typed id is not wiped.
- A user app's LiveViews need no asset setup: the hooks and classes are in the upstream bundles.

## Saved views

A list whose filters, columns and order members can save as named views uses `GoodBase.Views`. `GoodBaseWeb.AccountUsersLive` is the reference, with page type `GoodBase.Views.Pages.Members`. The README's "Saved views" section has a worked example.

- Write a page type with `use GoodBase.Views.Page` and list it under `config :goodbase, GoodBase.Views, pages: [...]`. Listing the upstream Members page raises. Start-up checks every page type (`GoodBase.Views.Catalog.validate!/0`).
- Page keys are stored on views and never renamed.
- Its `filters/0` is the allowlist the LiveView reads from the URL too, so a URL and a saved view accept the same values. Write each filter's type with `GoodBase.Views.Param` to match the parameter LiveFilter writes (`ilike` values keep their `*` wildcards).
- When a filter names records, write `validate_refs/2` (saving fails for a record outside the scope's account) and `resolve/2` (loading drops one that is gone, and reports it).
- In `mount`, attach `GoodBaseWeb.ViewsHook.attach/3` with the page type, the list's `path` and the column and filter labels. Do not copy its event handlers into the page: fixes reach every page through the hook.
- In `handle_params`, call `ViewsHook.load/1` first, then build the list from `@saved_views.state`. Feed its `filters` to `LiveFilter.from_params/2` as "Filtering lists" says. Call `load/1` again from `permissions_changed/1`.
- Render `<ViewsHook.bar>` above the filter bar and `<ViewsHook.dialogs>` once. Render columns with `:for` over `@saved_views.state.columns`, `sort={ViewsHook.sort(@saved_views, column)}` and a private cell component. Return from a dialog to `ViewsHook.url/1`.
- The hook handles and halts the view events, `{:livefilter, :updated, _}` and `{:views_changed, page}`; it reloads by patching to the same URL. A page must not use those event names, and has one filter bar. To change the state from a control of the page's own, call `ViewsHook.patch/2`.
- Never query from the LiveView. The page type only validates; the list's context function takes plain options.

## Email templates

Every email goes through `GoodBase.EmailTemplates`: Liquid (Solid) templates with built-in defaults that superadmins override at `/admin/email-templates`. The README's "Email templates" section has a worked example.

- Never build an email body in Elixir. Add a template to a `GoodBase.EmailTemplates.Source` listed under `config :goodbase, GoodBase.EmailTemplates, sources: [...]`, keep its defaults in `priv/email_templates/<name>.{subject,text,html}.liquid`, and send with `EmailTemplates.deliver/3`, or `render/2` when the email needs headers or a footer. Listing an upstream source raises.
- Keys are `"<source key>:<name>"` and never renamed: overrides name them.
- Variables are a string-keyed map of data only. A template's `sample` holds every key a sender passes, `nil` ones too; saving checks overrides against it in strict mode, and start-up checks the defaults.
- Liquid drops a block whose body is only whitespace, so `{% unless forloop.first %}` + a blank line prints nothing. Put the separator in a block that also holds text.
- An HTML body is a fragment: `GoodBase.EmailTemplates.Layout` wraps it (default in `priv/email_templates/layout.html.liquid`, override at `/admin/email-templates/layout`, stored as the `"layout"` override row). Never put `<html>` or `<body>` in a template.
- Put links an override must not remove (unsubscribe, settings) after the template with `EmailTemplates.append_footer/3`, as `Notifications.Emails` does.

## Cache

`GoodBase.Cache` is the shared Nebulex cache (`Nebulex.Adapters.Coherent` by default: local generational ETS reads with cluster-wide invalidation over `GoodBase.PubSub`).

- For cache-aside reads, use `GoodBase.Cache.read_through/3` (with a `:ttl`) so populating a node's local cache on a miss does not broadcast invalidations to peers. It respects the `cache:enabled` app setting (`CACHE_ENABLED` in the environment locks it).
- On writes, call `GoodBase.Cache.delete!/1` (or `put!/3`) so every node drops stale entries.
- `config/test.exs` sets `bypass_mode: true` so `async: true` tests stay isolated. Tests that verify caching start a dynamic cache with `start_supervised!({GoodBase.Cache, name: ..., bypass_mode: false})` and run inside `GoodBase.Cache.with_dynamic_cache/2`.

## Feature flags

Flags are rows in `feature_flags`, managed by superadmins at `/admin/feature-flags` (`GoodBaseWeb.Admin.FeatureFlagsLive.Index` and `.Show`). A flag is on for an account when it is on globally or the account is on its list (`feature_flag_accounts`).

- Check one with `GoodBase.FeatureFlags.enabled?(:name, scope_or_account)`. Pass the scope whenever there is an account, or the account list is ignored. A missing flag is off, so ship the check before the flag exists.
- Checks are cached per flag name in `GoodBase.Cache` (TTL from the `cache:feature_flags_ttl_seconds` app setting, default 5 minutes) and invalidated across nodes on every change. Still prefer checking once outside a hot loop when convenient.
- In tests, create the flag with `GoodBase.FeatureFlags.create_flag/1` and list an account with `add_account/2`.

## App settings

Installation-wide settings live in `GoodBase.Settings`, and superadmins change them at `/admin/settings` (`GoodBaseWeb.Admin.SettingsLive`) without a deploy. Upstream ships the brand name and mark, the debug log's `enabled` and `retention_days`, rate limiting's `enabled` plus each upstream bucket's limit and window, and the cache's `enabled` and per-feature TTLs (`cache:feature_flags_ttl_seconds`, `cache:email_templates_ttl_seconds`, `cache:oauth_metadata_ttl_seconds`), and `oauth:dcr_allow_any_https`, which lets dynamic client registration accept any `https://` redirect URI. The README's "App settings" section has a worked example.

- Read one with `GoodBase.Settings.get("source:name")`. It reads an ETS cache, never the database, so call it on every render if you need to. A value comes from the environment when the setting's `env` variable is set (the page then shows it read-only), then a superadmin's override, then config at the setting's `config` path, then its default.
- Add settings in a `GoodBase.Settings.Source` listed under `config :goodbase, GoodBase.Settings, sources: [...]`. Each is a `GoodBase.Settings.Setting` with a `:boolean`, `:integer` or `:string` type (optional `options:` renders a `<select>`; `allow_blank: true` permits empty strings). Keys are `"<source key>:<name>"` and never renamed: overrides name them. Listing an upstream source raises.
- Keep secrets and boot-time values (database, ports, hosts) out: they stay in the environment.
- Write only through `Settings.put/3` and `reset/2`. They record `setting.updated` and `setting.reset` in the audit log and tell every node. A setting whose change must act at once, as the debug log's `enabled` starts or stops its supervisor, names an `on_change` function, which runs on each node.

## File storage

`GoodBase.Storage` provides managed cloud and local file storage built on Waffle (`waffle` + `waffle_ecto`) and `ExAws.S3` over `Req`, tracked in `stored_files`.

- Supported providers are `local` (dev default), `s3` (AWS S3), `r2` (Cloudflare R2), `tigris` (Tigris), `custom` (any S3-compatible endpoint), and `memory` (test default via `use_memory_backend: true`).
- Credentials stay in environment variables (`STORAGE_ACCESS_KEY_ID` / `AWS_ACCESS_KEY_ID`, `STORAGE_SECRET_ACCESS_KEY` / `AWS_SECRET_ACCESS_KEY`, `STORAGE_R2_ACCOUNT_ID`). Non-secret operational and destination settings live in `GoodBase.Settings.Sources.Storage` at `/admin/settings` (each lockable by its `STORAGE_*` env var).
- A user app defines typed uploaders with `use GoodBase.Storage.Uploader` and lists them under `config :goodbase, GoodBase.Storage, uploaders: [...]` in `config/user_app.exs` (upstream always includes `"general"`). Listing an upstream uploader raises at start (`GoodBase.Storage.Catalog.validate!/0`).
- Permissions are `files:view`, `files:upload`, `files:delete` (Admin, Member) and `files:manage` (Admin). Every write goes through `Authorization.permission_transaction/3`, and private files are served via short-lived signed URLs (presigned S3 GET on cloud providers, signed `Phoenix.Token` via `GET /storage/files/:token` on `local`/`memory`).
- Wire LiveView uploads to `GoodBaseWeb.Components.Forms.upload/1` using `GoodBaseWeb.Storage.Upload` (`allow_storage_upload/4`, `consume_storage_uploads/4`, `cancel_storage_upload/4`, `present_file/3`). `:original`-only uploaders use direct browser-to-cloud presigned `PUT` (via the `GoodBaseS3` JS uploader in `app.js`, compatible with S3, R2, and Tigris) when `storage:direct_uploads` is enabled on a cloud provider, and fall back to server-side `Waffle.LiveView` uploads on `local` or when transforms are declared.
- Soft deletes commit safely inside DB transactions; `GoodBase.Storage.CleanupPendingJob` (hourly) and `GoodBase.Storage.PurgeDeletedJob` (daily) remove expired pending uploads and soft-deleted objects asynchronously.
- Superadmins manage and test uploads across the installation at `/admin/files` (`GoodBaseWeb.Admin.FilesLive.Index`) and test connectivity from `/admin/settings?section=storage`.
- Account-scoped programmatic access is exposed via `/api/v1/files` (and the `files` resource in `clients/cli`) and opt-in MCP tools (`GoodBase.Storage.MCP.FileTools` for custom servers, or `GoodBase.Storage.MCP.Server` standalone). Public API and MCP responses omit internal `storage_key` and `bucket` fields.

## Distributed processes (Horde)

`GoodBase.Horde` owns the shared distributed registry (`GoodBase.Horde.Registry`), dynamic supervisor (`GoodBase.Horde.DynamicSupervisor`), and node monitor (`GoodBase.Horde.ClusterMonitor`) under `GoodBase.Horde.Supervisor`. The README's "Distributed processes (Horde)" section has a worked example.

- Name distributed processes with `GoodBase.Horde.via({:domain_tag, id})` and look them up with `GoodBase.Horde.whereis/1` or `lookup/1`. Prefix keys with a domain tag so subsystems do not collide.
- Start workers with `GoodBase.Horde.start_child/1` or idempotent singletons/keyed workers with `GoodBase.Horde.ensure_started/2`, which normalizes `{:already_started, pid}` races.
- Restrict which modules may be supervised with `config :goodbase, GoodBase.Horde, allowed_modules: [MyApp.Worker]` in `config/user_app.exs` (empty list allows all). Any other module returns `{:error, :module_not_allowed}`.
- Restrict joining BEAM nodes with `CLUSTER_TRUSTED_SUFFIXES` (or `trusted_suffixes:` in config). `ClusterMonitor` disconnects untrusted nodes and emits `[:goodbase, :horde, :node, :up | :rejected | :down]` telemetry (listed by `GoodBase.Horde.node_events/0`).
- Pass extra Horde init options through `registry_options:` and `supervisor_options:`, or disable the subtree with `enabled: false`. Never edit `GoodBase.Horde.*` in a user app.
- Scaffold a worker or singleton in a user app with `mix goodbase.gen.horde_worker MyApp.Worker --app my_app` (add `--singleton` for a cluster singleton). `UserApp.SessionWorker` and `UserApp.Reconciler` in `apps/goodbase/test/support/user_app/` are the reference implementations.

## Admin section

Screens for the people who operate the installation live under `/admin`, open to superadmins only.

- Link into the admin section from elsewhere with `Layouts.admin_home_path/0` (the first `admin_nav` item, nil when there is none), never a fixed admin path.
- Render an admin LiveView inside `<Layouts.admin flash={@flash} current_scope={@current_scope} title="..." active={:key}>`, not `Layouts.app`. An optional `<:actions>` slot sits beside the title.
- A user app routes it inside `admin_scope MyAppWeb.Admin do ... end` in its browser router (see "Account-scoped routes"). That gives it the same pipelines and `live_session` hooks as upstream's `/admin` pages: superadmins only, a 404 for anyone else signed in.
- A user app adds a nav item (as a top-level link or inside a dropdown group) from config, and passes its key as `active`:

      config :goodbase_web, :admin_nav,
        billing: [label: "Billing", path: "/admin/billing"]

      # Or inside an existing dropdown group (deep-merged by key):
      config :goodbase_web, :admin_nav,
        system: [items: [inbound_webhooks: [label: "Inbound webhooks", path: "/admin/inbound-webhooks"]]]

  Keyword config deep-merges by key, so the built-in groups and items stay. `key: false` removes an item or a group. Empty groups and malformed entries are skipped.

<!-- phoenix-gen-auth-start -->
## Authentication

- **Always** handle authentication flow at the router level with proper redirects
- **Always** be mindful of where to place routes. `phx.gen.auth` creates multiple router plugs and `live_session` scopes:
  - A plug `:fetch_current_scope_for_user` that is included in the default browser pipeline
  - A plug `:require_authenticated_user` that redirects to the log in page when the user is not authenticated
  - A `live_session :current_user` scope - for routes that need the current user but don't require authentication, similar to `:fetch_current_scope_for_user`
  - A `live_session :require_authenticated_user` scope - for routes that require authentication, similar to the plug with the same name
  - In both cases, a `@current_scope` is assigned to the Plug connection and LiveView socket
  - A plug `redirect_if_user_is_authenticated` that redirects to a default path in case the user is authenticated - useful for a registration page that should only be shown to unauthenticated users
- **Always let the user know in which router scopes, `live_session`, and pipeline you are placing the route, AND SAY WHY**
- `phx.gen.auth` assigns the `current_scope` assign - it **does not assign a `current_user` assign**
- Always pass the assign `current_scope` to context modules as first argument. When performing queries, use `current_scope.user` to filter the query results
- To derive/access `current_user` in templates, **always use the `@current_scope.user`**, never use **`@current_user`** in templates or LiveViews
- **Never** duplicate `live_session` names. A `live_session :current_user` can only be defined __once__ in the router, so all routes for the `live_session :current_user`  must be grouped in a single block
- Anytime you hit `current_scope` errors or the logged in session isn't displaying the right content, **always double check the router and ensure you are using the correct plug and `live_session` as described below**

### Routes that require authentication

LiveViews that require login should **always be placed inside the __existing__ `live_session :require_authenticated_user` block**:

    scope "/", AppWeb do
      pipe_through [:browser, :require_authenticated_user]

      live_session :require_authenticated_user,
        on_mount: [{GoodBaseWeb.UserAuth, :require_authenticated}] do
        # phx.gen.auth generated routes
        live "/users/settings", UserLive.Settings, :edit
        live "/users/settings/confirm-email/:token", UserLive.Settings, :confirm_email
        # our own routes that require logged in user
        live "/", MyLiveThatRequiresAuth, :index
      end
    end

Controller routes must be placed in a scope that sets the `:require_authenticated_user` plug:

    scope "/", AppWeb do
      pipe_through [:browser, :require_authenticated_user]

      get "/", MyControllerThatRequiresAuth, :index
    end

### Routes that work with or without authentication

LiveViews that can work with or without authentication, **always use the __existing__ `:current_user` scope**, ie:

    scope "/", MyAppWeb do
      pipe_through [:browser]

      live_session :current_user,
        on_mount: [{GoodBaseWeb.UserAuth, :mount_current_scope}] do
        # our own routes that work with or without authentication
        live "/", PublicLive
      end
    end

Controllers automatically have the `current_scope` available if they use the `:browser` pipeline.

<!-- phoenix-gen-auth-end -->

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
- **Always** invoke `mix ecto.gen.migration migration_name_using_underscores` when generating migration files, so the correct timestamp and conventions are applied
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