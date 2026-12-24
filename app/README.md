# GoodBase.Umbrella

You need PostgreSQL 15 or newer. The migrations use a foreign key option that
older versions do not have.

To start your Phoenix server: 

* Run `mix setup` to install and setup dependencies
* Start Phoenix endpoint with `mix phx.server` or inside IEx with `iex -S mix phx.server` 

Now you can visit [`localhost:4000`](http://localhost:4000) from your browser.

Ready to run in production? Please [check our deployment guides](https://phoenix.hexdocs.pm/deployment.html).
## Downstream extension guides

- [Account lifecycle, metadata, audit sinks, roles and policy checks](docs/extensibility-domain.md)
- [Browser and API routing, authentication, settings sections, channels and test helpers](docs/extensibility-web.md)
- [OAuth, MCP, notifications and templates](docs/extensibility-platform.md)
- [Views, command palette, caches, settings, rate limits and storage](docs/extensibility-registries.md)

## Umbrella project

This is an Elixir umbrella project. It is composed of multiple apps:

* [GoodBase](apps/goodbase) - The core logic
* [GoodBaseWeb](apps/goodbase_web) - The Phoenix web interface
* [GoodBase.Webhooks](apps/goodbase_webhooks) - Optional: signed outbound
  webhooks and durable inbound webhook inbox (see "Webhooks")
* [GoodBase.Issues](apps/goodbase_issues) - Optional: local error tracking
  under `/admin/errors` and optional GoodIssues Cloud forwarding (see "Error tracking")
* [GoodBase.Runtime](apps/goodbase_runtime) - Optional: local BEAM VM inspection
  and optional audited production reads
* [GoodBase.Support](apps/goodbase_support) - Optional: sticky chat widget,
  ticket portal, and admin console (see "Support")
* [GoodBase.Analytics](apps/goodbase_analytics) - Optional: page view and
  event tracking with GoodAnalytics (see "Analytics")
* [GoodBase.Realtime](apps/goodbase_realtime) - Optional: account-scoped
  realtime resource invalidations over Phoenix Channels
* [GoodBase.Search](apps/goodbase_search) - Optional: authorized query
  filtering, managed keyword indexing, optional embeddings, and cited retrieval
* [GoodBase.CDC](apps/goodbase_cdc) - Opt-in: PostgreSQL logical replication
  change data capture, account-scoped routing, and authorized triggers

First-party plugins (`agoodway/goodbase-plugin-{crm,chatgpt,flame,pgrest,routines,agent,webrtc,integrations}`)
live in standalone repositories and are installed as Mix dependencies admitted
via `config :goodbase, :extra_plugins` in `app/config/user_app.exs`.

Each app has its own README and configuration.

### Scoping optional apps

To exclude optional upstream apps you do not use without deleting their
directories or editing upstream files, create `app/user_apps.exs` (which
upstream never ships, like `config/user_app.exs`):

```elixir
# Exclude unused optional apps:
[exclude: [:goodbase_webhooks, :goodbase_support]]

# Or list every active app explicitly (:goodbase and :goodbase_web are required):
# [only: [:goodbase, :goodbase_web, :my_app]]

# Or turn on an opt-in app:
# [include: [:goodbase_cdc]]
```

Use one selection key per file. To enable CDC while keeping some apps
excluded, use `:only` with both core apps, your product apps, the optional
apps you want and `:goodbase_cdc`. Selecting CDC includes its migrations.
[Registering the CDC runtime and enabling capture](apps/goodbase_cdc/README.md#host-configuration)
are separate steps.

Excluded apps are omitted from Mix's umbrella `:apps` list, so `mix compile`,
`mix test`, `mix ecto.migrate`, `mix format`, `mix credo`, `mix doctor`, and
`mix dialyzer` skip them, and `config/*.exs` leaves their hooks unwired.
`mix check` also skips `deps.unlock --unused` while the umbrella is scoped so
`mix.lock` stays aligned with upstream.

For one-off runs or CI, environment variables override `app/user_apps.exs`:

* `GOODBASE_APPS=all` enables every app present under `app/apps/`. Use
  `just check-all` for full-suite CI and lock hygiene on a complete checkout.
* `GOODBASE_APPS=goodbase,goodbase_web,my_app` acts like `[only: ...]`
* `GOODBASE_EXCLUDE_APPS=goodbase_webhooks,goodbase_support` acts like `[exclude: ...]`

Core toggleable features inside `goodbase` and `goodbase_web` use ExUnit tags
(`:mcp`, `:horde`, `:oauth`, and `:durex`). When you set `enabled: false` for
`GoodBase.MCP`, `GoodBase.Horde`, `GoodBase.Oauth`, or `GoodBase.Durex` in
`config/user_app.exs`, `test/test_helper.exs` excludes the matching tag
automatically (and you can also pass `--exclude mcp`, `--exclude horde`,
`--exclude oauth`, or `--exclude durex` to `mix test`).

Your product is a separate app beside these; see
[GETTING_STARTED.md](../GETTING_STARTED.md). Its config lives in files that
upstream never ships, so rebasing on upstream never conflicts over them:

* `config/user_app.exs`: imported by `config/config.exs` after upstream's
  defaults and before `dev.exs`, `test.exs`, and `prod.exs`. Keyword lists
  deep-merge, so `config :goodbase, GoodBase.MCP, enabled: false` changes that
  key alone.
* `config/user_app.{dev,test,prod}.exs`: imported by `config/config.exs`
  *after* the matching environment file, so per-environment overrides (such as
  `:cors_origins` in dev/test) win over upstream's environment defaults.
* `config/user_app.runtime.exs`: evaluated at the end of `config/runtime.exs`
  for runtime environment variables and production secrets. `mix release
  goodbase` and `app/Dockerfile` bundle it alongside `runtime.exs`
  automatically (and `app/Dockerfile` copies `config/user_app.prod.exs` during
  the build stage).

The config examples below go in `config/user_app.exs` unless they say
otherwise.

### Background jobs (`GoodBase.PgFlow`) and seeds (`GoodBase.Seeds`)

Register product PgFlow jobs and flows declaratively without editing
`config/runtime.exs`:

    # config/user_app.exs
    config :goodbase, GoodBase.PgFlow,
      jobs: [MyApp.Jobs.SyncJob],
      flows: [MyApp.Flows.OnboardingFlow]

Optional apps register via keyword-merged `:extra_pgflow_jobs` /
`:extra_pgflow_flows` (disable any entry with `key: false`). Apps that start
PgFlow workers dynamically after boot can call
`GoodBase.PgFlow.start_worker/2` (gated by `GoodBase.PgFlow.enabled?/0`), which
handles Postgres `NOTIFY` registration automatically.

A `cron:` option on a job or flow declares its schedule but does not install
it. Compile and schedule it in a migration with
`SELECT pgflow.schedule_cron('my_sweep', '*/5 * * * *')`, which works with or
without `pg_cron`. See [recurring schedules](../docs/workloads.md#recurring-schedules).
Finished runs are kept until you list the queue under
`config :goodbase, :extra_pgflow_prune, my_app: ["my_sweep"]`. A daily job then
deletes that queue's runs after seven days.

`mix ecto.setup` / `mix run apps/goodbase/priv/repo/seeds.exs` runs
`GoodBase.Seeds.run_user_seeds/0` after upstream seeds, invoking `run/0` on
modules registered under `:extra_seeds` or
`config :goodbase, GoodBase.Seeds, modules: [MyApp.Seeds]` and then evaluating
`priv/repo/seeds.exs` in any loaded sibling app whose `:ecto_repos` lists
`GoodBase.Repo` (apps using only a separate repo should register a seed module
under `GoodBase.Seeds`).

## Contributing

Before writing code or opening a pull request, you must open an RFC-style
GitHub issue to discuss the proposed change; pull requests without one will be
rejected. See [Contributing in the root README](../README.md#contributing), or
use the repository's `gb-rfc-issue-open` skill
([`.agents/skills/gb-rfc-issue-open/SKILL.md`](../.agents/skills/gb-rfc-issue-open/SKILL.md))
to draft and open the issue.

## Worktrees and their databases

Each [workie](https://github.com/agoodway/workie) worktree gets its own dev
and test databases and its own dev server port, so branches with different
migrations, and servers or test runs in several worktrees at once, do not
collide. From the main checkout:

* `workie begin feat/my-change` creates `../goodbase-worktrees/feat/my-change`
  and copies the gitignored `app/.env` and `app/.env.local`
  when they exist. It then fetches dependencies, compiles, builds assets and
  runs `scripts/setup_branch_db.sh`.
* `workie finish feat/my-change` runs `scripts/cleanup_branch_db.sh`, which
  drops the worktree's databases, and removes the worktree.

`scripts/setup_branch_db.sh` saves `BRANCH_DB=my_change` in `.env.dev.local`
and `.env.test.local`. It creates `goodbase_my_change_dev` as a copy of
`goodbase_dev` and an empty `goodbase_my_change_test`. Before migrating each
database, setup sets its default time zone to UTC, including on reruns.
Restart any running dev server to pick up the change on new connections.
The copy fails while anything, such as the main dev server, is connected to
`goodbase_dev`; the dev database then starts empty and is seeded. It also saves
a `PORT` from 4100 to 4299, picked by branch id, in `.env.dev.local`. Existing
values in those files are kept, so rerunning setup is safe.

`config/runtime.exs` reads `BRANCH_DB` after loading the env files. When it is
set, it names the database and `DATABASE_URL` is ignored. The main checkout has
no `BRANCH_DB` and keeps `goodbase_dev` and `goodbase_test`. Test partitions
append `MIX_TEST_PARTITION` as usual (`goodbase_my_change_test2`), and cleanup
drops those too.

The branch id drops the `feat/`-style prefix and keeps 24 characters, so
`feat/tags` and `fix/tags` would share databases. For a worktree created
another way, run `scripts/setup_branch_db.sh` from `app/`.

Before fetching dependencies, `scripts/warm_worktree_build.sh` copies `deps`,
`_build/dev` and `_build/test` from the main checkout when the worktree has
none, so the first compile is short. The copies are independent; worktrees
never share build files.

From the repository root, `just port` prints the port this checkout's dev
server uses, and `just test-scripts` checks the scripts with stubbed database
commands (no PostgreSQL changes).

## Roles and permissions

Each account has roles, and a role grants permissions. A user's permissions in
an account are the union of the roles they hold there. Permissions are plain
names such as `members:invite`; a permission is held or not and has no options.

Every account starts with three roles:

* **Owner** holds every permission in the catalog, including permissions you
  add later. It is locked: it cannot be edited or deleted, and only an owner
  can give it to someone or take it away. An account always keeps at least one
  owner.
* **Admin** manages users and roles.
* **Member** has standard access.

Admins and owners create more roles on the Roles page
(`/dashboard/accounts/<slug>/roles`) and assign them from the Users page
(`/dashboard/accounts/<slug>/users`). A person may not create, edit, give or
take away a role that grants a permission they do not hold. Role changes show
up in open pages without a reload.

On the Users page, `members:lock` lets someone lock or unlock another user's
access to the account if they could give out all of that user's roles. Only
Owner has this permission by default. You cannot lock yourself or an owner,
and you cannot lock or unlock anyone while impersonating.

A locked user keeps their roles and can still sign in and use their other
accounts. Their OAuth tokens for the JSON API cannot enter this account until
unlock. Locking ends their account impersonations and revokes their MCP OAuth
credentials, so their MCP clients must reconnect after unlock. Service accounts
keep working, because they do not belong to a person.

### Adding permissions in your app

A feature module lists the permissions of one area of your product. It
implements `GoodBase.Authorization.Feature`. Every permission name starts with
the feature's `key()` and a colon. `default_roles` is a list of `:admin` and
`:member`; the permission is given to those roles when an account is created.
Owner always holds it.

    defmodule MyApp.Billing.Permissions do
      @behaviour GoodBase.Authorization.Feature

      alias GoodBase.Authorization.Permission

      @impl true
      def key, do: "billing"

      @impl true
      def name, do: "Billing"

      @impl true
      def permissions do
        [
          %Permission{
            name: "billing:view",
            description: "See invoices",
            default_roles: [:admin, :member]
          },
          %Permission{
            name: "billing:refund",
            description: "Refund payments",
            default_roles: []
          }
        ]
      end
    end

List the module under `features:` in your config. The list holds only your
own features: the upstream Members and Roles features are always present, come
first, and must not be listed (doing so raises `ArgumentError`).

    config :goodbase, GoodBase.Authorization,
      features: [MyApp.Billing.Permissions]

An optional upstream app registers its features under
`config :goodbase, :extra_permission_features` instead, a keyword list keyed
by app (analytics adds `analytics:`), so your `features:` list never replaces
them; `key: false` removes one.

The Roles page shows each feature as a group of checkboxes: the upstream
features first, then yours in the order of this list. When the `:goodbase` app
starts, the catalog is checked, and a duplicate name, a name without its feature's prefix or an unknown default role
raises `ArgumentError`. After that, `can?/2` and the other checks raise
`ArgumentError` for a name that is not in the catalog.

### Gating a page and its controls

Put the permission on the LiveView with the `{:require_permission, name}`
hook. It runs after `:load_account_context`, which the account-scoped
`live_session` already uses. A user without the permission is sent to the
account dashboard with an error flash.

    defmodule MyAppWeb.InvoicesLive do
      use MyAppWeb, :live_view

      alias GoodBase.Authorization

      on_mount {GoodBaseWeb.UserAuth, {:require_permission, "billing:view"}}

      # ...

      def render(assigns) do
        ~H"""
        <.button :if={Authorization.can?(@current_scope, "billing:refund")} phx-click="refund">
          Refund
        </.button>
        """
      end
    end

`Authorization.can?(scope, name)` reads the permissions loaded into
`current_scope`, so use it to decide what to show. It is false for `nil` and
for a scope without an account. If a role change removes the page's required
permission while it is open, the page redirects back to the account dashboard.

To reload data when roles change, export `permissions_changed(socket)` from the
LiveView. It receives the socket after `current_scope` was reloaded and
returns the socket. It is optional.

### Guarding a write

A hidden button does not stop a forged event, and `current_scope` can be out of
date. Run the write through `Authorization.permission_transaction/3`. It locks
the account row, checks the permission again from the database, and runs your
function only if the user still holds it.

    def handle_event("refund", %{"id" => id}, socket) do
      result =
        Authorization.permission_transaction(
          socket.assigns.current_scope,
          "billing:refund",
          fn resolved ->
            MyApp.Billing.refund(resolved.account_user.account_id, id)
          end
        )

      case result do
        {:ok, _refund} -> {:noreply, put_flash(socket, :info, "Refunded.")}
        {:error, :unauthorized} -> {:noreply, put_flash(socket, :error, "You are not authorized to do that.")}
        {:error, _reason} -> {:noreply, put_flash(socket, :error, "Could not refund.")}
      end
    end

The permission check says the caller may do the action in this account; the
function must still look the row up within that account, as `refund/2` does
with the account id it is given. A client-supplied id alone could name another
account's row.

The function receives the resolved result (`%{account_user: ..., owner?: ...,
permissions: ...}`) and must return `{:ok, value}` or `{:error, reason}`. On
`{:ok, value}` the transaction commits and returns `{:ok, value}`; on
`{:error, reason}` it rolls back and returns `{:error, reason}`. Every
authorization failure is `{:error, :unauthorized}`. Do not update the account
row inside the function. For a check with no write, `Authorization.authorize/2`
returns `{:ok, resolved}` or `{:error, :unauthorized}`.

### Giving a new permission to existing roles

A new permission reaches Owner at once, because Owner holds the whole catalog.
`default_roles` only applies to accounts created after the permission exists,
so existing Admin and Member roles do not get it. To grant it to them, call
`Authorization.grant_to_template_roles/2` from a data migration in your app.
It takes the template key (`"admin"` or `"member"`) and the permission names,
adds them to every account's role seeded from that template, and skips grants
already held. Run it again safely. It raises `ArgumentError` for `"owner"` and
for a name that is not in the catalog, so the feature module must already be
in the config.

    defmodule MyApp.Repo.Migrations.GrantBillingView do
      use Ecto.Migration

      def up do
        GoodBase.Authorization.grant_to_template_roles("member", ["billing:view"])
      end

      def down, do: :ok
    end

Roles that users created themselves are left alone.

## Notifications

Notifications tell a member about something that happened in an account. Each
one is delivered on two channels: in the app (the bell in the dashboard header
and the Notifications page) and by email. Every kind has a default for each
channel, and each member changes those defaults for themselves, per account, at
`/dashboard/accounts/<slug>/settings/notifications`. Every notification email
links to that page and carries a one-click unsubscribe link for its kind.

* In app is on or off.
* Email is immediately, digest or off.

A digest is one email per account that lists the notifications routed to it
since the last one. Each member sets its schedule on the same settings page,
through `/api/v1/me/notification-digest`, or with `notification-digest` in
the CLI: daily, weekdays or weekly, at a quarter-hour time in their own time
zone. The default is weekdays at 07:00 UTC, and it starts with a member's
first digest notification. A digest's unsubscribe link turns the digest off.
Two PgFlow jobs send digests: `DigestJob` every minute queues the due ones and
`SendDigestJob` sends each. The per-minute job runs on its
[recurring schedule](../docs/workloads.md#recurring-schedules), which is off in
development unless `pg_cron` runs it. Local times use the `tz`
time zone database (`config :elixir, :time_zone_database,
Tz.TimeZoneDatabase`).

Upstream sends three kinds about members: `members:added` (to the person
added), `members:joined` (to members who hold `members:invite`) and
`members:roles_changed` (to the member whose roles changed). Notifications are
kept for 90 days (`retention_days`).

### Adding notifications in your app

A source module declares the kinds of one area of your product and renders
them. It implements `GoodBase.Notifications.Source`. Every kind name starts
with the source's `key()` and a colon. `permission`, when set, is a permission
a member must hold to receive the kind, and the settings page shows the kind
locked to anyone without it.

    defmodule MyApp.Billing.Notifications do
      @behaviour GoodBase.Notifications.Source

      alias GoodBase.Notifications.Kind

      @impl true
      def key, do: "billing"

      @impl true
      def name, do: "Billing"

      @impl true
      def kinds do
        [
          %Kind{
            name: "billing:refunded",
            label: "Payment refunded",
            description: "Someone refunded a payment.",
            permission: "billing:view",
            defaults: %{in_app: :immediate, email: :immediate}
          }
        ]
      end

      @impl true
      def render(%{kind: "billing:refunded", subject_id: id, params: params}, scope) do
        %{
          title: "Invoice #{params["number"]} was refunded",
          body: nil,
          path: "/dashboard/accounts/#{scope.account.slug}/invoices/#{id}"
        }
      end
    end

List the module under `sources:` in your config. The Members source is always
present and must not be listed.

    config :goodbase, GoodBase.Notifications,
      sources: [MyApp.Billing.Notifications]

When the `:goodbase` app starts, the catalog is checked: a duplicate kind, a
name without its source's prefix, a permission that is not in the permission
catalog or an invalid default raises `ArgumentError`.

`render/2` runs every time a notification is listed or emailed, with the
reader's scope, so it shows current names and can re-check access: return
`path: nil` when the reader may no longer open the subject. It must not raise
on `params` an older version of your code stored; if it does, the reader sees
the kind's label. Add `render_email/2` to write the email yourself.

### Sending one

Call `GoodBase.Notifications.notify/4` inside the transaction of the change it
reports, so the notification and its delivery commit or roll back with it.

    Authorization.permission_transaction(scope, "billing:refund", fn resolved ->
      account_id = resolved.account_user.account_id

      with {:ok, invoice} <- MyApp.Billing.refund(account_id, id) do
        # Offer it to everyone; notify/4 keeps those who hold billing:view.
        user_ids = MyApp.Billing.member_user_ids(account_id)

        {:ok, _count} =
          GoodBase.Notifications.notify(account_id, "billing:refunded", user_ids,
            subject: {"invoice", invoice.id},
            params: %{"number" => invoice.number},
            actor_user_id: scope.user.id,
            dedupe_key: "refunded:#{invoice.id}"
          )

        {:ok, invoice}
      end
    end)

`notify/4` skips the actor, users who are not members of the account, users
without the kind's permission and users who turned both channels off. A second
call with the same `dedupe_key` creates nothing for a user who already has
one. `params` are stored as JSON, so use string keys. Each notification keeps
the deliveries its recipient had chosen when it was sent.

## Impersonation

Impersonation lets a person act as another user in the browser, to see and
do exactly what that user can. It comes in two kinds:

* **In an account.** A member who holds `members:impersonate` (Admin and
  Owner by default) starts it with "Impersonate" on the account's Users page.
  They can act only as members whose every role they could give out
  themselves, so only an Owner acts as an Owner, and they act as the target
  only inside that account. Elsewhere, including their own settings, they
  are themselves.
* **Across the installation.** A superadmin starts it from `/admin/users`
  and acts as the user everywhere: their dashboard, every account they
  belong to and their account switcher. Superadmins can't be impersonated.

Either kind needs a login within the last 10 minutes to start, lasts at most
60 minutes, and ends when the person stops it with the ✕ on the "acting as"
chip in the top bar, logs out, logs in as someone else, changes their password, or loses the
right to impersonate that user. Only browser sessions impersonate. OAuth
clients and the CLI act as the person who signed in, and a service account's
credentials act as the service account.

While impersonating, everything the target does is done as the target: their
permissions decide every write, and what they create is theirs. A few things
are refused, because they would outlive the impersonation as the target:
managing service accounts and their credentials, changing the email or password, OAuth consent for an MCP
client, starting another impersonation, and `/admin`.

Each impersonation is a row in `impersonations`, which the session finds
through its login token: who acted as whom, the kind, the account, when it
started and ended, and why (`stopped`, `expired`, `revoked` or `logged_out`).

### Recording what an impersonator did

`scope.user` is the target while impersonating, so your contexts act as the
target with no change. Where a record must name the person at the keyboard,
read `GoodBase.Accounts.Scope.real_user/1`, or `scope.impersonator` for the
whole picture:

    actor_id = GoodBase.Accounts.Scope.real_user(scope).id

Refuse an action that would mint a credential or reach outside the
impersonation with `Scope.impersonating?/1`.

Starting and ending emit `[:goodbase, :impersonation, :start]` and
`[:goodbase, :impersonation, :stop]` telemetry, with `impersonation_id`,
`kind`, `account_id`, `impersonator_user_id`, `target_user_id` and, on
`:stop`, the `reason`. With the audit log on, starts and ends are also
recorded there (see "Audit log"). To act on them yourself, attach a handler,
or store them in the debug log from your application's `start/2`:

    GoodBase.DebugLog.register(
      capture: [[:goodbase, :impersonation, :start], [:goodbase, :impersonation, :stop]]
    )

## OAuth and MCP

Goodbase ships an OAuth 2.1 authorization server and an MCP endpoint, one per
account, at `/accounts/<slug>/mcp`. Claude, Cursor and MCP Inspector
connect to it with OAuth (PKCE, refresh tokens, dynamic client registration,
client ID metadata documents). A token is bound to one user and one account's
MCP URL. It does not work against another account's endpoint, and browser
session cookies are not accepted there.

For new ChatGPT connections, [allow the ChatGPT callbacks](https://github.com/agoodway/goodbase-plugin-chatgpt/blob/main/docs/chatgpt/oauth.md)
before upgrading. Existing grants keep working without this change.

Each account has its own authorization server, whose issuer is the account's
MCP URL. Its metadata is at
`/.well-known/oauth-authorization-server/accounts/<slug>/mcp`, and the
endpoint's protected-resource metadata is at
`/.well-known/oauth-protected-resource/accounts/<slug>/mcp` and
`/accounts/<slug>/mcp/.well-known/oauth-protected-resource`. Its authorize and
token endpoints (`/accounts/<slug>/oauth/authorize`, `/accounts/<slug>/oauth/token`)
bind every request to that account, so a client that does not send the RFC
8707 `resource` parameter still gets a token for that account only. The shared
`/oauth/authorize` and `/oauth/token` still require `resource`. Authorization
responses carry the RFC 9207 `iss` parameter, and the metadata advertises
client ID metadata documents.

Software that runs without a person (scripts, CI, server-to-server agents)
uses a [service account](../docs/service-accounts.md) API key instead:
`Authorization: Bearer sk_sa_...`. The key needs `mcp:read`, `mcp:write` or
both, chosen when it is made at `/dashboard/accounts/<slug>/service-accounts`,
and works only on its own account's endpoint. An access token from the service
account's OAuth client, requested for that endpoint, works the same way. The service account does not need
`mcp:connect` itself, but the account's allowed permissions must include it: an
account limited to a list without `mcp:connect` answers 404 to keys and people
alike. Each tool then checks the service account's permissions. A service account
can also use an [OAuth client](../docs/service-accounts.md#oauth-clients) with the
`client_credentials` grant, and send the short-lived token it gets.

Each member finds the endpoint URL at `/dashboard/accounts/<slug>/mcp` (the
"MCP" item in the sidebar, for members with `mcp:connect`), with setup
snippets for common clients, the server's tools and whether their roles allow
each, and the OAuth clients they connected to that account. Revoking a client
there deletes its remembered consent and revokes its access and refresh
tokens for that account (`GoodBase.Oauth.Grants`), so its next call fails.

A fresh clone answers with one tool, `whoami`, which returns who is calling (the
user's email, or the service account's ID and name), the account's name and slug,
and the granted scopes. Your app adds tools without editing `apps/goodbase` or `apps/goodbase_web`.

Every tool call is checked twice: the token's or key's scope (`mcp:read` or
`mcp:write`; write does not imply read), and the caller's permissions in
that account. For a user these come from their roles. For a service account they
are its assigned permissions that the installation offers to API keys.
A user needs the `mcp:connect` permission to connect at all;
Admin and Member roles have it by default. A user who lacks it gets a 404, the
same as for an account that does not exist. A call the caller may not make is
refused with a JSON-RPC error with code `-32003` that names the missing
permission. Permissions are read on every request, so a role change applies to
the next call without a new token. The endpoint refuses a POST that is not
`application/json` with 415. Every tool is listed in `tools/list`; the check
happens when it is called.

A tool with a `permission:` accepts service accounts. Add
`service_account: false` to its `access` rule to keep it for people. A tool with
`permission: nil` refuses service accounts with `-32003` unless its rule says
`service_account: true`:

    access "list_invoices", scope: :read, permission: "invoices:view"
    access "my_tasks", scope: :read, permission: "tasks:view", service_account: false
    access "server_status", scope: :read, permission: nil, service_account: true

Only tools with an `access` rule run. A call to any other tool, for example one
added to the running server with `Arbor.MCP.Server.add_tool/3`, is refused with
a JSON-RPC error with code `-32602` ("Unknown tool"). A `resources/read` of
anything but a declared MCP Apps view or a `skill://` file (see "Agent
Skills"), and a `resources/directory/read` outside `skill://`, are refused with
`-32002` ("Resource not found"). Any other `resources/` request (except
`resources/list`), and any `prompts/` or `tasks/` request, is refused with
`-32601` ("Method not found"). None
reaches the server, and a batch with a refused member runs none of its
members.

### Connecting MCP Inspector in dev

1. Run `mix setup`, or on an existing database `mix ecto.migrate` and then
   `mix run apps/goodbase/priv/repo/seeds.exs`. The seeds create the
   `mcp:read` and `mcp:write` scopes and, in dev, a loopback client
   (`provision_local_client: true` in `config/dev.exs`). On an existing dev
   database, run the seeds again.
2. Start the server with `mix phx.server` and sign in as a seeded user.
3. Run `npx @modelcontextprotocol/inspector`, choose Streamable HTTP, and enter
   `http://localhost:<port>/accounts/<slug>/mcp`, with the port from
   `just port` or `PORT` and the slug of one of the user's accounts. Use the
   Inspector's OAuth flow: it registers itself, opens the consent screen in the
   browser, and then calls the endpoint with its token.

### Environment variables

Read in `config/runtime.exs`.

* `MCP_ALLOWED_HOSTS`: comma-separated `Host` values the MCP endpoint accepts.
  Unset or blank means any host.
* `MCP_ALLOWED_ORIGINS`: comma-separated `Origin` values the MCP endpoint
  accepts. Unset or blank means no extra origins.
* `OAUTH_INTROSPECTION_CLIENT_ID` and `OAUTH_INTROSPECTION_CLIENT_SECRET`:
  optional. Set both to provision a confidential client that may call
  `/oauth/introspect`, for a separate resource server; the MCP endpoint checks
  tokens itself and does not need it. The id must be a UUID (it is the
  client's primary key). Provisioning returns an error when the id is not a
  UUID or only one of the two is set.
* `OAUTH_EXTRA_DCR_REDIRECTS`: comma-separated redirect URIs dynamic client
  registration accepts, in addition to the upstream list and the user app's
  `extra_dcr_redirects`.
* `OAUTH_DCR_ALLOW_ANY_HTTPS`: `true` lets dynamic client registration accept
  any `https://` redirect URI. It locks the `oauth:dcr_allow_any_https` app
  setting, which superadmins can otherwise turn on at `/admin/settings`.
* `OAUTH_ACCESS_TOKEN_TTL_SECONDS`, `OAUTH_REFRESH_TOKEN_TTL_SECONDS` and
  `OAUTH_SERVICE_TOKEN_TTL_SECONDS`: see [token lifetimes](#token-lifetimes).

In production only:

* `OAUTH_ISSUER`: the app's public URL, with no trailing slash. Defaults to
  `https://<PHX_HOST>`. Tokens are bound to `<issuer>/accounts/<slug>/mcp`, so
  it must be the URL clients connect to. In dev the issuer is built from
  `PHX_HOST`, `PHX_SCHEME` and `PHX_URL_PORT`.
* `OAUTH_PROVISION_LOCAL_CLIENT`: `true` provisions the shared loopback client
  for local tools. Leave it unset in production unless you need it.
* `OAUTH_DCR_INITIAL_ACCESS_TOKEN`: when set, dynamic client registration
  requires this bearer token.
* `OAUTH_RATE_LIMIT_PEPPER`: secret mixed into the keys of the registration
  rate limit. Defaults to `SECRET_KEY_BASE`.

### Token lifetimes

| `config :goodbase, GoodBase.Oauth` | Default | Applies to |
| --- | --- | --- |
| `access_token_ttl_seconds` | 3600 (1 hour) | Access tokens of every client except service accounts |
| `refresh_token_ttl_seconds` | 2592000 (30 days) | Refresh tokens of the same clients |
| `service_token_ttl_seconds` | 900 (15 minutes) | Access tokens of [service accounts](../docs/service-accounts.md#lifetime), which have no refresh token |

Set them in `config/user_app.exs`, or with the environment variables above,
which win. The app does not start with an access or service lifetime under 60
seconds, or a refresh lifetime shorter than the access lifetime. The upper
limits are 24 hours for access and 30 days for refresh. To go higher, also raise
`max_ttl` in `config :boruta, Boruta.Oauth`.

A service lifetime applies from the next start. The other two are stored on each
OAuth client. New clients get them at once, and `GoodBase.Release.migrate/0`
updates the existing ones, including any lifetime edited by hand in the
database. Access tokens already issued keep their expiry. A shorter refresh
lifetime also ends older refresh tokens, so those people sign in again.

### Deploying

The root `app/mix.exs` defines a `goodbase` OTP release that includes every
umbrella app under `apps/`, paired with `app/Dockerfile`,
`app/rel/overlays/bin/{server,migrate}`, and a starter `app/fly.toml`.

Build a release locally with `MIX_ENV=prod mix release goodbase`, or build the
container image with `docker build -t goodbase app/`. On Fly.io, replace
`your-app-name` and `PHX_HOST` in `app/fly.toml`, set `DATABASE_URL` and
`SECRET_KEY_BASE`, and configure [coordinated deployment](../docs/deployment.md) before running `just deploy` from the repository root. See [data migrations](../docs/data-migrations.md) for background work and approvals.

`GoodBase.Release.migrate/0` runs pending migrations across every discovered
Ecto repo (`GoodBase.Release.repos/0`, respecting
`config :goodbase, GoodBase.Release, exclude_repos: [...]`), provisions OAuth
scopes and clients, and runs any configured post-migration hooks:

    /app/bin/migrate
    # or: bin/goodbase eval "GoodBase.Release.migrate()"

Register idempotent post-migration hooks in `config/user_app.exs` (or via
keyword-merged `config :goodbase, :extra_release_tasks` from optional apps).
Each hook runs inside `Ecto.Migrator.with_repo(GoodBase.Repo, ...)` without
starting the full app and must return `:ok` or `{:ok, _}`; any other return
value raises and aborts the deploy:

    config :goodbase, GoodBase.Release,
      post_migrate: [{MyApp.Release, :provision}, {MyApp.Release, :backfill, [:v1]}]

Without a release, run the same function with Mix, without starting the app:

    MIX_ENV=prod mix run --no-start -e "GoodBase.Release.migrate()"

Production requires `DATABASE_URL`, `SECRET_KEY_BASE`, `PHX_HOST`,
`MAILER_ADAPTER`, and (when `goodbase_analytics` is enabled) `GA_API_KEY_SECRET`.
Set `MAILER_ADAPTER=disabled` (the starter default in
`app/fly.toml`) to boot an HTTPS MCP deployment without email secrets; it uses
`Swoosh.Adapters.Logger` with `log_full_email: false` so email bodies and
tokens are never logged. `OAUTH_INTROSPECTION_CLIENT_ID` and `_SECRET` are
optional and only needed if an external resource server calls
`/oauth/introspect`.

To test against cloud agents before deploying,
run `amp orb services ensure` in an Amp orb: `.amp/services.yaml` exposes the
dev server over a public HTTPS portal with `PHX_HOST` wired to the portal host.

Dynamically registered clients that never got a token or a consent pile up.
`GoodBase.Oauth.Registration.prune_unused/0` deletes those older than
`dcr_unused_ttl_seconds` (14 days by default). Upstream does not schedule it; a
product can run it as a periodic job.

The client-registration rate limit keys on the client IP from
`GoodBaseWeb.ClientIP`. Set its `headers:` and `trusted_proxies:` in
`config/user_app.exs` to the proxy actually in front of your deployment, for
example `headers: ["x-forwarded-for"]` or only `"fly-client-ip"` on Fly. A
proxy that passes on a client-supplied copy of a listed header lets a caller
choose their own IP and sidestep the limit.

### Adding tools in your app

Tools live in a `GoodBase.MCP.Tools` component module. Generate one with:

    mix goodbase.gen.mcp_tool list_invoices --app my_app --permission invoices:view

Register component modules in `config/user_app.exs` either directly with
`config :goodbase, GoodBase.MCP, components: [MyApp.MCP.InvoiceTools]` (which
composes onto `DefaultServer` or your custom server at startup), via the
keyword-merged `config :goodbase, :extra_mcp_components, ...` for optional apps,
or inside your own `GoodBase.MCP.Server` module when you want custom server
metadata (`name:`, `version:`, `instructions:`):

    defmodule MyApp.MCP.InvoiceTools do
      use GoodBase.MCP.Tools

      alias GoodBase.MCP.{Context, Result}

      access "list_invoices", scope: :read, permission: "invoices:view"

      tool "list_invoices", "List the account's invoices" do
        annotations(readOnlyHint: true)

        run(fn _args, state ->
          scope = Context.current().scope
          {:ok, Result.ok(%{invoices: MyApp.Invoices.list_invoices(scope)}), state}
        end)
      end

      access "create_invoice", scope: :write, permission: "invoices:create"

      tool "create_invoice", "Create an invoice" do
        param(:amount, :integer, required: true)

        run(fn %{amount: amount}, state ->
          scope = Context.current().scope

          case MyApp.Invoices.create_invoice(scope, %{amount: amount}) do
            {:ok, invoice} -> {:ok, Result.ok(%{id: invoice.id}), state}
            {:error, _reason} -> {:ok, Result.error("Could not create the invoice"), state}
          end
        end)
      end
    end

    defmodule MyApp.MCP.Server do
      use GoodBase.MCP.Server,
        name: "my-app",
        version: "1.0.0",
        instructions: "Work with this account's invoices.",
        components: [MyApp.MCP.InvoiceTools]
    end

    # config/user_app.exs
    config :goodbase, GoodBase.MCP, server: MyApp.MCP.Server

### Superadmin MCP (`/admin/mcp`)

`/admin/mcp` is an optional installation-wide MCP endpoint for superadmins,
with no account in the URL or scope and its own RFC 8707 OAuth binding
(`/admin/oauth/authorize` and `/admin/oauth/token`). Account tokens cannot be
used at `/admin/mcp`, and admin tokens cannot be used at `/accounts/:slug/mcp`.

It answers 404 until `admin_server:` is configured in `config/user_app.exs`.
To turn it on with the built-in admin `whoami` plus account profile, debug log,
workflow, app settings, feature flag, and user tools
(`GoodBase.MCP.AdminTools.AccountProfiles`, `.DebugLog`, `.Workflows`,
`.Settings`, `.FeatureFlags`, `.Users`):

    # config/user_app.exs
    config :goodbase, GoodBase.MCP, admin_server: GoodBase.MCP.DefaultAdminServer

If you keep one of the optional apps with admin tools, each ships its own
ready-to-use `AdminServer` alongside the core admin tools
(`GoodBase.Issues.MCP.AdminServer`, `GoodBase.Support.MCP.AdminServer`, or
`GoodBase.Analytics.MCP.AdminServer`), for example:

    # config/user_app.exs
    config :goodbase, GoodBase.MCP, admin_server: GoodBase.Issues.MCP.AdminServer

To combine multiple optional apps, choose specific components, or add your own
superadmin tools, declare an admin server with `admin: true` and gate every
tool with `superadmin: true` instead of `permission:`:

    defmodule MyApp.MCP.AdminServer do
      use GoodBase.MCP.Server,
        admin: true,
        name: "my-app-admin",
        version: "1.0.0",
        default_tools: true,
        components: [
          GoodBase.Issues.MCP.AdminTools,
          GoodBase.Support.MCP.AdminTools,
          GoodBase.Analytics.MCP.AdminTools,
          MyApp.MCP.AdminTools
        ]
    end

    # config/user_app.exs
    config :goodbase, GoodBase.MCP, admin_server: MyApp.MCP.AdminServer

`default_tools: true` adds the built-in admin tools listed above, before your
own components. Leave it out and list the modules you want to offer fewer of
them. It works only with `admin: true`.

`GoodBase.MCP.Server` always adds `whoami`. The routines tool components (see
"Routines") can sit in `components:` beside your own. Rules for tools:

* Every tool needs one `access` line before it, with `scope:` (`:read` or
  `:write`) and `permission:`. `permission:` is a name from the
  `GoodBase.Authorization` catalog, or `nil` for a tool any connected member may
  call. It is written out so that it is a decision, not an omission.
* `access/2` takes literal values only: a string tool name, an atom scope and a
  string or `nil` permission. Two rules for one tool fail at compile time.
* The permission named in `access` must be in a feature module listed under
  `config :goodbase, GoodBase.Authorization, features: [...]`, as in "Adding
  permissions in your app". Existing roles get it through
  `Authorization.grant_to_template_roles/2`, as described above.
* In a tool, `GoodBase.MCP.Context.current()` returns the account scope and the
  OAuth scopes. It raises outside an MCP request, for example in a process the
  tool spawned. Pass `.scope` to the same context functions your pages call, and
  guard writes with `Authorization.permission_transaction/3`.
* Declare tools and MCP Apps views in components. Other resources, templates
  and prompts need typed `access` rules. Inline server tools fail at startup,
  as does a tool or view with no `access` rule, a rule for a
  tool that does not exist, a tool linked to a view nobody declares, and a
  permission that is not in the catalog. The message names the tool.
* To have `mix format` leave `access` without parentheses, add
  `import_deps: [:goodbase]` to your app's `.formatter.exs`.

### Interactive views (MCP Apps)

Follow the [MCP Apps quickstart](../docs/mcp-apps/README.md) to generate a
standalone browser view with `--interactive`, or serve a static card as below.
[ChatGPT extensions](https://github.com/agoodway/goodbase-plugin-chatgpt/blob/main/docs/chatgpt/README.md) are optional.

Goodbase lists a view only when the client advertises the MCP Apps MIME type
and the caller can read the view. Otherwise, a model-visible tool stays
available without its view link. The server checks explicit reads separately.

Declare the card as a `ui://` resource in a
tools module, give it an `access` rule like a tool's, and link the tool to it:

    access "show_invoice", scope: :read, permission: "invoices:view"

    tool "show_invoice", "Show an invoice" do
      param :id, :string, required: true
      meta %{"ui" => %{"resourceUri" => "ui://invoices/card.html"}}

      run fn %{id: id}, state ->
        invoice = Invoices.get!(GoodBase.MCP.Context.current().scope, id)
        {:ok, GoodBase.MCP.Result.ok(%{total: invoice.total}, %{"invoice" => invoice}), state}
      end
    end

    access "ui://invoices/card.html", scope: :read, permission: "invoices:view"

    resource "ui://invoices/card.html", "Invoice card" do
      mime_type "text/html;profile=mcp-app"
      read fn %{uri: uri}, state -> {:ok, GoodBase.MCP.Result.view(uri, @card_html), state} end
    end

`Result.ok/2` puts the second map in the result's `_meta`, which the host
hands to the card and keeps out of the model's context. The first map is still
the text and structured content, so the tool works in clients that show no
card. `Result.view/3` takes the card's `_meta.ui` policy (`csp`,
`permissions`, `prefersBorder`) as its third argument. Every `resources/read`
of a view checks its scope and permission, like a tool call. The host
sandboxes the HTML; Goodbase does not sanitize it, so build it from trusted
templates.

### Agent Skills

The endpoint can also serve [Agent Skills](https://github.com/modelcontextprotocol/ext-skills):
directories with a `SKILL.md` that teach an agent a workflow, such as how to use
your tools together. Point the config at a directory of them:

    # config/user_app.exs
    config :goodbase, GoodBase.MCP, skills: {:my_app, "priv/skills"}

`skills:` takes a path or `{app, path}` inside that app's directory, which also
works in a release. At boot every skill under it is loaded with
`Arbor.MCP.Skills.load_all/2`; an invalid skill stops the app from starting,
as an invalid server does. Edit a skill and restart to publish the change.
Agents reach them with `skills/list`, `skills/get` and `resources/read` or
`resources/directory/read` of `skill://` URIs. These need the `mcp:read`
scope and no permission, so every member who may connect can read every
skill, and so can every service account with an `mcp:read` credential. Keep account
data out of them.

### Testing your server

Point `config :goodbase, GoodBase.MCP, server:` at your server module in
`config/user_app.exs`, so every environment, test included, serves it. Upstream
tests do not change that setting for you: they install their own fixture
server only while they run. Test your tools the way a client calls them: get a
token through the OAuth flow (or build one as `GoodBaseWeb.OauthFlow` in the
upstream test support does) and POST a JSON-RPC `tools/call` to
`/accounts/<slug>/mcp` with `Authorization: Bearer <token>`. For a tool that
service accounts may call, also test with a key from
`GoodBase.AccountsFixtures.service_account_api_key_fixture/2`.

### Tracing agent calls

Each JSON-RPC message the endpoint authorizes emits `[:goodbase, :mcp,
:request]` telemetry before it runs, with `account_id`, `user_id`,
`client_id`, `service_account_id`, `credential_id`, `method`, `name` (the tool or resource URI), `rpc_id`, and the
OpenTelemetry `gen_ai.conversation.id` and `gen_ai.tool.call.id` an agent sent
in `params._meta`, as `conversation_id` and `tool_call_id`. With the debug log
on, every request (not notifications) is stored there, and its correlation id
is the conversation id, so filtering `/admin/debug-log` by it lists one
conversation's calls. Arguments and results are never stored.

### Redirect URIs for other clients

Dynamic client registration accepts loopback redirects and redirect URIs on an
allowlist (Claude, Cursor, Grok, VS Code, Amp and a few others).
ChatGPT requires an [explicit opt-in](https://github.com/agoodway/goodbase-plugin-chatgpt/blob/main/docs/chatgpt/oauth.md).
Clients that use client ID metadata documents need no entry. To accept more,
append yours; do not restate the upstream list, so entries added upstream
later still apply:

    config :goodbase, GoodBase.Oauth,
      extra_dcr_redirects: ["https://client.example.com/oauth/callback"]

A deployment adds its own with `OAUTH_EXTRA_DCR_REDIRECTS` without a code
change. To let any cloud agent register, turn on "Allow any HTTPS redirect at
registration" at `/admin/settings` (`oauth:dcr_allow_any_https`, or
`OAUTH_DCR_ALLOW_ANY_HTTPS=true`, or `dcr_allow_any_https: true` in config).
It stays off by default: with it on, anyone can register a client that
redirects to a site they control, and only the consent screen stands between
that client and a user's grant.

### Turning it off

Set `enabled: false` in `config/user_app.exs`:

    config :goodbase, GoodBase.MCP, enabled: false

Set it there, not in `runtime.exs`: the routes are decided at compile time. Then recompile (`mix compile --force`). With it
off there are no MCP routes, and no metadata, authorize or token endpoints for
an account's or the admin MCP server. The MCP supervisor does not start.
Remove the sidebar's MCP item too:

    config :goodbase_web, :dashboard_nav, account: [items: [mcp: false]]

The shared OAuth server (`/oauth/*` and `/.well-known/oauth-authorization-server`)
stays, because people and service accounts use it for the JSON API. The seeds and
`GoodBase.Release.migrate/0` still provision its API scopes and clients, without
the MCP scopes.

To remove the OAuth routes too, turn off `GoodBase.Oauth` in the same file and
recompile:

    config :goodbase, GoodBase.Oauth, enabled: false

Provisioning then does nothing. The OAuth tables and migrations stay. People lose
access to the API: see [JSON API](#json-api).

## Routines

[Routines](https://github.com/agoodway/goodbase-plugin-routines) is a standalone Mix dependency in development. See the plugin README for configuration and the [host guide](docs/plugins.md) for admission.

## Encryption at rest (vault)

`GoodBase.Vault` encrypts secrets that core, the optional apps, plugins and
your app store in the database, such as webhook signing secrets. Every value
belongs to a namespace, such as `"webhooks.signing_secrets"`, and each
namespace has its own keyring: one active key that encrypts, plus any
decrypt-only keys kept during a rotation. Values use AES-256-GCM, and each
stored value names the key that wrote it. The vault never stores or reads
plain text in place of a ciphertext.

Namespaces are declared in code. Webhooks declares
`"webhooks.signing_secrets"` and requires it when webhooks is on. Analytics
declares `"analytics.connector_credentials"` for GoodAnalytics connector
credentials; saving one without a key raises and stores nothing. To declare
your own, see "Encryption at rest" in [extensibility-platform.md](docs/extensibility-platform.md#encryption-at-rest).

### Environment variables

Each variable holds a base64-encoded 32-byte key. Generate one with
`openssl rand -base64 32`. The vault reads them when the app starts.

* `GOODBASE_VAULT_KEY`: the root key. Each namespace gets its own key derived
  from it with HKDF-SHA256, so one variable covers every namespace.
* `GOODBASE_VAULT_KEY_PREVIOUS`: the previous root key, set only during a
  rotation. Its derived keys decrypt but never encrypt. It is ignored while
  `GOODBASE_VAULT_KEY` is unset.
* `GOODBASE_VAULT_KEY_<NS>` and `GOODBASE_VAULT_KEY_<NS>_PREVIOUS`: a key for
  one namespace. `<NS>` is the namespace ID in upper case with `.` written as
  `__` and `-` as `_`, so `webhooks.signing_secrets` reads
  `GOODBASE_VAULT_KEY_WEBHOOKS__SIGNING_SECRETS`.

A namespace takes its active key from the first of these that has one:
dev and test config (`config :goodbase, GoodBase.Vault, namespaces:`, or an
optional app's entry under `config :goodbase, :extra_vault_ciphers`), the
namespace's own `GOODBASE_VAULT_KEY_<NS>`, the key derived from
`GOODBASE_VAULT_KEY`, then a custom key source the namespace declares. Keys
from the later ones still decrypt. Setting `GOODBASE_VAULT_KEY_<NS>` on a
namespace that already has data under the derived key therefore makes the new
key active and keeps the derived key for reads, until you re-encrypt.

`dev.exs` and `test.exs` set fixed keys for the upstream namespaces, so you set
no variables locally. Your own namespaces need keys in
`config/user_app.dev.exs` and `config/user_app.test.exs`, and those files list
only your namespaces; the upstream keys stay in place.

### Derived or dedicated keys

Namespaces use a key derived from `GOODBASE_VAULT_KEY` by default. A namespace
declared with `key: :dedicated` ignores the derived key and needs its own
`GOODBASE_VAULT_KEY_<NS>` (or a custom key source). Choose `:dedicated` when
the namespace must be rotated or revoked on its own schedule, or when the
people or systems that hold `GOODBASE_VAULT_KEY` must not be able to read it.
Rotating `GOODBASE_VAULT_KEY` rotates every derived namespace at once.

### Boot

The vault resolves every keyring when the app starts and refuses to start,
listing every problem at once, when:

* a required namespace has no active key;
* a key variable is set but is not a base64-encoded 32-byte value;
* a valid key is not the key that wrote the namespace's data.

Errors and logs name namespaces and variables, never key values or plain text.
A namespace that is not required may have no key. Reading or writing its
values then raises `GoodBase.Vault.NoKeyError`.

### Wrong-key check

The `vault_key_checks` table holds, per namespace, a known value encrypted
with each key that has been active. At boot, every configured key must
decrypt its own row, and a namespace with rows must have a row for at least
one configured key. So a typo in `GOODBASE_VAULT_KEY`, or a freshly generated
key on a database that already holds data, stops boot instead of writing new
values under a key nothing else can read. The check is skipped when the table
does not exist yet, before `mix ecto.migrate`.

When the old key is truly gone and you accept that its data is unreadable, for
example after restoring a database whose key was lost, record the current key
as the namespace's key:

    mix goodbase.vault.accept_key webhooks.signing_secrets

Values written by the old key stay unreadable. Never generate a new key to make
boot pass. Restore the old key instead.

### Rotating a key

1. Move the current key to the `_PREVIOUS` variable: `GOODBASE_VAULT_KEY` to
   `GOODBASE_VAULT_KEY_PREVIOUS`, or `GOODBASE_VAULT_KEY_<NS>` to
   `GOODBASE_VAULT_KEY_<NS>_PREVIOUS`.
2. Set the new key (`openssl rand -base64 32`) on every node.
3. Deploy. New values use the new key; old values still decrypt.
4. Re-encrypt the stored values onto the new key. Run it until it rewrites
   nothing:

        bin/goodbase eval "GoodBase.Release.vault_reencrypt()"
        bin/goodbase eval 'GoodBase.Release.vault_reencrypt("webhooks.signing_secrets")'

   With Mix, run `mix goodbase.vault.reencrypt` (add
   `--namespace webhooks.signing_secrets` for one namespace).
5. Check the counts per key ID:

        bin/goodbase eval "GoodBase.Release.vault_status()"

   or `mix goodbase.vault.status`. Each namespace must show only its active
   key and no `:unknown` values.
6. Unset the `_PREVIOUS` variable and deploy again.

If you set a new key without moving the old one to `_PREVIOUS`, the wrong-key
check stops boot. Re-encryption and status cover the namespaces that declare
what to re-encrypt. Re-encryption walks rows in batches of 500 and only
overwrites a value that has not changed since it was read, so it is safe while
the app runs. It leaves values whose key is not in the keyring alone and logs
how many there were.

### Trust model

Namespaces give each owner its own key and keep one owner's values from
decrypting as another's. They are not a security boundary inside the BEAM:
any code running in the release, including every plugin, can call
`GoodBase.Vault.decrypt/2` on any namespace. Admit only plugins you trust
with every secret the app stores.

## Webhooks

`apps/goodbase_webhooks` is optional. It delivers your app's events to each
account's HTTPS endpoints, signed per [Standard Webhooks](https://www.standardwebhooks.com),
with retries, a delivery log and redelivery. Accounts manage endpoints from a
settings page, the JSON API and MCP tools. You declare event types and call
`emit`; you write no delivery code.

### Turning it on

Nothing is exposed until you turn it on. Put these lines in
`config/user_app.exs`, with your own sources (`config/config.exs` has them
commented out):

    config :goodbase, GoodBase.Authorization, features: [GoodBase.Webhooks.Permissions]
    config :goodbase, GoodBase.Notifications, sources: [GoodBase.Webhooks.NotificationSource]
    config :goodbase_webhooks, GoodBase.Webhooks, sources: [MyApp.Webhooks.Orders]

plus the `dashboard_nav` item under them. A later `features:` or `sources:`
line replaces an earlier one, so add these modules to the lists you already
have. Webhooks stores signing secrets in the vault namespace
`"webhooks.signing_secrets"`. In production, set `GOODBASE_VAULT_KEY`
(`openssl rand -base64 32`); with webhooks on, a release without a key for
that namespace refuses to start. Dev and test use fixed keys from `dev.exs`
and `test.exs`. See [Encryption at rest (vault)](#encryption-at-rest-vault).

Then mount the routes in your routers:

    # MyAppWeb.Router (use GoodBaseWeb.BrowserRouter)
    import GoodBaseWeb.Webhooks.Routes

    account_scope MyAppWeb do
      webhook_routes()
    end

    # MyAppWeb.ApiRouter (use GoodBaseWeb.ApiRouter), at the top level
    import GoodBaseWeb.Webhooks.Routes
    webhook_api_routes()

A product with no routers yet needs only those lines inside a module that uses
`GoodBaseWeb.BrowserRouter` or `GoodBaseWeb.ApiRouter`, named in
`config :goodbase_web, :browser_router` and `:api_router`. The settings page is
at `/dashboard/accounts/<slug>/webhooks`. Mounting API routes without the
feature in the catalog stops the app at boot with the missing permission's name.

| Permission | Default roles | Allows |
|------------|---------------|--------|
| `webhooks:view` | Admin | Seeing endpoints, event types and deliveries |
| `webhooks:manage` | Admin | Creating, changing and deleting endpoints, revealing and rotating secrets, test sends and redelivery |

Accounts created before you turned it on get the permissions from a data
migration in your app (see "Giving a new permission to existing roles"):

    def up do
      GoodBase.Authorization.grant_to_template_roles("admin", ["webhooks:view", "webhooks:manage"])
    end

### Declaring event types

A source module in your app names a group of event types. Each type has a
sample, which test sends deliver and the event type list shows:

    defmodule MyApp.Webhooks.Orders do
      @behaviour GoodBase.Webhooks.Source
      alias GoodBase.Webhooks.EventType

      def key, do: "orders"
      def name, do: "Orders"

      def types do
        [
          %EventType{
            name: "orders:paid",
            label: "Order paid",
            description: "An order's payment succeeded.",
            sample: %{"order_id" => "ord_123", "total_cents" => 4200}
          }
        ]
      end
    end

Type names start with the source's key and a colon. The app checks the catalog
at boot and refuses to start on a duplicate name or a name outside its source.
An endpoint subscribes to exact names, or to a whole source as `"orders:*"`.
`GoodBase.Webhooks.Example` is on in dev and test, so a fresh clone can send
`example:ping` from the page.

### Emitting

Call `GoodBase.Webhooks.emit/4` inside the transaction of the change it reports,
so a rollback sends nothing:

    Repo.transaction(fn ->
      order = Repo.update!(Order.paid_changeset(order))
      {:ok, _} = GoodBase.Webhooks.emit(order.account_id, "orders:paid", %{"order_id" => order.id})
      order
    end)

`data` is a string-keyed map. A type outside the catalog raises, and a body
over 256 KB returns `{:error, :payload_too_large}`. With no subscribed endpoint,
`emit` writes nothing and returns `{:ok, nil}`.

### What a receiver gets

Each delivery is a `POST` with this JSON body, sent byte for byte the same on
every attempt:

    {"id": "<event id>", "type": "orders:paid", "occurred_at": "2026-12-10T09:00:00Z",
     "account": "<account slug>", "data": {"order_id": "ord_123"}}

and these headers: `webhook-id` (the event id), `webhook-timestamp` (Unix
seconds), `webhook-signature` and `content-type: application/json`. Receivers
should deduplicate on `webhook-id` and not rely on order.

The signature is `v1,` and the base64 HMAC-SHA256 of
`"<webhook-id>.<webhook-timestamp>.<body>"`, keyed by the base64 part of the
`whsec_` secret. During a rotation the header holds two signatures separated by
a space; accept either. In Elixir:

    def verify?(conn, raw_body, "whsec_" <> secret) do
      [id] = Plug.Conn.get_req_header(conn, "webhook-id")
      [timestamp] = Plug.Conn.get_req_header(conn, "webhook-timestamp")
      [header] = Plug.Conn.get_req_header(conn, "webhook-signature")

      expected =
        :crypto.mac(:hmac, :sha256, Base.decode64!(secret), "#{id}.#{timestamp}.#{raw_body}")
        |> Base.encode64()

      header
      |> String.split(" ")
      |> Enum.any?(&Plug.Crypto.secure_compare(&1, "v1," <> expected))
    end

Also reject a timestamp more than a few minutes old. The
[Standard Webhooks libraries](https://github.com/standard-webhooks/standard-webhooks/tree/main/libraries)
do all of this in most languages.

### Retries and disabling

A 2xx succeeds. Anything else, a redirect or a timeout is retried after about
5 seconds, 5 minutes, 30 minutes, 2 hours, 5 hours, 10 hours and 10 hours,
then the delivery fails after its eighth attempt. A longer `Retry-After` wins,
up to 10 hours. Each endpoint retries on its own, so a failing endpoint never
delays another.

An endpoint that answers 410, or has failed every delivery for 5 days, is
turned off and members with `webhooks:manage` are notified. Turning it back on
sends its pending deliveries at once. Any delivery can be redelivered from the
log, the API or MCP. Events older than 30 days are deleted with their
deliveries (`retention_days:` in the `GoodBase.Webhooks` config).

Endpoint URLs must be public HTTPS. Private, loopback, link-local and metadata
addresses are refused when the URL is saved and again, after DNS, when each
request is sent. Dev and test allow `localhost` through `allow_hosts:`.

### API and MCP tools

Once mounted, `/api/v1` has twelve operations tagged Webhooks in the OpenAPI
document: event types, endpoints (list, get, create, update, delete, secret,
rotate, test) and deliveries (list, get, redeliver). Revealing a secret needs
`api:write`. Service accounts can use these operations with `webhooks:view` and
`webhooks:manage`, once you add those names to `external_permissions`. A key of a
service account with `webhooks:manage` can reveal and rotate signing secrets, so
if one leaks, revoke it and rotate the endpoints' secrets too. The CLI wraps them as `webhook-endpoints`,
`webhook-deliveries` and `webhook-event-types`.

For MCP, add `GoodBase.Webhooks.MCP.EndpointTools` and
`GoodBase.Webhooks.MCP.DeliveryTools`, or only the second for an agent that may
read and redeliver but not change endpoints, to your server's `components:`. With
no server of your own, point `config :goodbase, GoodBase.MCP, server:` at
`GoodBase.Webhooks.MCP.Server`. `create_webhook_endpoint` returns the new
secret once; no other tool returns a secret.

### Rotating keys

An endpoint's signing secret rotates from its page, the API or MCP. The old
secret keeps signing next to the new one for 24 hours, so receivers can switch
without missing events.

The key that encrypts secrets at rest is a vault key. Rotate it with the
vault's [rotation steps](#rotating-a-key), using
`GoodBase.Release.vault_reencrypt("webhooks.signing_secrets")` or
`mix goodbase.vault.reencrypt --namespace webhooks.signing_secrets`. To try
it in dev, set the namespace's `ciphers:` in `config/user_app.dev.exs` with
the new key first and the key from `dev.exs` after it, then run the Mix task.

### Inbound webhooks

`apps/goodbase_webhooks` also receives webhooks from external services,
independently of outbound webhooks. Superadmins manage installation-wide
endpoints at `/admin/inbound-webhooks` and `/api/v1/admin/inbound-webhooks/*`;
each endpoint gets an opaque URL (`/webhooks/in/whin_<random>`) and an
encrypted signing secret (either generated or pasted from an external provider).

Turn it on in `config/user_app.exs`:

    config :goodbase_webhooks, GoodBase.Webhooks.Inbound,
      handlers: [MyApp.Webhooks.Resend]

    config :goodbase_web, :webhook_receiver_plug, GoodBaseWeb.Webhooks.Inbound.Plug

    config :goodbase_web, :admin_nav,
      system: [
        items: [
          inbound_webhooks: [label: "Inbound webhooks", path: "/admin/inbound-webhooks"]
        ]
      ]

and mount the route macros in your routers:

    # MyAppWeb.Router
    account_scope MyAppWeb do
      account_inbound_webhook_routes()
      webhook_routes()
    end

    admin_scope MyAppWeb.Admin do
      inbound_webhook_admin_routes()
    end

    # MyAppWeb.ApiRouter
    inbound_webhook_api_routes()
    account_inbound_webhook_api_routes()

To enable account-scoped inbound receivers at
`/dashboard/accounts/<slug>/webhooks/inbound` and `/api/v1/inbound-webhooks/*`,
add `GoodBase.Webhooks.Inbound.Permissions` to
`config :goodbase, GoodBase.Authorization, features: [...]` (granting
`inbound_webhooks:view` and `inbound_webhooks:manage` to Owner and Admin by
default, never Member), opt handlers in with `scope: :account` or `scope: :both`
(omitted `scope:` defaults to `:installation`), and add the dashboard sidebar
item. Mount `account_inbound_webhook_routes()` before `webhook_routes()` when
both are present so `/webhooks/inbound` matches ahead of `/webhooks/:id`.
Account-capable handlers must scope their domain lookups and writes to
`event.account_id`, including on replay. The CLI exposes
`account-inbound-webhook-handlers`, `account-inbound-webhook-endpoints`, and
`account-inbound-webhook-events` alongside the existing superadmin commands.
`account-inbound-webhook-endpoints` also has `grants`, `bind` and
`revoke-grant` for action endpoints (see below).

Write one handler module per integration. Everything integration-specific lives
there:

    defmodule MyApp.Webhooks.Resend do
      use GoodBase.Webhooks.Inbound.Handler,
        key: "resend",
        name: "Resend",
        description: "Email delivery and bounce events."

      @impl true
      def handle_event(%{event_type: "email.bounced", payload: payload}) do
        MyApp.Mail.mark_bounced(payload["data"]["to"])
        :ok
      end

      def handle_event(_event), do: :ignore
    end

`verifier:` defaults to `:standard_webhooks`. Built-in options are
`:standard_webhooks`, `{:hmac_sha256, header: "...", prefix: "...", encoding: :hex | :base64, timestamp_header: "..."}`,
`:bearer`, `{:header_secret, header: "..."}`, `:custom` (implement `verify/3`),
and `:configurable` (superadmin picks a built-in verifier per endpoint in the
UI or API). Optional callbacks `extract_metadata/2` and `handle_challenge/3`
let a handler extract custom event IDs/types or answer synchronous handshake
probes before queueing.

Accepted requests are stored in `inbound_webhook_events` with atomic
`(endpoint_id, external_id)` deduplication, sensitive headers stripped, and
processed asynchronously by `ProcessJob` with backoff retries and manual replay.
Rejected requests (bad signature, stale timestamp, disabled or unknown token,
oversized body, rate-limited) write nothing to Postgres and emit
`[:goodbase_webhooks, :inbound, :rejected]` telemetry to `/admin/debug-log`.
Rate limits use `:inbound_webhook_ip` (300/min) and `:inbound_webhook_endpoint`
(120/min) under `GoodBase.RateLimit` and can be overridden in config.

### Jido actions as inbound handlers

A Jido action can be an inbound handler without a second module. Add
`use GoodBase.Webhooks.Inbound.Action` after `use Jido.Action` and register the
module in `handlers:` like any other handler:

    defmodule MyApp.Webhooks.CreateContact do
      use Jido.Action,
        name: "create_contact",
        description: "Create a contact",
        schema: [
          email: [type: :string, required: true],
          name: [type: :string, required: true]
        ]

      use GoodBase.Webhooks.Inbound.Action,
        key: "create_contact",
        scope: :account,
        verifier: :bearer,
        permissions: ["contacts:create"]

      @impl Jido.Action
      def run(params, context) do
        MyApp.Contacts.create(context.scope, params)
      end
    end

Webhooks does not depend on Jido. A product that registers an action adds
`{:jido_action, "~> 2.4"}` to its own app (Routines already brings it). Products
that only use `Inbound.Handler` modules need neither Jido nor Routines.

**Input.** By default the action receives the top-level JSON fields its schema
declares, under the schema's own key types; undeclared fields are dropped and
absent ones stay absent, so Jido applies defaults and required checks. The body
must be a JSON object. `schema: []` receives `%{}`. Catalog validation at
startup rejects actions without a description, and schemas Goodbase cannot map
safely: wildcard keys, top-level unions, opaque schemas, plain JSON Schema maps,
and keys declared both as atom and string. A transform does not make such a
schema acceptable.

When the provider's payload has another shape, add `transform/1` to the same
module. It receives the stored event and returns `{:ok, params}`, `:ignore` or
`{:error, reason}`:

    @impl GoodBase.Webhooks.Inbound.Action
    def transform(%{event_type: "contact.created", payload: %{"properties" => fields}})
        when is_map(fields) do
      {:ok, %{email: fields["email"], name: fields["fullName"]}}
    end

    def transform(%{event_type: "contact.created"}), do: {:error, :invalid_contact}
    def transform(_event), do: :ignore

The result may hold only declared keys, in their declared types; anything else
fails the event permanently. Keep transforms free of writes and external calls:
retries and replays run the current transform against the original payload.

**Identity.** The endpoint, never the payload, decides whose authority the
action uses:

- An account action runs as a service account in the endpoint's account, with
  `context.scope` for that identity limited to the action's `permissions:`.
  List only service-safe permissions: each must be in the permission catalog
  and in `config :goodbase, GoodBase.ServiceAccounts, safe_permissions: [...]`,
  and the account action must have at least one. `external_permissions` does not
  apply here. It covers only requests with an API key. Register the execution
  resolver so attempts can load that scope:

      config :goodbase, GoodBase.ServiceAccounts,
        resolvers: [inbound_webhooks: GoodBase.Webhooks.Inbound.ExecutionResolver]

- An installation action (`scope: :installation`, no `permissions:`) runs with
  `context.scope` set to `nil`. Configuring its endpoint grants the superadmin's
  privileges to nothing.

Both get `context.webhook` with `event_id`, `endpoint_id`, `external_id`,
`event_type` and `received_at`. Actions shared with other callers must work
without it.

**Grants.** Creating an account action endpoint requires `service_account_id`
and binds a grant: an immutable record of the service account, its generation
and the action's permissions. The member needs `inbound_webhooks:manage`,
`service_accounts:view`, `service_accounts:delegate` and every permission the
action declares, and the service account must hold them too. An endpoint can be
turned on only with an unrevoked current grant. Each accepted event keeps the
grant it arrived under, and every attempt, including replay, re-checks that
grant: changing the endpoint to another service account affects only new
deliveries, and earlier events never run as the new identity. Revoking a grant
needs a reason and cannot be undone; revoking the current one also turns the
endpoint off. Events under a revoked grant fail instead of retrying, and replay
refuses them. Revealing or rotating the endpoint secret and replaying an event
need the same delegation rights as binding. The endpoint page and the API
(`GET`/`POST /api/v1/inbound-webhooks/endpoints/:id/grants`,
`POST .../grants/:grant_id/revoke`) show and change grants.

**Retries and effects.** Webhooks owns retries: the action runs with Jido's
retries and timeout off, and Jido directives are refused. Invalid input,
authorization failures and stale grants fail permanently; other errors back off
and retry. Deduplication does not make effects exactly-once, because a worker
can stop after a write and before recording success. Make writes idempotent,
for example keyed on `context.webhook.event_id`.

**Keys and MCP.** The handler `key` names the integration on stored endpoints
and events. Give a new action a new key: repurposing a legacy handler's key
would run the action against that handler's retained events, which were
accepted without a grant and fail. Registering an inbound action does not
expose it over MCP. Routines discovers actions only under its configured
`Actions` namespaces, so keep webhook-only actions outside them, and an MCP
caller never inherits an endpoint's identity.

### Removing it

Delete `apps/goodbase_webhooks`, remove the config and router lines that name
it (in `config.exs`, `user_app.exs`, `dev.exs` and `test.exs`, and your
routers),
delete `clients/cli/src/commands/webhooks.rs`, its `help/webhook-*.txt`,
`help/inbound-webhook-*.txt`, and `help/account-inbound-webhook-*.txt` files
and its two lines in `commands.rs`, then run `mix deps.unlock --unused`. The
other apps do not name it. Without the app, `config.exs` no longer registers
the `"webhooks.signing_secrets"` vault namespace, so no key is needed for it.
An existing database keeps the webhook tables and their `vault_key_checks`
rows, which does no harm.

## Analytics

`apps/goodbase_analytics` is optional. It records page views and events on
every page with [GoodAnalytics](https://github.com/agoodway/goodanalytics),
which keeps visitors, sessions and events in Postgres, in the
`good_analytics` schema. Nothing is sent to a third party.

GoodAnalytics files everything under a workspace, a UUID. All traffic on the
app's pages goes into the app workspace, `GoodBase.Analytics.app_workspace_id/0`.
An account's workspace ID is the account's ID.

It plugs into every page through `goodbase_web`'s config hooks, set in
`config/config.exs`:

| Hook | What it adds |
|------|--------------|
| `:browser_plugs` | GoodAnalytics' tracking plug: the visitor cookies and the traffic source. `referrer_policy: false` keeps the app's own `strict-origin-when-cross-origin` |
| `:root_head` | The browser client, which records a page view on load and on every LiveView navigation |
| `:pre_parser_plugs` | The client's endpoint at `/ga/t`, and its scripts at `/ga/js` |
| `:extra_browser_routers`, `:admin_nav`, `:dashboard_nav`, `:extra_permission_features` | The reports at `/admin/analytics` and `/dashboard/accounts/<slug>/analytics`, their nav items, and `analytics:view` |

The endpoint always records into the app workspace. It never reads the
`workspace_id` a payload names, so a page cannot write into another
workspace.

Visitors become users at sign-up and log-in. `GoodBase.Analytics.Identity`
handles two telemetry events, which your app can handle too:
`[:goodbase, :accounts, :user_registered]` records a `lead` for the new
user, and `[:goodbase_web, :user_auth, :logged_in]` identifies the visitor
the browser's tracking cookies name as the user. GoodAnalytics then merges
the two, so the page views before sign-up, and the source that brought the
visitor, belong to the user.

An account's workspace holds a second copy of what its members do on its
pages. `GoodBase.AnalyticsWeb.AccountTracking`, an `:account_on_mount`
hook, records each account page view there, LiveView navigations included,
on the server. The account sees its members' activity, and the app
workspace still holds every view once.

Custom events go to the app workspace and, from an account page, to the
account's. Record one three ways:

* From server code, with `GoodBase.Analytics.track/4`:

      GoodBase.Analytics.track(scope, "report_exported", %{"format" => "csv"})

* From an account page's template, by pushing `analytics:track`. `name` is
  the event's name and the other values its properties; the account hook
  handles it, so the LiveView needs no code:

      <.button phx-click={JS.push("analytics:track", value: %{name: "report_exported", format: "csv"})}>

* From any page's JavaScript, with the browser client:

      GoodAnalytics.track("custom", {event_name: "chart_zoomed", properties: {range: "7d"}})

  The account's copy is made only for a signed-in member of the account the
  page's URL names.

Event names and properties from a browser get GoodAnalytics' limits: a name
of up to 100 bytes, and up to 50 properties with scalar values. A failure
to record is logged without failing the page or the caller.

Nothing is recorded anywhere for a session that impersonates a user: its
pages leave the browser client out, `/ga/t` answers its requests with `204`
and records nothing (for a tab that loaded the client before the
impersonation began), and the server records nothing for it. Support work
is not the user's activity.

### Reports

Superadmins see the app workspace's report at `/admin/analytics`: visitors,
page views, sessions, engagement, a chart per day (per week over 90 days),
and the top sources, entry pages, devices, countries and custom events. Days
are UTC days. The page comes from the app's own browser router,
`GoodBase.AnalyticsWeb.Router` (see `GoodBaseWeb.BrowserRouter`).

Each account's report is at `/dashboard/accounts/<slug>/analytics`, for
members who hold `analytics:view`; Admin holds it by default, and a migration
grants it to the Admin role of accounts made before it. The account report
leaves out sources, since members arrive from inside the app, and engaged
sessions and session length, since the account's copy records no engagement
pings. It shows aggregates only, never what one member did.

The report is a LiveComponent, `GoodBase.AnalyticsWeb.Report`, so any page
can show it for a workspace, with `sections` naming what to show:

    <.live_component
      module={GoodBase.AnalyticsWeb.Report}
      id="analytics-report"
      workspace_id={GoodBase.Analytics.app_workspace_id()}
    />

It draws with `bar_chart/1` and `bar_list/1` from `GoodBaseWeb.Components.Charts`,
which any page can use for its own numbers.

### Setting it up

`mix setup` runs the migration that creates its tables. GoodAnalytics parses
browsers and devices with user agent databases; download them once with
`mix ua_inspector.download --force`, or every visit reads as an unknown
device. They go in `_build`, so download them in the build that makes a
release. Production needs `GA_API_KEY_SECRET`, which signs GoodAnalytics'
referral cookie; generate one with `mix phx.gen.secret`.

When an update to GoodAnalytics changes its schema, add a migration to
`apps/goodbase_analytics/priv/repo/migrations` that calls
`GoodAnalytics.Migration.up()` again. It applies only the versions the
database lacks.

### Removing it

Delete `apps/goodbase_analytics`, remove the config lines that name
`good_analytics`, `goodbase_analytics`, `ua_inspector` or
`GoodBase.AnalyticsWeb`, and the `analytics:` entries of `goodbase_web`'s
hooks (in `config.exs`, `dev.exs`, `test.exs` and `runtime.exs`), then run `mix deps.unlock --unused`. An existing database
keeps the `good_analytics` schema, which does no harm.

## JSON API

The API lives under `/api/v1` and takes a bearer token:
`Authorization: Bearer <token>`. The OpenAPI document is served at
`/api/v1/openapi`, and Swagger UI at `/api/v1/docs`.

| Caller | Token | Account |
| --- | --- | --- |
| A person | OAuth access token, from the web app, `goodbase login` or your own client | `X-Goodbase-Account: <slug>` on every account route |
| Software | Service account API key (`sk_sa_...`), made at `/dashboard/accounts/<slug>/service-accounts` | Its own. Sending `X-Goodbase-Account` answers 400 |
| Software, with short-lived tokens | OAuth access token from a service account's OAuth client, through `POST /oauth/token` with `grant_type=client_credentials` | Its own, as with a key |
| Installation admin | Admin API key (`sk_adm_...`), made at `/admin/api-keys` | `X-Goodbase-Account: <slug>`, on routes that allow it |

There are no API keys for people, so people need `GoodBase.Oauth`, which is on
by default. With `config :goodbase, GoodBase.Oauth, enabled: false`, a person's
token answers 401 on the JSON API, the MCP endpoints and PgRest, and people
cannot use the CLI's sign-in, the web, desktop and iOS clients, the API socket,
Realtime or Runtime production reads. Service accounts cannot use OAuth clients
then. Service account and admin keys keep working. See
[Service accounts](../docs/service-accounts.md) for creating one, its keys and
OAuth clients, its permissions, and what suspending it does.

Access works as it does for MCP tools. A request passes two checks:

* **The token's scopes.** A token holds `api:read`, `api:write` or both. Write
  does not imply read. A service account key may also hold `mcp:read` and
  `mcp:write`, for the account's MCP endpoint (see "OAuth and MCP"); those grant
  nothing here.
* **The caller's permissions.** A person's roles are resolved on every request.
  A service account has the permissions assigned to it that are also in
  `external_permissions`. Someone who loses a permission loses it in the API at
  once, and a permission added to a service account works at once with its
  existing keys and tokens.

An unknown, expired or revoked token answers 401, and so does a key whose service
account or account is suspended. When the database cannot be reached the API
answers 503, so a client should retry and keep its token.

Each action declares which scope and which permission it needs with `access`,
and the spec lists both under `x-access`.

A fresh clone answers `GET /api/v1/me`, which tells the caller who they are, and
the upstream routes listed in the spec. Your app adds routes without editing
`apps/goodbase` or `apps/goodbase_web`.

### Adding routes in your app

Your API routes live in your own router, and `config` names it. The upstream
router sends every `/api/v1` request that none of its own routes takes to
yours, after its `:api` pipeline has run (JSON only, CORS, the OpenAPI spec).
`use GoodBaseWeb.ApiRouter` gives your router the `:api_authenticated`
pipeline the upstream routes use. It checks the token; the controller decides
what the caller may do.

    defmodule MyAppWeb.ApiRouter do
      use GoodBaseWeb.ApiRouter

      scope "/api/v1", MyAppWeb.Api do
        pipe_through :api_authenticated

        get "/invoices", InvoiceController, :index
        post "/invoices", InvoiceController, :create
      end
    end

    # config/user_app.exs
    config :goodbase_web, :api_router, MyAppWeb.ApiRouter

A controller declares who may call each action with `access`, and each
action with `operation`, so it appears in the spec. It hands errors to the
upstream fallback controller. `GoodBaseWeb.Api.V1.MeController` is the
reference.

    defmodule MyAppWeb.Api.InvoiceController do
      use GoodBaseWeb, :controller
      use OpenApiSpex.ControllerSpecs
      use GoodBaseWeb.ApiAccess

      alias GoodBaseWeb.Schemas.ErrorResponse
      alias MyAppWeb.Schemas.{InvoiceParams, InvoiceResponse, InvoiceListResponse}

      action_fallback GoodBaseWeb.FallbackController

      tags(["Invoices"])

      access :index, scope: :read, permission: "invoices:view"
      access :create, scope: :write, permission: "invoices:create"

      operation(:index,
        summary: "List invoices",
        responses: [
          ok: {"The account's invoices", "application/json", InvoiceListResponse},
          unauthorized: {"Missing or invalid credential", "application/json", ErrorResponse}
        ]
      )

      def index(conn, _params) do
        invoices = MyApp.Invoices.list_invoices(conn.assigns.current_scope)
        json(conn, %{data: Enum.map(invoices, &%{id: &1.id, amount: &1.amount})})
      end

      operation(:create,
        summary: "Create an invoice",
        request_body: {"The invoice", "application/json", InvoiceParams},
        responses: [
          created: {"The invoice", "application/json", InvoiceResponse},
          forbidden: {"A token without api:write, or a missing permission", "application/json",
           ErrorResponse}
        ]
      )

      def create(conn, params) do
        with {:ok, invoice} <- MyApp.Invoices.create_invoice(conn.assigns.current_scope, params) do
          conn
          |> put_status(:created)
          |> json(%{data: %{id: invoice.id, amount: invoice.amount}})
        end
      end
    end

`InvoiceParams`, `InvoiceResponse` and `InvoiceListResponse` are
`OpenApiSpex.schema/1` modules in your app, like those in
`GoodBaseWeb.Schemas`. Return `{:error, :not_found | :forbidden |
:unauthorized | changeset}` and the fallback controller renders it.

Rules for routes:

* Write paths in full, `/api/v1` included. Only routes under `/api/v1` are
  reached.
* `pipe_through :api_authenticated`: your router has no other authentication.
  Do not pipe through `:api`; it has already run.
* Every action has an `access` rule, like an MCP tool. `scope:` is `:read`
  or `:write`; `permission:` is a catalog name, or `nil` for any member of the
  account. `:goodbase_web` refuses to start when a route reaches an
  action without one, or a rule names a permission outside the catalog. A
  missing scope answers 403 with `WWW-Authenticate: Bearer
  error="insufficient_scope"`; a missing permission answers 403.
* An action with a permission accepts service accounts. Add
  `service_account: false` to refuse them. With `permission: nil` they are refused
  unless the rule says `service_account: true`:

      access :index, scope: :read, permission: "invoices:view"
      access :mine, scope: :read, permission: "invoices:view", service_account: false
      access :rates, scope: :read, permission: nil, service_account: true

  List the permission in `config :goodbase, GoodBase.ServiceAccounts,
  external_permissions: [...]` too, or no service account can have it.
* `conn.assigns.current_user` and `current_scope.user` are `nil` for a service
  account. Scope queries by `current_account`, and take the actor from
  `GoodBase.Accounts.Scope.principal/1`.
* The upstream router matches first. A route with the same verb and path as an
  upstream one never runs, and is left out of the spec. The upstream preflight
  route answers `OPTIONS` for every API path, so do not add your own.
* `access` is the first gate. Guard writes in the context function too, as a
  page would (`GoodBase.Authorization.permission_transaction/3`), and scope
  every query to `current_account`.
* Your routes appear in the one spec, `GoodBaseWeb.ApiSpec`, beside upstream's.
  The served spec is cached on its first request, so restart the server to see
  a new route at `/api/v1/openapi` in dev.
* Run `just export-client-contract <dir>` from the repository root and `just spec-app <dir>` in the standalone web checkout.
* `just cli spec-app` snapshots product operations in `clients/cli/src/commands/app_openapi.json`. A
  CLI test then fails until each new operation has a command; its README says
  how to add one.

### Testing your routes

Naming your router in `config/user_app.exs` means every environment, test
included, serves it. Test a route as a client calls it. For a service account,
create a key with `GoodBase.AccountsFixtures.service_account_api_key_fixture(account,
permissions: ["invoices:view"])`. For a person, get a token with
`GoodBase.AccountsFixtures.oauth_access_token_fixture(user)` and send
`X-Goodbase-Account` as well. Send either as `Authorization: Bearer <token>`, and
check the body against its schema with
`OpenApiSpex.TestAssertions.assert_schema(body, "InvoiceResponse",
GoodBaseWeb.ApiSpec.spec())`. Upstream tests install their own fixture router
only while they run.

## Cache

`GoodBase.Cache` is a shared [Nebulex](https://github.com/elixir-nebulex/nebulex)
cache configured with `Nebulex.Adapters.Coherent`: reads stay in local ETS and
writes or deletes broadcast invalidation events to other nodes over
`GoodBase.PubSub`.

For cache-aside reads, use `GoodBase.Cache.read_through/3` so populating a
local cache on a miss does not evict peers, and call `GoodBase.Cache.delete!/1`
when the underlying record changes:

```elixir
GoodBase.Cache.read_through({:plan, account_id}, fn -> load_plan(account_id) end,
  ttl: :timer.minutes(5)
)
```

To use a different adapter (such as `Nebulex.Adapters.Local` or Redis), set
`config :goodbase, GoodBase.Cache, adapter: ...` in `config/user_app.exs`.
Superadmins can turn read-through caching on or off (`cache:enabled`, or locked
by `CACHE_ENABLED` in the environment) and adjust per-feature TTLs
(`cache:feature_flags_ttl_seconds`, `cache:feature_flags_stale_ttl_seconds`,
`cache:feature_flags_fail_closed_on_error`, `cache:email_templates_ttl_seconds`,
and `cache:oauth_metadata_ttl_seconds`) at `/admin/settings`; turning the cache
off flushes every node's local cache. Tests run with `bypass_mode: true` so
`async: true` tests stay isolated; tests that exercise caching start a dynamic
cache with `bypass_mode: false` and run inside
`GoodBase.Cache.with_dynamic_cache/2`.

## Feature flags

A feature flag is a named switch stored in the database and managed by
superadmins at `/admin/feature-flags` (or through the admin MCP server). Code
checks a flag by name, passing the current scope (or an account/user):

```elixir
if GoodBase.FeatureFlags.enabled?(:new_checkout, socket.assigns.current_scope) do
  # ...
end

# Or inspect why a flag evaluated the way it did:
%{enabled?: enabled?, reason: reason} = GoodBase.FeatureFlags.evaluate(:new_checkout, socket.assigns.current_scope)
```

Flags evaluate in strict precedence order:

1. **User override** (`allow` or `deny` in `feature_flag_users`)
2. **Account override** (`allow` or `deny` in `feature_flag_accounts`)
3. **Group overrides** (`feature_flag_groups`; if multiple groups match, any `deny` beats `allow`)
4. **Global switch** (`enabled: true` on `feature_flags`)
5. **Percentage rollout** (`:accounts` and `:users` with deterministic SHA-256 bucketing, or `:time` with per-check random sampling, configured in basis points `1..9_999`, or `:none` to clear)
6. **Default** (`false`)

Without a target (`enabled?(:new_checkout)`), only the global switch and `:time`
rollouts apply. A flag that does not exist evaluates to `false`, so you can ship
the check before creating the flag. Names are lowercase letters, digits and
underscores, starting with a letter, and cannot be renamed. All scoped
superadmin mutations are written to `GoodBase.Audit` and invalidated across
nodes over PubSub.

### Custom targeting groups

GoodBase ships built-in groups (`superadmins`, `account_owners`,
`active_accounts`, `suspended_accounts`). A user app can register
domain-specific groups by implementing `GoodBase.FeatureFlags.GroupSource`:

```elixir
defmodule MyApp.FeatureFlagGroups do
  @behaviour GoodBase.FeatureFlags.GroupSource

  alias GoodBase.FeatureFlags.Group

  @impl true
  def groups do
    [
      %Group{
        key: "enterprise_plan",
        label: "Enterprise plan",
        description: "Accounts on the Enterprise tier",
        match: fn %{account: account} -> account != nil and account.plan == :enterprise end
      }
    ]
  end
end
```

Register it in `config/user_app.exs`:

```elixir
config :goodbase, GoodBase.FeatureFlags,
  group_sources: [MyApp.FeatureFlagGroups]
```

### Declaring flags in code (optional catalog)

User apps can optionally declare flags in code with descriptions, owners, and
sunset dates by implementing `GoodBase.FeatureFlags.Source`:

```elixir
defmodule MyApp.FeatureFlags do
  @behaviour GoodBase.FeatureFlags.Source

  alias GoodBase.FeatureFlags.Definition

  @impl true
  def key, do: "my_app"

  @impl true
  def name, do: "MyApp"

  @impl true
  def flags do
    [
      Definition.new(
        name: :new_checkout,
        description: "Rebuilt multi-step checkout flow",
        owner: "payments-team",
        sunset_on: ~D[2026-09-01]
      )
    ]
  end
end
```

Register it in `config/user_app.exs`:

```elixir
config :goodbase, GoodBase.FeatureFlags,
  sources: [MyApp.FeatureFlags]
```

The catalog is advisory—a declared flag still evaluates to `false` until a
superadmin configures and enables it. When at least one source declares flags,
`/admin/feature-flags` shows a **Declared in code** panel with one-click
configure, flags past their `sunset_on` date with warning badges, and tags
DB-only flags as **Ad-hoc**.

### Cache resilience and operations

Feature flag reads are cached per flag in `GoodBase.Cache` using a soft TTL
(`cache:feature_flags_ttl_seconds`, default `300`, with ±10% jitter) plus a
stale fallback window (`cache:feature_flags_stale_ttl_seconds`, default `3600`).
If Postgres encounters a transient error after the soft TTL expires, GoodBase
continues serving the last known snapshot for 15 seconds between retries and
emits `[:goodbase, :feature_flags, :load, :error]`. Cold cache misses raise by
default so misconfigurations surface loudly in dev/test; operators who prefer
degraded-off behavior in production can enable
`cache:feature_flags_fail_closed_on_error` at `/admin/settings` or via config:

```elixir
config :goodbase, GoodBase.FeatureFlags,
  stale_ttl_seconds: 3600,
  fail_closed_on_error: true
```

Use `GoodBase.FeatureFlags.warm_cache/0` in release startup tasks to preload
all flags into the local node's cache without broadcasting invalidations, and
`GoodBase.FeatureFlags.flush_cache/0` to evict all feature flag cache entries
across the cluster.

In a test, create the flag you need with
`GoodBase.FeatureFlags.create_flag(%{name: "new_checkout", enabled: true})`.

## App settings

`GoodBase.Settings` holds installation-wide settings that superadmins change at
`/admin/settings` without a deploy. Upstream ships authentication
(`auth:magic_link_enabled`, `auth:password_enabled`,
`auth:registration_enabled`, `auth:require_email_confirmation`, plus any
registered pluggable login methods), the product brand (`brand:name`,
`brand:mark`), the debug log (`debug_log:enabled`, `debug_log:retention_days`),
rate limiting (`rate_limit:enabled`, plus each upstream bucket's limit and
window), and OAuth registration (`oauth:dcr_allow_any_https`). Each read hits a
per-node ETS cache (`GoodBase.Settings.Cache`) and never queries the database,
so calling `GoodBase.Settings.get/1` on every render is cheap.

A setting resolves to the first of:

1. The environment: when a setting names an `env` variable and
   `System.get_env/1` returns a non-empty value, `/admin/settings` shows it
   read-only and it resolves to its `config` value (or `default`). Your
   `config/runtime.exs` still reads that variable into the `config` path.
2. A superadmin's override, stored in `app_settings`, cached in ETS, and kept
   in sync across nodes over `GoodBase.PubSub` with a 60-second reload fallback.
3. Application config at `config: [app, key | path]`. Configured values that
   fail type casting are skipped.
4. The `default` declared on the setting.

Keep secrets and boot-time values (database URLs, ports, hosts) in environment
variables rather than app settings.

### Adding app settings in your app

Declare a group of settings in a `GoodBase.Settings.Source` module returning
`%GoodBase.Settings.Setting{}` structs:

```elixir
defmodule MyApp.Settings.Billing do
  @behaviour GoodBase.Settings.Source

  alias GoodBase.Settings.Setting

  @impl true
  def key, do: "billing"

  @impl true
  def name, do: "Billing"

  @impl true
  def settings do
    [
      %Setting{
        key: "billing:trial_days",
        label: "Trial length (days)",
        description: "Days before a new account requires a payment method.",
        type: :integer,
        default: 14,
        config: [:my_app, MyApp.Billing, :trial_days],
        env: "BILLING_TRIAL_DAYS",
        min: 0,
        max: 90
      },
      %Setting{
        key: "billing:sync_enabled",
        label: "Background billing sync",
        description: "Keep subscription state synced with the payment provider.",
        type: :boolean,
        default: true,
        on_change: &MyApp.Billing.SyncSupervisor.sync/0
      },
      %Setting{
        key: "billing:support_email",
        label: "Billing contact email",
        description: "Shown on invoices and payment failure notices.",
        type: :string,
        default: "billing@example.com",
        max_length: 120
      }
    ]
  end
end
```

Each setting requires `:key`, `:label`, `:type` (`:boolean`, `:integer`, or
`:string`), and a `:default` that passes validation for its type. Keys match
`"<source key>:<name>"` in lowercase letters, digits, and underscores, and are
never renamed because overrides in `app_settings` name them (orphaned rows are
ignored). Integers accept `:min` and `:max`; strings are trimmed, cannot be
blank, and accept `:max_length`.

List only your own source modules in `config/user_app.exs`:

```elixir
config :goodbase, GoodBase.Settings, sources: [MyApp.Settings.Billing]
```

Upstream's `Auth`, `Brand`, `DebugLog`, `Oauth`, and `RateLimit` sources are
always present and must not be listed. When `:goodbase` starts,
`GoodBase.Settings.Catalog.validate!/0` checks every source and raises
`ArgumentError` on a listed upstream source, a duplicate or malformed key, an
unknown type, or an invalid default. Registered sources automatically get a
panel at `/admin/settings` with validation, origin badges, and per-setting
reset.

A source can optionally implement `validate(values, scope)` to enforce
cross-setting invariants across all of its keys (returning `:ok` or
`{:error, message}`). It runs on `GoodBase.Settings.put/3`,
`GoodBase.Settings.put_many/2`, and `GoodBase.Settings.reset/2` before any row
is committed.

Read a setting anywhere by key (unknown keys raise `ArgumentError`):

```elixir
GoodBase.Settings.get("billing:trial_days")
```

To customize upstream's brand defaults before any override, set
`config :goodbase_web, :brand, name: "Acme", mark: "AC"` in
`config/user_app.exs`; superadmins can still override both at `/admin/settings`.

### Reacting to changes, writes and tests

Set `:on_change` to a zero-arity function when changing a setting must take
effect right away instead of on the next read. `GoodBase.Settings.Cache` runs
it on every node where the resolved value changed (after local writes and after
PubSub or periodic reloads), rescuing and logging any error. See
`GoodBase.DebugLog.Supervisor.sync/0` for the pattern.

Programmatic writes go through `GoodBase.Settings.put/3`,
`GoodBase.Settings.put_many/2`, and `GoodBase.Settings.reset/2`, never directly
to `app_settings`. All validate values and source invariants, refuse env-locked
settings with `{:error, :locked}`, record `setting.updated` or `setting.reset`
in the audit log, update the local ETS cache, and broadcast to the cluster.

Because `GoodBase.Settings.Cache` is one ETS table per node, tests that write
overrides should run with `async: false` and clear modified keys in `on_exit`
with `GoodBase.Settings.Cache.delete/1`, alongside restoring any
`Application.put_env/3` or `System.put_env/2` changes. See
`apps/goodbase/test/goodbase/settings_test.exs`.

## Authentication and login methods

`GoodBase.Auth` controls which login and registration flows are active. Each
option is backed by `GoodBase.Settings` (`GoodBase.Settings.Sources.Auth`,
editable by superadmins at `/admin/settings` under **Authentication**):

| Setting key | Default | Env override | Purpose |
|---|---|---|---|
| `auth:magic_link_enabled` | `true` | `AUTH_MAGIC_LINK_ENABLED` | Email magic-link login and email-only registration. |
| `auth:password_enabled` | `true` | `AUTH_PASSWORD_ENABLED` | Password login, password settings, and forgot/reset password. |
| `auth:registration_enabled` | `true` | `AUTH_REGISTRATION_ENABLED` | Self-service `/users/register` (only available while magic link or password is enabled). |
| `auth:require_email_confirmation` | `true` | `AUTH_REQUIRE_EMAIL_CONFIRMATION` | Require email confirmation before password login when registering in password-only mode. |

Cross-setting lockout protection in `GoodBase.Settings.Sources.Auth.validate/2`
prevents disabling the last ready login method and prevents a passwordless
superadmin from disabling email links when password would become the only
remaining login method. `/admin/settings` saves a source's settings atomically
via `GoodBase.Settings.put_many/2`, so operators can swap methods in one save
(for example, disabling email links while enabling password or SSO).

When running in password-only mode (`auth:magic_link_enabled` is `false` and
`auth:password_enabled` is `true`):

* `/users/register` collects email, password, and password confirmation. When
  `auth:require_email_confirmation` is `true`, new users receive a non-login
  confirmation link (`/users/confirm/:token`) and can request a fresh link at
  `/users/confirm`. When `false`, new users are signed in immediately and still
  receive an optional confirmation link.
* `/users/reset-password` and `/users/reset-password/:token` handle forgot and
  reset password flows (linked from the Password login panel whenever password
  login is enabled).
* Account invitations (`Accounts.deliver_account_user_added_notification/4`)
  automatically include a 7-day password-setup link for newly invited
  passwordless users.

### Adding pluggable login methods in your app

A user app can add SSO, OAuth, or custom login methods (such as Google, GitHub,
OIDC, or passkeys) by implementing `GoodBase.Auth.LoginMethod`:

```elixir
defmodule MyApp.Auth.Google do
  use GoodBase.Auth.LoginMethod

  @impl true
  def key, do: "google"

  @impl true
  def label, do: "Google"

  @impl true
  def login_path, do: "/auth/google"

  @impl true
  def icon, do: "hero-globe-alt"

  @impl true
  def ready? do
    not is_nil(Application.get_env(:my_app, :google_client_id))
  end
end
```

Register the module in `config/user_app.exs`:

```elixir
config :goodbase, GoodBase.Auth,
  methods: [MyApp.Auth.Google]
```

Each registered method automatically gets a boolean setting
(`auth:method_<key>_enabled`, defaulting to `default_enabled?/0` which is
`true`) in `/admin/settings` and renders on `/users/log-in` when enabled and
`ready?/0` returns `true`. For interactive methods that need custom markup
(such as passkeys or email-domain SSO), return
`{MyAppWeb.PasskeyComponent, :login_button}` from `component/0` instead of a
`login_path/0`; the function component receives `current_scope`,
`reauthenticating?`, and `email` assigns. Override `supports_sudo?/0` (default
`true`) to return `false` if the method cannot refresh `authenticated_at`
during sudo reauthentication. Optional upstream apps register methods under
`config :goodbase, :extra_auth_methods` (keyed by app, removable with
`key: false`).

## Saved views

A list page can let members choose its columns, their order and the sort,
filter it with LiveFilter, and save that setup as a named view. A view is
personal ("Just me") or shared with the account ("Everyone"). Any member who
can open the page manages their own views; shared views need `views:manage`,
which Admin holds by default. The account Users page
(`GoodBaseWeb.AccountUsersLive`) is the reference.

The whole state lives in the URL, so any list, saved or modified, can be
shared as a link. A saved view that no longer fits the page, such as one
filtered by a role that was deleted, opens without that part and says so.

### Adding views to a list in your app

Describe the page with a page type. Its filters are the URL parameters
LiveFilter writes, each with a `GoodBase.Views.Param` type; the same list
decides what the URL and a saved view may hold.

    defmodule MyApp.Views.Pages.Orders do
      use GoodBase.Views.Page

      @impl true
      def key, do: "orders"

      @impl true
      def permission, do: "orders:view"

      @impl true
      def filters do
        [
          {"status", {:pattern, ~r/\Aeq\.(open|paid|refunded)\z/}},
          {"customer", :uuid}
        ]
      end

      @impl true
      def columns, do: ~w(number customer total status placed)

      @impl true
      def default_columns, do: ~w(number customer total status)

      @impl true
      def required_columns, do: ["number"]

      @impl true
      def sorts, do: ~w(placed.desc placed.asc total.desc total.asc)

      @impl true
      def built_in_views do
        [
          %{key: "all", label: "All", filters: %{},
            columns: default_columns(), sort: "placed.desc"},
          %{key: "open", label: "Open", filters: %{"status" => "eq.open"},
            columns: default_columns(), sort: "placed.desc"}
        ]
      end
    end

The `customer` filter names a record, so also write `validate_refs/2`, which
refuses to save a customer of another account, and `resolve/2`, which drops
one that no longer exists when the view opens
(`GoodBase.Views.Pages.Members` does both for roles).

List it in your config. The upstream Members page is always present and must
not be listed:

    config :goodbase, GoodBase.Views, pages: [MyApp.Views.Pages.Orders]

When `:goodbase` starts, every page type is checked, and a duplicate or
malformed key, a permission outside the catalog, default columns outside
`columns/0` or an empty `sorts/0` raises `ArgumentError`. Keys are stored on
views, so never rename one.

In the LiveView, attach `GoodBaseWeb.ViewsHook` in `mount`. It handles
saving, renaming, reordering and deleting views, the column picker, the
filter bar's updates and live changes to shared views, so the page keeps
only its own query and cells:

    def mount(_params, _session, socket) do
      {:ok,
       ViewsHook.attach(socket, MyApp.Views.Pages.Orders,
         path: &~p"/dashboard/accounts/#{&1.assigns.current_account.slug}/orders",
         columns: %{"number" => "Number", "customer" => "Customer",
                    "total" => "Total", "status" => "Status", "placed" => "Placed"},
         filters: %{"status" => "Status", "customer" => "Customer"}
       )}
    end

    def handle_params(_params, _url, socket) do
      socket = ViewsHook.load(socket)
      state = socket.assigns.saved_views.state
      # LiveFilter.from_params(state.filters, config), then your context
      # function with state.sort and the translated filters...
      {:noreply, socket}
    end

Render the controls and the columns from `@saved_views`:

    <ViewsHook.bar id="orders" views={@saved_views} />
    <LiveFilter.bar filter={@livefilter} theme={:neutral} variant={:neutral} />
    <.table id="orders-table" rows={@streams.orders}>
      <:col
        :for={column <- @saved_views.state.columns}
        :let={{_id, order}}
        label={ViewsHook.column_label(@saved_views, column)}
        sort={ViewsHook.sort(@saved_views, column)}
      >
        <.order_cell column={column} order={order} />
      </:col>
    </.table>
    <ViewsHook.dialogs views={@saved_views} />

Every change patches the URL, so any list can be shared as a link. The
building blocks the hook uses, `GoodBaseWeb.ViewState` and the components
in `GoodBaseWeb.Components.Views`, are public too, for a page that needs a
different layout, such as the views in a sidebar.

## Email

`GoodBase.Mailer` sends login links and account notices. `config/runtime.exs`
configures it from environment variables, so a deployment picks its provider
without code changes. In dev it defaults to the mailbox preview at
`/dev/mailbox`; tests always use `Swoosh.Adapters.Test` and ignore these
variables.

* `MAILER_ADAPTER`: `smtp`, `mailgun`, `postmark`, `sendgrid`, `resend`,
  `brevo`, or `local` (dev only). Required in production, including for
  `MIX_ENV=prod mix run` tasks such as the migration command above.
* `MAIL_FROM` and `MAIL_FROM_NAME`: the sender. `GoodBase.Mailer.default_from/0`
  returns it as `{name, address}` for your own emails.
* For `smtp`: `SMTP_HOST` (required), `SMTP_PORT`, `SMTP_USERNAME`,
  `SMTP_PASSWORD`. STARTTLS on port 587 is the default and verifies the
  server's certificate. `SMTP_SSL=true` uses implicit TLS on port 465;
  `SMTP_TLS=false` turns TLS off for a local relay such as Mailpit.
* For the API providers: `MAILER_API_KEY` (required), `MAILER_DOMAIN` (required
  for `mailgun`), and `MAILER_BASE_URL` to change the API endpoint, such as
  `https://api.eu.mailgun.net/v3` for Mailgun's EU region.

A missing required variable or an unknown adapter stops the app at boot with
the variable's name.

### Templates (Email, SMS, Components, and Custom Kinds)

GoodBase ships a multi-kind [Liquid](https://shopify.github.io/liquid/) template
system (`GoodBase.Templates`, rendered with [Solid](https://hexdocs.pm/solid))
for emails, SMS messages, reusable view components, and any custom kinds your
app registers. Superadmins override any template part at `/admin/templates`
(`/admin/email-templates` redirects to `/admin/templates?kind=email`), with
kind-specific live previews, editable preview sample JSON for testing edge
cases, and optional test actions ("Send test to me" for email, or a configured
test sender for SMS).

Built-in kinds:

- **`"email"`** — `subject`, `text_body`, and optional `html_body`. Every HTML
  body is a fragment wrapped in one shared layout editable at
  `/admin/templates/layout` (`{{ content }}` and `{{ subject }}`, default in
  `apps/goodbase/priv/email_templates/layout.html.liquid`). Notification emails
  append their settings and unsubscribe footer after rendering so an override
  cannot remove it.
- **`"sms"`** — single plain-text `body` part with non-blank validation and a
  live GSM-7 / UCS-2 encoding and segment counter in the admin preview. Configure
  an optional test sender via
  `config :goodbase, GoodBase.Templates.Kinds.SMS, test_sender: {MyApp.SMS, :send_template_test}`.
- **`"component"`** — reusable blocks rendered inside Phoenix views and
  LiveViews via `<.template_block>`. Set `meta: %{format: :text | :markdown | :html}`:
  `:text` renders HEEx-escaped text, `:markdown` renders GitHub-flavored Markdown
  via [MDEx](https://mdelixir.dev/) (raw HTML disabled), and both `:markdown` and
  `:html` outputs are scrubbed through `GoodBase.Templates.HTMLSanitizer`
  ([HtmlSanitizeEx](https://github.com/rrrene/html_sanitize_ex)). Set
  `meta: %{format: :html, supports_slot: true}` (with `"content"` in `sample`) to
  pass a LiveView inner block slot while keeping surrounding template markup
  sanitized.

A part without an override uses its built-in default in code. Parsed
`%Solid.Template{}` ASTs and overrides are cached in `GoodBase.Cache` (TTL from
`cache:email_templates_ttl_seconds`) and invalidated across nodes on save or reset. A
part that fails to render falls back to its default, surfaces a warning banner on
the template's admin page, and emits `[:goodbase, :templates, :render, :exception]`
to the debug log.

Saving renders each changed part against the template's canonical `sample`
variables in strict mode, so `{{ user.emial }}` is refused with its line number.
Templates that take no variables can omit `sample` (defaults to `%{}`). The
`render` and `include` tags are disabled.

### Adding templates in your app

Declare templates of any kind in a `GoodBase.Templates.Source` module (existing
`GoodBase.EmailTemplates.Source` modules also continue to work as `kind: "email"`):

```elixir
defmodule MyApp.Templates do
  @behaviour GoodBase.Templates.Source

  alias GoodBase.Templates.Template

  @dir Path.expand("../../priv/templates", __DIR__)
  for ext <- ~w(subject text html), do: @external_resource(Path.join(@dir, "invoice.#{ext}.liquid"))
  @invoice Template.read_defaults(@dir, "invoice",
             subject: "subject",
             text_body: "text",
             html_body: {"html", :optional}
           )

  @impl true
  def key, do: "billing"

  @impl true
  def name, do: "Billing"

  @impl true
  def templates do
    [
      %Template{
        key: "billing:invoice",
        kind: "email",
        label: "Invoice",
        description: "The monthly invoice of an account.",
        defaults: @invoice,
        sample: %{"account" => %{"name" => "Acme Corp"}, "total" => "$42.00"}
      },
      %Template{
        key: "billing:payment_failed_sms",
        kind: "sms",
        label: "Payment failed SMS",
        description: "Short alert sent when an invoice charge fails.",
        defaults: %{body: "Payment failed for {{ account.name }}. Update your card at {{ url }}"},
        sample: %{"account" => %{"name" => "Acme Corp"}, "url" => "https://example.com/billing"}
      },
      %Template{
        key: "billing:upgrade_banner",
        kind: "component",
        label: "Upgrade banner",
        description: "Markdown banner shown on the billing page.",
        defaults: %{body: "## Upgrade {{ account.name }}\n\nUnlock **unlimited seats**."},
        sample: %{"account" => %{"name" => "Acme Corp"}},
        meta: %{format: :markdown}
      }
    ]
  end
end
```

Register the source (and any custom `GoodBase.Templates.Kind` modules) in
`config/user_app.exs`:

```elixir
config :goodbase, GoodBase.Templates,
  kinds: [MyApp.Templates.Kinds.Slack],
  sources: [MyApp.Templates]
```

Then render or send each kind with string-keyed variables:

```elixir
# Email
GoodBase.EmailTemplates.deliver("billing:invoice", user.email, %{
  "account" => %{"name" => account.name},
  "total" => total
})

# SMS (or any other kind)
sms_body =
  GoodBase.Templates.render_part("billing:payment_failed_sms", :body, %{
    "account" => %{"name" => account.name},
    "url" => billing_url
  })
```

```heex
<%!-- View component (HTML, Markdown, or text) --%>
<.template_block
  key="billing:upgrade_banner"
  variables={%{"account" => %{"name" => @account.name}}}
/>
```

`GoodBase.EmailTemplates.render/2` returns email parts without sending (for
emails that need custom headers or footers). Every template's `sample` must hold
every key callers pass, including `nil` ones, because saving an override checks
against it and boot validation refuses defaults that fail to render against
their sample.

## Audit log

`GoodBase.Audit` records who did what to which resource in
[GoodAudit](https://goodaudit.dev), through the `goodaudit_ex` client. It is off
until `GOODAUDIT_API_KEY` (an `sk_` key) and `GOODAUDIT_URL` are set; until
then `Audit.log/4` does nothing.

Upstream records sign-ins (`user.logged_in`), member changes
(`member.invited`, `member.roles_changed`, `member.removed`), role changes
(`role.created`, `role.updated`, `role.deleted`), service accounts
(`service_account.created`, `.updated`, `.permissions`, `.suspended`, `.resumed`,
`.revoked`), their keys and OAuth clients
(`service_account_credential.created`, `.revoked`), admin
keys (`admin_api_key.created`, `.revoked`) and impersonation
(`impersonation.started`, `impersonation.ended`, on the impersonated user,
with the impersonation's `kind` and, when it ends, the `reason`). Record your own actions the same way,
inside the transaction of the change:

```elixir
Repo.transaction(fn ->
  invoice = Repo.update!(Invoice.void_changeset(invoice))

  :ok =
    GoodBase.Audit.log(scope, "invoice.voided", {"invoice", invoice.id},
      metadata: %{"number" => invoice.number}
    )

  invoice
end)
```

The scope's user is the actor and its account the GoodAudit tenant
(`external_tenant_id`). While the scope impersonates, the actor is the person
impersonating, and the entry's metadata gains an `impersonation` map with the
impersonation's `id`, `kind` and the `target_user_id` the change was made as. The client IP and user agent come from the current
request or LiveView. `log/4` enqueues a PgFlow job (`audit_deliver`) that sends
the entry and retries for about eight hours, so a GoodAudit outage never fails
the change, and a rolled-back change sends nothing. For reads and other
GoodAudit calls, use `GoodauditEx` with `GoodBase.Audit.client/0`.

## File storage

`GoodBase.Storage` provides managed cloud and local file storage built on
Waffle (`waffle` + `waffle_ecto`) and `ExAws.S3` over `Req`, tracked in the
`stored_files` table. Development defaults to local disk (`priv/uploads`) and
tests default to an isolated in-memory store (`use_memory_backend: true`).

### Providers and configuration

Supported providers are `local`, `s3` (AWS S3), `r2` (Cloudflare R2), `tigris`
(Tigris), and `custom` (any S3-compatible endpoint such as MinIO, Backblaze B2,
or DigitalOcean Spaces). Every uploaded row records its `storage_provider` and
`bucket`, so changing destination settings later does not break reads for
existing files.

Secrets stay in environment variables read by `config/runtime.exs` and are
never stored in the database:

* `STORAGE_ACCESS_KEY_ID` (fallback `AWS_ACCESS_KEY_ID`)
* `STORAGE_SECRET_ACCESS_KEY` (fallback `AWS_SECRET_ACCESS_KEY`)
* `STORAGE_R2_ACCOUNT_ID`: derives `<account_id>.r2.cloudflarestorage.com` for `r2`
* `AWS_SESSION_TOKEN`: optional temporary credentials
* `STORAGE_LOCAL_ROOT`: optional filesystem root for the `local` backend

Operational and destination settings (`storage:enabled`, `storage:provider`,
`storage:direct_uploads`, `storage:bucket`, `storage:region`,
`storage:endpoint`, `storage:public_url`, `storage:key_prefix`,
`storage:path_style`, size limits, URL TTLs, and cleanup retention) live in
`/admin/settings` (`GoodBase.Settings.Sources.Storage`). Each setting with a
matching `STORAGE_*` variable locks when set in the environment (`BUCKET_NAME`,
`AWS_REGION`, and `AWS_ENDPOINT_URL_S3` also act as fallbacks). In production,
setting `STORAGE_PROVIDER` to a cloud provider without its required credentials
or bucket fails fast at boot. Use **Test connection** in
`/admin/settings?section=storage` to run a live `HeadBucket` (or writable-dir)
check.

For direct browser-to-cloud `PUT` uploads on S3, R2, or Tigris, configure the
bucket's CORS policy to allow `PUT` from your app origin with `Content-Type` in
`AllowedHeaders`. Turning `storage:direct_uploads` off in `/admin/settings`
routes uploads through the server immediately without a deploy.

### Defining uploaders in your app

Upstream always registers the `general` uploader (`GoodBase.Storage.Uploaders.General`).
Add typed uploaders in your user app with `use GoodBase.Storage.Uploader` and
list them in `config/user_app.exs`:

```elixir
defmodule MyApp.Storage.Documents do
  use GoodBase.Storage.Uploader

  @impl true
  def key, do: "documents"

  @impl true
  def accept, do: ~w(.pdf .png .jpg .jpeg .webp .csv)

  @impl true
  def max_file_size, do: 25_000_000
end

# config/user_app.exs
config :goodbase, GoodBase.Storage, uploaders: [MyApp.Storage.Documents]
```

`GoodBase.Storage.Catalog.validate!/0` runs at startup and rejects duplicate or
malformed keys, re-listing upstream uploaders, or naming permissions outside
`GoodBase.Authorization.Catalog`.

An uploader with a `permission/0` or `read_permission/0` applies it to service
accounts as it does to members. When one of them is `nil`, service accounts are
refused, because nothing else would limit them. To let their API keys in, return
`true` from the matching optional callback:

```elixir
@impl true
def service_account_upload?, do: true

@impl true
def service_account_read?, do: true
```

A file uploaded with a key records the service account in
`uploaded_by_service_account_id`.

### LiveView uploads

Wire a LiveView to `<.upload>` (`GoodBaseWeb.Components.Forms.upload/1`) using
`GoodBaseWeb.Storage.Upload`:

* `allow_storage_upload(socket, :attachment, "documents")` enforces the
  uploader's accepted types and size limit, wires `Waffle.LiveView` validation,
  and automatically enables direct presigned `PUT` (via the `GoodBaseS3` JS
  uploader in `app.js`) on cloud providers for `:original`-only uploaders.
  Uploaders with synchronous Waffle transforms, `local` storage, or
  `storage:direct_uploads` set to `false` fall back to server-side uploads.
* `consume_storage_uploads(socket, :attachment, scope)` confirms direct uploads
  (via `HeadObject`) or stores server uploads, returning `{:ok, [%StoredFile{}]}`.
* `cancel_storage_upload(socket, :attachment, ref, scope)` cancels an entry and
  cleans up any pending row.
* `present_file(scope, stored_file)` builds the plain map accepted by
  `<.upload files={...} preview />`.

### Permissions, admin console, and cleanup

The `Files` permission feature defines `files:view`, `files:upload`, and
`files:delete` (Admin and Member by default) plus `files:manage` (Admin, needed
to delete another member's upload). Private files are always served via
short-lived signed URLs: presigned S3 `GET` on cloud providers, or a signed
`Phoenix.Token` route at `GET /storage/files/:token` on `local`/`memory`. Active
content types (such as SVG or HTML) always force `Content-Disposition: attachment`.

Superadmins can inspect, filter, download, upload, and delete files across the
installation at `/admin/files`. Deletes soft-delete inside the transaction so
rollbacks never destroy live objects; `GoodBase.Storage.CleanupPendingJob`
(hourly) and `GoodBase.Storage.PurgeDeletedJob` (daily) sweep expired pending
uploads and soft-deleted objects asynchronously.

### JSON API, CLI, and MCP tools

`/api/v1/files` exposes seven account-scoped endpoints (`GET /api/v1/files`,
`POST /api/v1/files` accepting JSON base64 or multipart form-data,
`POST /api/v1/files/presign`, `POST /api/v1/files/:id/confirm`,
`GET /api/v1/files/:id`, `GET /api/v1/files/:id/url`, and
`DELETE /api/v1/files/:id`). The Rust CLI wraps them under `goodbase files`
(`list`, `get`, `url`, `create`, `presign`, `confirm`, `delete`).

For MCP, add `GoodBase.Storage.MCP.FileTools` to your server's `components:`, or
point `config :goodbase, GoodBase.MCP, server:` at
`GoodBase.Storage.MCP.Server` to expose the eight file tools (`list_file_uploaders`,
`list_files`, `get_file`, `get_file_url`, `upload_file`, `presign_file_upload`,
`confirm_file_upload`, `delete_file`) alongside `whoami`. Both the JSON API and
MCP omit internal `storage_key` and `bucket` fields from responses.

## Distributed processes (Horde)

`GoodBase.Horde` starts a shared `GoodBase.Horde.Registry`,
`GoodBase.Horde.DynamicSupervisor`, and `GoodBase.Horde.ClusterMonitor` under
`GoodBase.Horde.Supervisor`. Both the registry and dynamic supervisor use
`members: :auto`, so visible BEAM nodes connected through `DNSCluster` join
and leave the Horde cluster automatically.

### Generating a worker in your user app

Use `mix goodbase.gen.horde_worker` to scaffold a keyed worker or cluster
singleton (plus its ExUnit test) inside your user app under `apps/`:

```bash
mix goodbase.gen.horde_worker MyApp.SessionWorker --app my_app
mix goodbase.gen.horde_worker MyApp.SessionWorker --app my_app --durex
mix goodbase.gen.horde_worker MyApp.Reconciler --app my_app --singleton
```

The generator refuses upstream apps (`goodbase`, `goodbase_web`,
`goodbase_webhooks`, `goodbase_issues`) and prints the
`:allowed_modules` and singleton bootstrap snippets. Reference implementations live in
`apps/goodbase/test/support/user_app/session_worker.ex` and `reconciler.ex`.

### Running a distributed worker or cluster singleton

Prefix registry keys with a domain tag so subsystems do not collide, and start
or locate processes through `GoodBase.Horde`:

```elixir
defmodule MyApp.SessionWorker do
  use GenServer

  def via(session_id), do: GoodBase.Horde.via({:session_worker, session_id})

  def start_link(session_id) do
    GenServer.start_link(__MODULE__, session_id, name: via(session_id))
  end

  def ensure_started(session_id) do
    child_spec = Supervisor.child_spec({__MODULE__, session_id}, id: {:session_worker, session_id})
    GoodBase.Horde.ensure_started({:session_worker, session_id}, child_spec)
  end

  @impl true
  def init(session_id), do: {:ok, %{session_id: session_id}}
end
```

`GoodBase.Horde.whereis/1` returns the registered `pid` or `nil`, `lookup/1`
returns `[{pid, value}]`, and `start_child/1`, `terminate_child/1`,
`which_children/0`, and `count_children/0` wrap the dynamic supervisor.

### Locking down modules and cluster nodes

Restrict which modules may run under `GoodBase.Horde.DynamicSupervisor` in
`config/user_app.exs` (an empty list permits any module; override with `[]` in
`config/test.exs` if tests spawn ad-hoc processes):

```elixir
config :goodbase, GoodBase.Horde,
  allowed_modules: [MyApp.SessionWorker, MyApp.Reconciler]
```

To reject unexpected BEAM nodes as defense in depth alongside your Erlang
cookie and private network, set `CLUSTER_TRUSTED_SUFFIXES` (or
`trusted_suffixes:` in config) to comma-separated node name suffixes such as
`.internal,.fly.dev`. `GoodBase.Horde.ClusterMonitor` logs and disconnects nodes
that do not match, and emits `[:goodbase, :horde, :node, :up | :rejected | :down]`
telemetry events (pass `GoodBase.Horde.node_events()` to
`GoodBase.DebugLog.register/1` to capture them in the debug log).

In production, `DNS_CLUSTER_QUERY` accepts a single DNS query (`myapp.internal`)
or comma-separated entries with optional `basename=` prefixes
(`web=web.internal,worker=worker.internal`).

Pass extra Horde options with `registry_options:` or `supervisor_options:`, or
turn the subtree off with `config :goodbase, GoodBase.Horde, enabled: false`.

## Checkpointing GenServer state (Durex)

`GoodBase.Durex` integrates [Durex](https://github.com/agoodway/durex) so any
GenServer (including `GoodBase.Horde` workers) can checkpoint and restore its
state across crashes or node migrations.

Goodbase ships Durex preconfigured with `Durex.Store.Postgres` on
`GoodBase.Repo` (schema `durex`, table `durex.checkpoints`), plus an hourly
PgFlow maintenance job (`GoodBase.Durex.PruneExpiredJob`) that deletes expired
rows.

### Adding checkpointing to a GenServer

Use `GoodBase.Durex.Store` as the `:store` option so your worker inherits the
configured backend and `:enabled` switch (or pass `Durex.Store.Postgres`,
`Durex.Store.Redis`, `Durex.Store.Tigris`, or a custom `Durex.Store` directly).
Place `use Durex` before any catch-all `handle_info/2` clause:

```elixir
defmodule MyApp.SessionWorker do
  use GenServer

  use Durex,
    store: GoodBase.Durex.Store,
    interval: 30_000,
    ttl: 300,
    version: 1

  @impl true
  def init(id) do
    Process.flag(:trap_exit, true)
    state = Durex.start_sync(__MODULE__, %{id: id, data: %{}})

    case Durex.maybe_restore(__MODULE__, state) do
      {:ok, nil} -> {:ok, state}
      {:ok, restored} -> {:ok, Map.merge(state, restored)}
    end
  end

  @impl true
  def terminate(_reason, state) do
    Durex.checkpoint(__MODULE__, state)
  end

  @impl Durex
  def serialize(state), do: Map.take(state, [:data])

  @impl Durex
  def deserialize(data), do: %{data: Map.get(data, "data", %{})}

  @impl Durex
  def checkpoint_key(%{id: id}), do: to_string(id)
end
```

You can also scaffold a Durex-wired Horde worker directly with
`mix goodbase.gen.horde_worker MyApp.SessionWorker --app my_app --durex` (works
with `--singleton` as well).

### Configuring the store and namespace

In `config/user_app.exs`, set your product's `:app_name` (used as the key
prefix) and optionally swap the backing store or turn checkpointing off:

```elixir
config :durex, :app_name, :my_app

# Optional: switch GoodBase.Durex.Store to Redis, Tigris, or a custom Durex.Store
# config :goodbase, GoodBase.Durex, store: Durex.Store.Redis
# config :durex, Durex.Store.Redis, connection: MyApp.Redis

# Optional: disable checkpointing through GoodBase.Durex.Store (or set DUREX_ENABLED=false)
# config :goodbase, GoodBase.Durex, enabled: false
```

Pass `GoodBase.Durex.events()` to `GoodBase.DebugLog.register(capture: ...)` to
capture `[:durex, :checkpoint, ...]` and `[:durex, :restore, ...]` telemetry
events in the debug log. In tests that spawn PostgreSQL-backed Durex workers,
`use GoodBase.DataCase, async: false` so spawned GenServers share the Ecto SQL
sandbox automatically.

## Rate limiting

`GoodBase.RateLimit` wraps [Hammer](https://github.com/ExHammer/hammer) with an
ETS fixed-window store synchronized across clustered nodes over
`GoodBase.PubSub`. Allowed hits broadcast their increment to sibling nodes;
denied hits do not, so a flood does not amplify cluster traffic.

Upstream enforces named buckets on password and magic-link logins (`:login_ip`,
`:login_email`), magic-link emails (`:magic_link_ip`, `:magic_link_email`),
registration (`:registration_ip`, `:registration_email`), authenticated
`/api/v1` requests (`:api`, keyed by person and OAuth client, by service account
across all its credentials, or by admin key), OAuth token/revoke/introspect
endpoints (`:oauth_token`, by IP), token requests of one service account OAuth
client (`:oauth_token_client`), and MCP endpoints (`:mcp`). `:oauth_token_client`
counts twice: by client ID and IP before the secret is checked, then by client ID
alone once it is verified. So someone who knows only a client ID cannot use up
that client's limit. OAuth Dynamic Client
Registration keeps its Postgres-backed limiter in `GoodBase.Oauth.RateLimit` so
client-creation counts survive restarts and stay strict across nodes.

Superadmins can toggle rate limiting and change any upstream bucket's limit or
window length live at `/admin/settings` (`GoodBase.Settings.Sources.RateLimit`,
setting a limit to `0` disables that bucket). You can also set defaults in
`config/config.exs` without editing upstream code (and set `RATE_LIMIT_ENABLED`
to lock the master toggle in the environment):

```elixir
config :goodbase, GoodBase.RateLimit,
  buckets: [
    api: [window_seconds: 60, limit: 300],
    login_email: false,
    exports: [window_seconds: 60, limit: 5]
  ]
```

Use `GoodBaseWeb.Plugs.RateLimit` in a controller or router for HTTP endpoints,
or `GoodBase.RateLimit.check/3` and `check_all/2` in LiveViews and context code:

```elixir
plug GoodBaseWeb.Plugs.RateLimit,
  bucket: :exports,
  by: :account,
  format: :json
```

Denials emit `[:goodbase, :rate_limit, :denied]` telemetry (counted by
`GoodBaseWeb.Telemetry`) and set HTTP `retry-after` in whole seconds. To switch
to another Hammer backend such as `Hammer.Redis`, set
`config :goodbase, GoodBase.RateLimit, backend: MyApp.RateLimit` and start that
module in your own supervision tree.

## Error tracking

`apps/goodbase_issues` is optional. It captures unhandled server exceptions
(Phoenix, LiveView, PgFlow jobs and OTP crashes) and browser JavaScript errors,
groups them by SHA-256 fingerprint in local Postgres (`issues_errors` and
`issues_occurrences`), and displays them to superadmins at `/admin/errors`.

Local error tracking works out of the box with no external service. Set
`GOODISSUES_API_URL`, `GOODISSUES_API_KEY` and `GOODISSUES_PROJECT_ID` to also
forward the same normalized errors to GoodIssues Cloud via `goodissues_ex`,
independently of local Postgres writes.

Superadmins can toggle local storage (`issues:local_enabled`), browser error
capture (`issues:browser_enabled`), GoodIssues Cloud forwarding
(`issues:cloud_enabled`), and local retention length (`issues:retention_days`)
live at `/admin/settings` (`GoodBase.Issues.SettingsSource`), unless locked by
`ISSUES_LOCAL_ENABLED`, `ISSUES_BROWSER_ENABLED`, `ISSUES_CLOUD_ENABLED`, or
`ISSUES_RETENTION_DAYS`.

Report caught exceptions or messages manually with `GoodBase.Issues.report/3`
and `GoodBase.Issues.report_message/2`:

```elixir
try do
  ExternalApi.charge!(invoice)
rescue
  exception ->
    GoodBase.Issues.report(exception, __STACKTRACE__,
      context: %{"invoice_id" => invoice.id},
      account_id: scope.account.id,
      user_id: scope.user.id
    )

    {:error, :payment_failed}
end
```

### Optional cloud monitors, OTel, Cloud IP blocker, and health endpoint

All Phase 2 agent modules are disabled by default and configured under
`:goodbase_issues` in `config/config.exs` or `config/runtime.exs`:

- **OpenTelemetry (`:otel`)**: set `otel: [enabled: true, service_name: "my-app"]`
  (defaults `ecto_repo_prefix: [:goodbase, :repo]`) and configure the
  `:opentelemetry` SDK exporter in `config/runtime.exs`. Active `trace_id` values
  are automatically recorded on local occurrences and cloud payloads.
- **System monitor (`:system_monitor`)**: BEAM + `:os_mon` threshold alerts to
  GoodIssues Cloud incidents (`enabled: true`, metric thresholds).
- **Network scanner (`:network_scanner`)**: loopback TCP port scan (`:deny` or
  `:allow`) reporting unexpected open ports as cloud incidents.
- **Heartbeat monitors (`:heartbeat_monitors`)**: periodic `:process_alive`,
  `{:call, msg}`, or allowlisted `{:mfa, mod, fun, args}` health checks pinging
  GoodIssues Cloud heartbeats.
- **Cloud IP blocker (`:cloud_ip_blocker`)**: cluster-aware leader fetches cloud
  provider CIDRs into `:persistent_term`; mount
  `issues_cloud_ip_blocker: {GoodBase.IssuesWeb.Plugs.CloudIPBlocker, []}` in
  `config :goodbase_web, :pre_parser_plugs` (uses `GoodBaseWeb.ClientIP`).
- **Health endpoint**: mount `GoodBase.IssuesWeb.HealthRouter` behind internal
  routing, or opt in via `issues_health: {GoodBase.IssuesWeb.Plugs.HealthForward, []}`
  in `:pre_parser_plugs` for `GET /gi/health`.

### Removing it

Delete `apps/goodbase_issues`, remove the config lines that name
`goodbase_issues`, `GoodBase.Issues`, or `GoodBase.IssuesWeb` (in `config.exs`,
`test.exs` and `runtime.exs`), then run `mix deps.unlock --unused` to drop
`goodissues_ex`, `iptrie`, and the OpenTelemetry packages from the lockfile.
The other apps do not name it.

## Support

`apps/goodbase_support` is optional. It adds a sticky LiveView support chat
widget (for both anonymous visitors and signed-in users), a customer ticket
portal under `/dashboard/accounts/:account_slug/support`, a superadmin console
under `/admin/support` and `/admin/support/chats`, email notifications with
editable Liquid templates, unanswered-chat reminder jobs, and an optional AI
responder with a built-in xAI Grok adapter (`Req`).

### Turning it on

The Support block in `config/config.exs` enables it out of the box (merge
`features:` and `sources:` if you already list your own) and `mix ecto.migrate`
creates its tables:

```elixir
config :goodbase, GoodBase.Authorization, features: [GoodBase.Support.Permissions]
config :goodbase, GoodBase.Notifications, sources: [GoodBase.Support.Notifications]
config :goodbase, GoodBase.EmailTemplates, sources: [GoodBase.Support.EmailTemplates]

config :goodbase, :extra_storage_uploaders,
  support_screenshots: GoodBase.Support.Storage.Screenshots

config :goodbase_web, :extra_browser_routers, support: GoodBase.SupportWeb.Router
config :goodbase_web, :browser_plugs, support_visitor: GoodBase.SupportWeb.VisitorCookiePlug
config :goodbase_web, :root_body, support_widget: {GoodBase.SupportWeb.Widget, :launcher}

config :goodbase_web, :dashboard_nav,
  account: [
    items: [
      support: [
        label: "Support",
        icon: "hero-lifebuoy",
        path: "/dashboard/accounts/:account_slug/support",
        permission: "support:view"
      ]
    ]
  ]

config :goodbase_web, :admin_nav, support: [label: "Support", path: "/admin/support"]
```

| Permission | Default roles | What it allows |
|------------|---------------|----------------|
| `support:view` | Admin, Member | View own tickets and chat history |
| `support:create` | Admin, Member | Open tickets and reply to own tickets |
| `support:manage` | Admin | View and reply to all tickets in the account |

### Anonymous chat and login merge

`GoodBase.SupportWeb.VisitorCookiePlug` issues a signed `HttpOnly` cookie
(`_goodbase_support_visitor`) so anonymous visitors keep their chat session
across page navigation. When the visitor signs in or confirms their email,
`GoodBase.Support.Identity` handles `[:goodbase_web, :user_auth, :logged_in]`
and attaches their anonymous chat sessions and tickets to their user and
default account.

### Tickets and `/admin/support`

Tickets can be created from the widget (inline email capture for anonymous
visitors), from `/dashboard/accounts/:account_slug/support`, or by superadmins
at `/admin/support` (standalone or promoted from any live chat session).
Superadmins can post public replies or internal notes; internal notes stay on
separate `:internal` PubSub topics and are never returned to customer views.
Set `SUPPORT_ADMIN_ALERT_EMAIL` to receive immediate new-chat/ticket alerts and
unanswered-chat reminders (default 10 minutes, configurable via
`unanswered_reminder_minutes:`). All four email templates (`support:ticket_created`,
`support:ticket_reply`, `support:ticket_resolved`, `support:admin_alert`)
can be customised at `/admin/templates`.

### AI bot (Grok) and custom responders

By default, chats route directly to humans (`bot_enabled: false`). To enable
the built-in xAI Grok responder, configure `:responder` in `config/config.exs`
and set `SUPPORT_BOT_ENABLED=true` and `XAI_API_KEY` in the environment:

```elixir
config :goodbase_support,
  bot_enabled: false,
  allow_anonymous_bot: true,
  max_anonymous_bot_turns: 10,
  on_responder_error: :handoff,
  responder: [
    module: GoodBase.Support.Responders.Grok,
    model: "grok-4-fast-reasoning",
    system_prompt: "You are a helpful product support assistant."
  ]
```

Grok streams replies live to the widget and can call built-in tools
(`create_support_ticket`, `capture_visitor_email`, `escalate_to_human`).
Superadmins can take over a chat from the bot at any time; takeover cancels any
in-flight reply before it is persisted. Use [Support hooks](apps/goodbase_support/README.md#support-hooks)
to contribute product instructions or observe account chat and ticket creation.
For executable tools or fallback instructions, implement `GoodBase.Support.ResponderContext`
and configure `responder_context_provider: MyApp.SupportContext`. To use another
LLM or bot backend, implement `GoodBase.Support.Responder`.

### Optional GoodAnalytics context

If `GoodAnalytics` is present in the umbrella, `GoodBase.Support.VisitorContext.GoodAnalytics`
automatically enriches newly created chats with referrer, UTM parameters, and
recent pages (read-only, via `Code.ensure_loaded?/1`). Implement
`GoodBase.Support.VisitorContext` and set `visitor_context:` to supply custom
context instead.

### Removing it

If you do not need support, delete `apps/goodbase_support` and remove the
support config lines from `config/config.exs` and `config/test.exs`. Nothing in
`goodbase` or `goodbase_web` depends on it.

## PgRest

[PgRest](https://github.com/agoodway/goodbase-plugin-pgrest) is a standalone Mix dependency in development. See the plugin README for configuration and the [host guide](docs/plugins.md) for admission.

## Learn more

* Official website: https://www.phoenixframework.org/
* Guides: https://phoenix.hexdocs.pm/overview.html
* Docs: https://phoenix.hexdocs.pm
* Forum: https://elixirforum.com/c/phoenix-forum
* Source: https://github.com/phoenixframework/phoenix

## Upgrade notes

### Service accounts replace member API keys (December 2026)

API keys that act as a member are gone. People sign in with OAuth, software uses
[service account](../docs/service-accounts.md) credentials, and installation admins keep
their admin keys in a new table.

**There is no upgrade path for existing data.** Existing keys are not converted,
and the migrations do not support a database made by an earlier version. Rebuild
it from `app/`:

```sh
mix ecto.reset
```

This deletes everything in the database and runs the seeds. It needs PostgreSQL 15
or newer.

Then change your code, config and clients:

* **Clients that run without a person:** create a service account, give it
  permissions, and create a key. The key is bound to its account, so remove
  `X-Goodbase-Account` from its requests.
* **Clients that act for a person:** use an OAuth access token and send
  `X-Goodbase-Account: <slug>`. In the CLI, run `goodbase login`. If your app sets
  `GoodBase.Oauth` to `enabled: false`, remove that, or people have no access to
  the API.
* **Permissions:** `api_keys:use` and `api_keys:manage` are gone. Use
  `service_accounts:view`, `service_accounts:manage` and
  `service_accounts:delegate`. Only Owner has them by default.
* **Config:** add your app's permissions to `external_permissions` under
  `config :goodbase, GoodBase.ServiceAccounts`, or no service account can use them
  with a key. `safe_permissions` still covers internal executions only.
* **Rules with `permission: nil`:** API routes, MCP tools and PgRest resources
  refuse service accounts unless the rule says `service_account: true`.
  Uploaders without a permission need `service_account_upload?/0` or
  `service_account_read?/0`.
* **`GoodBase.Authorization.api_key_scope/1`** was replaced by
  `GoodBase.Credentials.authenticate_bearer/2`. It checks any bearer token and
  returns `{:ok, auth}` with the scope in `auth.scope`, or `{:error, reason}`. Pass
  `channel: :api` or `:mcp`, and `resource:` to accept OAuth tokens. Answer 503 for
  `{:error, :unavailable}` and 401 for the other reasons.
* **Request assigns:** `:current_api_key` is gone. `:current_auth` holds the
  result above.
  `:current_service_credential`, `:current_oauth_token` and
  `:current_admin_api_key` hold the credential of each kind. `:current_user` is
  `nil` for a service account.
* **Scope targets:** an OAuth scope you registered for `:api_key` needs
  `:service_credential` instead.
* **Socket and realtime:** only people signed in with OAuth can open the API
  socket. Remove `oauth: true` from `goodbase_realtime` resources and from
  `useRealtimeInvalidation`.
* **WHIP and WHEP:** use a service account key with `webrtc:join`, or a
  participant token.
* **Production Runtime:** a policy lists `grant_id` in place of `key_id`. See
  [Runtime in production](../docs/runtime-production.md).

### Shared Core and Web helpers (December 2026)

The optional apps now use shared Core and Web code. No migration is needed, and
existing encryption keys still work. Check these changes before you deploy:

* **Extension packages:** update them together with Core and Web. An older
  Webhooks package calls `GoodBase.Notifications.RunLock`, which was removed, so
  its sweep fails. The new packages need the new Core and Web modules.
* **Outbound addresses:** webhooks refuse 6to4 addresses (`2002::/16`) and the
  rest of the reserved `0::/16` range. OAuth client metadata refuses
  documentation addresses (`192.0.2.0/24`, `198.51.100.0/24`, `203.0.113.0/24`,
  `2001:db8::/32`).
* **Bearer tokens:** the JSON API, MCP, PgRest, WHIP, WHEP, OAuth client
  registration and inbound webhooks accept `Bearer` in any case and ignore spaces
  around the token. An empty token counts as malformed. Spaces around the stored
  inbound webhook secret and `OAUTH_DCR_INITIAL_ACCESS_TOKEN` are ignored too.
* **File sizes:** Support and WebRTC show sizes of 1 GB and over in GB.
* **Admin MCP:** the Analytics, Issues and Support admin servers also offer the
  account profile tools, which can change account profiles. To leave them out,
  declare your own admin server without `default_tools: true`.
* **Agent channel:** Agent registers its channel under `:extra_api_channels`, so
  your own `:api_channels` no longer removes it. If you relied on that, set
  `agent: false` in `:api_channels`.
* **WebRTC:** a member who loses access during a session receives
  `access_revoked` and is disconnected. While the database cannot be reached,
  client events are refused with `unavailable` and the call stays up. API sockets
  on plugin installs are disconnected instead. WHIP and WHEP requests that are
  refused or rate-limited no longer update an API key's last-used time.
* **App generator:** `mix goodbase.gen.app --with-routines` is an unknown option
  when Routines is excluded. Run `mix compile` once after upgrading, or Mix
  still runs the old task.
* **Scheduled sweeps:** if Postgres does not confirm that a sweep lock was
  released, the sweep logs a warning instead of failing.

These functions were removed. If your code calls one, use its replacement:

* `GoodBase.Notifications.RunLock.run/2`: `GoodBase.AdvisoryLock.try_run/2`. It
  returns `{:ok, result}`, `:locked` instead of `%{"skipped" => true}`, or
  `{:error, exception}`.
* `GoodBase.Oauth.MetadataDocument.pinned_url/2`:
  `GoodBase.Outbound.request_options/3`. It returns Req options, not a URL.
* `GoodBase.Webhooks.UrlGuard.public?/1`: `GoodBase.Outbound.Address.public?/2`.
  Pass `nat64: :embedded` to keep accepting NAT64 addresses.
* `GoodBaseWeb.Webhooks.Components.format_time/1`:
  `GoodBaseWeb.Format.timestamp/2`
* `GoodBase.AgentWeb.Live.Components.format_time/1`:
  `GoodBaseWeb.Format.timestamp/2` with `empty: ""`
* `GoodBase.SupportWeb.Helpers.format_timestamp/1` and
  `GoodBase.CRMWeb.Helpers.format_timestamp/1`: `GoodBaseWeb.Format.timestamp/2`
  with `empty: "-"`
* `GoodBase.SupportWeb.Helpers.format_bytes/1`: `GoodBaseWeb.Format.bytes/2` with
  `empty: ""`
* `string_params/1` and `offered_filters/1` in `GoodBase.SupportWeb.Helpers` and
  `GoodBase.CRMWeb.Helpers`: the same functions in `GoodBaseWeb.LiveFilterParams`
