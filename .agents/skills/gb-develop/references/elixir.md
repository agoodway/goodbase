# Goodbase — Elixir Umbrella Reference

Internal contracts, optional-app decoupling patterns, and subsystem invariants for `app/apps/goodbase*`.

## Optional-App Decoupling & `:extra_*` Registries

Core apps must stay independent of optional apps and standalone plugins. Keep optional apps removable through `app/user_apps.exs`. Register plugin dependencies through `:extra_plugins`.

Optional apps plug into core exclusively through keyword-merged `:extra_*` keys and generic hooks so a user app's own `features:` or `sources:` in `config/user_app.exs` never clobbers them and any optional entry can be disabled with `key: false`:

- Core registries (`:goodbase`): `:extra_permission_features`, `:extra_notification_sources`, `:extra_template_kinds`, `:extra_template_sources`, `:extra_email_template_sources`, `:extra_settings_sources`, `:extra_feature_flag_sources`, `:extra_mcp_components`, `:extra_app_generators`, `:extra_vault_sources`, `:extra_vault_ciphers`.
- Webhooks registries (`:goodbase_webhooks`): `:extra_inbound_handlers` (keyword list of optional-app inbound handlers preceding `GoodBase.Webhooks.Inbound` `handlers:`, `key: false` removes one).
- `:extra_mcp_components` is also the documented registry for product MCP tools. `mix goodbase.gen.mcp_tool` prints one `"app.tool": Module` entry per tool, so keep `GoodBase.MCP.components/0` merging both it and the legacy `GoodBase.MCP` `components:` list.
- Web hooks (`:goodbase_web`): `:extra_browser_routers`, `:pre_parser_plugs`, `:browser_plugs`, `:root_head`, `:root_body`, `:dashboard_nav`, `:admin_nav`, `:webhook_receiver_plug`.

Keep `GoodBase.Authorization`, `Notifications`, `Templates`, `Settings`, `Storage`, and `Views` catalog validators raising when a user app attempts to re-register an upstream module/source/kind/uploader/page.

## Shared Functions

Use these instead of writing another copy in an optional app. When a move leaves an old function without callers, delete it.

| Need | Use |
|---|---|
| Decide whether an address is public, or resolve a host | `GoodBase.Outbound.Address.public?/2` and `resolve/1`. NAT64 is refused unless you pass `nat64: :embedded`. |
| Request a user-supplied URL at a checked address | `GoodBase.Outbound.request_options/3`. Check the address first and keep your own body limit. |
| Check a bearer token of any kind | `GoodBase.Credentials.authenticate_bearer/2`. Pass `touch: false` when more checks follow, then call `GoodBase.Credentials.touch/1` last. The caller still checks token scopes and permissions. Answer 503 for `:unavailable`. |
| Read an `Authorization: Bearer` header | `GoodBaseWeb.BearerToken.fetch/1` |
| Encrypt a stored secret | A `GoodBase.Vault` namespace and the `GoodBase.Vault.Encrypted.Binary` or `Map` Ecto type. Optional apps declare namespaces under `:extra_vault_sources`. |
| Run a job on one node at a time | `GoodBase.AdvisoryLock.try_run/2`, outside a transaction. Never rename a lock that a released version uses. Transaction locks (`pg_advisory_xact_lock`) keep their own keys. |
| Repeat work on a jittered timer | `GoodBase.IntervalWorker` |
| Offer the built-in admin MCP tools | `use GoodBase.MCP.Server, admin: true, default_tools: true` |
| Filter list pages from URL params | `GoodBaseWeb.LiveFilterParams` |
| Show a UTC timestamp or a byte size | `GoodBaseWeb.Format.timestamp/2` and `bytes/2` |
| Add an option to `mix goodbase.gen.app` | `GoodBase.AppGenerator`, registered under `:extra_app_generators` |

## Assets, CSS, and Design Guards

- Maintain Tailwind v4 import syntax in `app/apps/goodbase_web/assets/css/app.css`:
  ```css
  @import "tailwindcss" source(none);
  @source "../css";
  @source "../js";
  @source "../../lib/goodbase_web";
  ```
- Tailwind scans `config/` so `hero-*` icons referenced only in `:dashboard_nav` / `:user_menu` / `:admin_nav` config still get generated.
- Keep upstream component CSS inside `@layer components` so unlayered rules in `user_app.css` win cleanly.
- Out of the box, `apps/goodbase_web` supports only the Mix-managed `app.js` and `app.css` bundles (`:esbuild` + `:tailwind`); never load external vendor `<script src>` / `<link href>` in layouts or couple `app/` to Bun.
- `app.js` registers upstream LiveView hooks first, then merges `user_app.js` hooks after them.
- `apps/goodbase_web/test/goodbase_web/design/` holds the contrast test and visual-system guard. Both must pass on every UI change.

## Per-Subsystem Invariants

### Account-Scoped & Admin Routing
- `GoodBaseWeb.Router` forwards only unmatched `/dashboard` and `/admin` requests to `:browser_router` (and nothing else), preserving `~p` compile-time verification for all other paths.
- Keyword configs (`:dashboard_nav`, `:user_menu`, `:admin_nav`, `:admin_account_sections`) deep-merge by key; `key: false` removes an item or group; empty groups and malformed entries must be skipped safely.
- Reference user-app router harness: `UserAppWeb.Router` in `apps/goodbase_web/test/support/user_app_web/`.

### Authorization (`AccountUser`, Roles, Permissions)
- Upstream features (Members, Roles) are built into code before configured user/optional features; listing an upstream feature raises at startup.
- Accounts with `permission_mode: :custom` enforce an explicit allowlist (`account_permissions`, configured at `/admin/accounts/:id` or `Authorization.set_account_permissions/4`) that caps every role (including Owner) and soft-masks existing role grants outside the allowlist.
- `AccountUser.admin?/1` and `AccountUser.owner?/1` are removed; never reintroduce role-name checks in place of permissions.
- Reference pages: `GoodBaseWeb.AccountUsersLive` and `GoodBaseWeb.AccountRolesLive`.

### Service Accounts & Credentials
- People use OAuth, software uses a service account's API keys or OAuth clients, and installation admins use admin API keys. Never add a key that acts as a member.
- `safe_permissions` limits internal executions and `external_permissions` limits API keys and OAuth clients. Use `effective_permissions` for the first and `external_effective_permissions` for the second. Never mix them.
- A service account scope has no `user` or `account_user`. Use `Scope.principal/1` to identify the caller and `Scope.external_service?/1` for one that came in with a key or OAuth token.
- Access rules, PgRest rules and uploaders without a permission refuse service accounts unless they opt in. Managing service accounts, the API socket, Runtime production reads and paid work always refuse their keys.
- Credentials hold no permissions, so a permission change applies to live keys at once. Record it as `widened_permissions`.
- `manage/2` in `GoodBase.ServiceAccounts` refuses nested transactions, so that permission broadcasts follow the commit.
- See [Service accounts](../../../../docs/auth/service-accounts.md).

### PgFlow Upgrades
- Run `mix pgflow.setup --upgrade` from `app/apps/goodbase`; the umbrella root finds no repo.
- Date the migration clear of Observability's own ledger versions (`20261227000000` to `20261227000500`), which the Observability storage matrix test checks never appear in core's `schema_migrations`.
- Keep the newest core migration reversible, because the readiness checks roll it back. PgFlow generates a forward-only one, so give it a `down`, such as `PgFlow.HelpersMigration.down(version: 7)`.
- Update every test that builds a database from named PgFlow migrations: `rg -l setup_pgflow apps/goodbase/test`.

### Notifications
- Upstream Members source is registered in code (re-listing raises).
- Digest delivery (`GoodBase.Notifications.Digest`, `DigestJob`, `SendDigestJob`) re-checks the kind's permission at send time so `render/2` always runs with the reader's current scope.
- Keep `config :elixir, :time_zone_database` configured to `Tz.TimeZoneDatabase` (or another full database) because digest schedules are local times.
- Email links go through the `GoodBase.Notifications.Links` behaviour (`GoodBaseWeb.NotificationLinks`). Unsubscribe links use signed tokens where `GET` only renders confirmation and `POST` turns the kind's email off.
- Reference UI: `GoodBaseWeb.NotificationBell`, `GoodBaseWeb.NotificationHook`, `GoodBaseWeb.NotificationsLive`, `GoodBaseWeb.NotificationSettingsLive`.
- Test fixtures: `GoodBase.NotificationsFixtures` (`apps/goodbase/test/support/fixtures/notifications_fixtures.ex`) installs a `fixture:` source in both test helpers.

### Impersonation
- Never store impersonation state in the cookie session. Sessions resolve impersonation through the login token so a copied cookie cannot revive an ended impersonation.
- Start and stop impersonation only through `GoodBaseWeb.ImpersonationController`; both write audit events (`impersonation.started`, `impersonation.ended`) and emit `[:goodbase, :impersonation, :start | :stop]` telemetry.

### Error Tracking (`apps/goodbase_issues`)
- Captures unhandled Phoenix, LiveView, PgFlow, OTP crashes, and browser JS errors (`POST /gi/errors/report`), groups locally in `issues_errors` / `issues_occurrences` (`/admin/errors`), and forwards the same normalized payload to GoodIssues Cloud via `goodissues_ex` when `GOODISSUES_API_URL`, `GOODISSUES_API_KEY`, and `GOODISSUES_PROJECT_ID` are set.
- Optional cloud monitors (`SystemMonitor`, `NetworkScanner`, `HeartbeatMonitor`), OpenTelemetry auto-instrumentation (`Otel`, defaulting `ecto_repo_prefix: [:goodbase, :repo]`), `CloudIPBlocker` (reusing `GoodBaseWeb.ClientIP`), and `HealthRouter` remain off by default.
- Plugs into `goodbase_web` strictly through `:extra_browser_routers`, `:pre_parser_plugs`, and `:root_head`.

### Audit Log
- Reference test for asserting queued `audit_deliver` runs in `pgflow.runs` (`async: false`): `apps/goodbase/test/goodbase/audit_test.exs`.

### Rate Limiting
- Upstream buckets (`:login_ip`, `:login_email`, `:magic_link_ip`, `:magic_link_email`, `:registration_ip`, `:registration_email`, `:api`, `:oauth_token`, `:oauth_token_client`, `:mcp`) plus `rate_limit:enabled` live in `GoodBase.Settings.Sources.RateLimit` (`RATE_LIMIT_ENABLED` locks `rate_limit:enabled`).
- `:oauth_token_client` limits token requests of service account OAuth clients. It counts by client ID plus IP before the secret check, and by client ID alone after it. Never count by client ID alone before the check: the ID is not secret, so anyone could lock the client out.
- OAuth DCR keeps its separate Postgres-backed limiter in `GoodBase.Oauth.RateLimit`. Nothing else should copy it: Support's anonymous chat limits use `GoodBase.RateLimit`.
- The `support_rate_limits` table is unused. It stays for one release so nodes on the previous release keep working during a rolling deploy; drop it after that.
- Denials emit `[:goodbase, :rate_limit, :denied]` telemetry (with `bucket` and optional `account_id`, never raw IPs or emails) and set `retry-after` via `GoodBase.RateLimit.retry_after_seconds/1`.

### MCP & OAuth Server
- Upstream owns the OAuth server, `/accounts/:account_slug/mcp`, `/admin/mcp` (off/404 unless `:admin_server` is configured), `whoami`, `GoodBase.MCP.DefaultServer`, and `GoodBase.MCP.DefaultAdminServer` (the tools in `GoodBase.MCP.AdminTools.components/0`), plus optional-app admin servers (`GoodBase.Issues.MCP.AdminServer`, `GoodBase.Support.MCP.AdminServer`, `GoodBase.Analytics.MCP.AdminServer`).
- Startup validation must reject: tools or `ui://` views declared inline in a server module, any tool or view missing an `access` rule, any tool linking to an undeclared `ui://` view, any unsupported resource/template/prompt, any admin-server tool lacking `superadmin: true`, or any account-server tool lacking `permission:`.
- Endpoint gate rejection contract (enforced before the server runs):
  - Missing permission → JSON-RPC `-32003`; missing OAuth scope → HTTP `403`.
  - Call to any tool without an `access` rule (including tools added at runtime with `Arbor.MCP.Server.add_tool/3`) → `-32602`.
  - `resources/read` outside declared views or `skill://`, or `resources/directory/read` outside `skill://` → `-32002`.
  - Any other `resources/` (except `resources/list`), `prompts/`, `tasks/`, or `skills/*` when skills are unconfigured → `-32601`.
- Every authorized MCP message emits `[:goodbase, :mcp, :request]` with `conversation_id` and `tool_call_id` from `params._meta` (`gen_ai.conversation.id`, `gen_ai.tool.call.id`), stored in DebugLog by `GoodBaseWeb.DebugLog.MCPHandler`.
- Reference UI: `GoodBaseWeb.MCPLive`, `GoodBase.Oauth.Grants`.

### Vault (`GoodBase.Vault`)
- Never fall back to plain text. Writing without an active key raises, and reading a value whose tag matches no key raises.
- Errors, logs, telemetry and `inspect/1` name namespaces, env vars and key IDs, never key material or plain text. `GoodBase.Vault.Key`'s `Inspect` hides the cipher options; keep it that way.
- The stored formats are frozen: the `GoodBase.Vault.Tag` frame (version byte `1`, tag length, tag), the `GBV1.<kid>` tag with `kid` as the first 8 hex characters of the key's SHA-256, the AAD `"goodbase.vault.v1|<namespace>|<tag>"`, and the HKDF salt `"goodbase.vault.v1"` with info `"<namespace>|enc"` (`"<namespace>|hmac"` is reserved for a future lookup key), plus the key-check constant `"goodbase.vault.check.v1"` and the `GoodBase.Vault.Namespace.dedicated_env/1` naming. Changing any of them makes stored data unreadable.
- Keep the keyring order: dev and test config (the user's `namespaces:` map, which wins, then the keyword-merged `:extra_vault_ciphers` entries of optional apps), `GOODBASE_VAULT_KEY_<NS>`, the derived key (skipped for `key: :dedicated`), then `:key_source`. Boot collects every problem into one `GoodBase.Vault.BootError`.
- Optional apps register their `GoodBase.Vault.Source` under `:extra_vault_sources` with IDs starting `"<app key>."`, and set dev and test keys under `:extra_vault_ciphers`, never in `GoodBase.Vault, namespaces:`; plugins use the `:vault_namespace` registration with IDs starting `"<plugin_id>."`. Core never names an optional app's namespace.
- Core ships the `GoodBase.Vault.KMS` behaviour only. KMS adapters live in plugins or user apps.

### Webhooks (`apps/goodbase_webhooks`)
- Rejected inbound webhook requests must never write to Postgres; emit `[:goodbase_webhooks, :inbound, :rejected]` telemetry only.
- Never log, render, or return signing secrets outside `create_endpoint/2` / `create_account_endpoint/2`, `reveal_secret/2` / `reveal_account_secret/2`, `rotate_secret/2` / `rotate_account_secret/2`, and the `create_webhook_endpoint` MCP tool.

### Support (`apps/goodbase_support`)
- Plugs into `goodbase`/`goodbase_web` strictly through `:extra_browser_routers`, `:browser_plugs`, `:root_body`, `:dashboard_nav`, `:admin_nav`, and `goodbase`'s `Authorization`, `Notifications`, and `EmailTemplates` registries.
- Keep public and internal chat/ticket events on separate PubSub topics (`:public` vs `:internal`). Never broadcast or query `:internal` notes on customer/widget channels.
- `GoodBase.Support.VisitorContext.GoodAnalytics` soft-detects `GoodAnalytics` via `Code.ensure_loaded?/1` with no compile dependency.
- Impersonated scopes must be refused on support writes and widget rendering.

### JSON API
- Upstream `/api/v1` routes pipe through `[:api, :api_authenticated]` in `GoodBaseWeb.Router`. Upstream routes win verb/path clashes, and the upstream preflight route answers every `OPTIONS`.
- `:goodbase_web` refuses to start if a keyed route reaches an action without an `access` rule or names a permission outside the catalog.
- Never pass CORS origins directly to `CORSPlug` in the router: router plugs initialize at compile time in production.
- The token prefix decides how a token is checked (`sk_sa_` service account, `sk_adm_` admin, anything else OAuth). `GoodBase.Credentials.validate!/0` refuses prefixes that overlap.
- A database failure while checking a credential answers 503, never 401, so clients keep a good token.
- Reference controller and user-router harness: `GoodBaseWeb.Api.V1.MeController` and `UserAppWeb.ApiRouter` (`apps/goodbase_web/test/support/user_app_web/`, tested in `user_api_router_test.exs`).

### Filtering Lists & Saved Views
- `apps/goodbase` must not depend on `livefilter`; LiveViews translate filters into plain context options.
- References: `GoodBaseWeb.Admin.DebugLogLive.Index` (LiveFilter) and `GoodBaseWeb.AccountUsersLive` with `GoodBase.Views.Pages.Members` (Saved views).
- `GoodBase.Views.Catalog.validate!/0` validates all registered page types at startup and raises if an upstream page is re-listed.

### Templates
- Built-in kinds live in `GoodBase.Templates.Kinds` (`"email"`, `"sms"`, `"component"`). Re-listing an upstream source or kind raises at startup.
- Component `:markdown` renders via `MDEx` (raw HTML disabled); both `:markdown` and `:html` outputs are scrubbed by `GoodBase.Templates.HTMLSanitizer` (`HtmlSanitizeEx`, stripping `<script>`, `<style>`, `<iframe>`, `on*`, `phx-*`, unsafe URIs). For `meta: %{format: :html, supports_slot: true}` (with `"content"` in `sample`), `<.template_block>` injects a marker pre-sanitization and renders `@inner_block` directly so LiveView diff tracking and `phx-*` bindings keep working.
- Parsed `%Solid.Template{}` ASTs and overrides cache in `GoodBase.Cache` (`cache:email_templates_ttl_seconds`, default 5m) and evict across nodes on save/reset. Failing override parts fall back to their code default and emit `[:goodbase, :templates, :render, :exception]`.
- Email layout default lives in `priv/email_templates/layout.html.liquid`, overridable at `/admin/templates/layout` (`"layout"` row).

### Cache
- `GoodBase.Cache` uses `Nebulex.Adapters.Coherent` by default (generational local ETS + cluster invalidation over `GoodBase.PubSub`) and `bypass_mode: true` in `config/test.exs`.

### Feature Flags
- Evaluation precedence: `user override > account override > group overrides (deny-wins) > global switch > percentage rollout > default (false)`. Overrides are tri-state (`allow`, `deny`, inherit); rollouts support `:accounts` / `:users` (deterministic SHA-256) and `:time` (random) in basis points `1..9_999` (or `:none`).
- Scoped admin mutations enforce superadmin auth, write `feature_flag.*` audit entries in the same transaction, emit `[:goodbase, :feature_flags, :changed]`, and evict across nodes post-commit. Unscoped helpers stay available for tests and seeds.
- `GroupCatalog.validate!/0` and `Catalog.validate!/0` validate at boot. `/admin/feature-flags` gates lifecycle badges/filters on `Catalog.configured?()`.
- Resilient caching: soft-TTL envelope (`cache:feature_flags_ttl_seconds`, default 300s, ±10% jitter) + stale fallback window (`cache:feature_flags_stale_ttl_seconds`, default 3600s). Transient `DBConnection.ConnectionError` / `Postgrex.Error` serves stale with 15s backoff and emits `[:goodbase, :feature_flags, :load, :error]`; cold misses raise by default or fail closed to `false` when `cache:feature_flags_fail_closed_on_error` is `true`. `warm_cache/0` preloads locally without PubSub broadcasts; `flush_cache/0` evicts cluster-wide.

### App Settings
- Upstream ships: brand name/mark, debug log `enabled` and `retention_days`, rate limit `enabled` plus each upstream bucket's limit/window, cache `enabled` and per-feature TTLs (`cache:feature_flags_ttl_seconds`, `cache:feature_flags_stale_ttl_seconds`, `cache:feature_flags_fail_closed_on_error`, `cache:email_templates_ttl_seconds`, `cache:oauth_metadata_ttl_seconds`), `oauth:dcr_allow_any_https`, and `GoodBase.Settings.Sources.Storage`.
- Reads hit ETS only; writes go through `Settings.put/3` and `reset/2` (audit + cluster broadcast + per-node `on_change`). Listing an upstream source raises.

### File Storage
- Providers: `local` (dev default), `s3`, `r2`, `tigris`, `custom`, `memory` (test default via `use_memory_backend: true`).
- Upstream always includes the `"general"` uploader; re-listing raises at `GoodBase.Storage.Catalog.validate!/0`.
- `:original`-only uploaders use direct browser-to-cloud presigned `PUT` (`GoodBaseS3` JS uploader in `app.js`) when `storage:direct_uploads` is enabled on cloud providers, falling back to server-side `Waffle.LiveView` on `local` or when transforms are declared.
- `GoodBase.Storage.CleanupPendingJob` (hourly) and `GoodBase.Storage.PurgeDeletedJob` (daily) clean up expired pending uploads and soft-deleted objects asynchronously.
- Public `/api/v1/files` and MCP responses must omit internal `storage_key` and `bucket` fields.

### Horde & Durex
- `GoodBase.Horde.Supervisor` owns `Registry`, `DynamicSupervisor`, and `ClusterMonitor` (which disconnects untrusted nodes per `CLUSTER_TRUSTED_SUFFIXES` / `trusted_suffixes:` and emits `[:goodbase, :horde, :node, :up | :rejected | :down]`).
- Reference worker harnesses: `UserApp.SessionWorker` and `UserApp.Reconciler` in `apps/goodbase/test/support/user_app/`.
- `GoodBase.Durex` targets `Durex.Store.Postgres` on `GoodBase.Repo` (`durex.checkpoints`); `GoodBase.Durex.PruneExpiredJob` reclaims expired checkpoints hourly.
