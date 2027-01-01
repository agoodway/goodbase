# GoodBase umbrella

You need PostgreSQL 15 or newer. Migrations use `on_delete: {:nilify, [...]}` column lists and `NULLS NOT DISTINCT` indexes that older PostgreSQL versions do not support.

To start the Phoenix server from `app/`:

* Run `mix setup` to install dependencies, prepare the database, and build assets. You can also run `just setup` from the repository root.
* Start the Phoenix endpoint with `mix phx.server` or inside IEx with `iex -S mix phx.server`. You can also run `just up` from the repository root.

Then open [`localhost:4000`](http://localhost:4000) in your browser.

## Downstream extension guides

- [Account lifecycle, metadata, audit sinks, roles, and policy checks](../extensibility/domain.md)
- [Browser and API routing, authentication, settings sections, channels, and test helpers](../extensibility/web.md)
- [OAuth, MCP, notifications, and templates](../extensibility/platform.md)
- [Views, command palette, caches, settings, rate limits, and storage](../extensibility/registries.md)

## Umbrella project

The Elixir umbrella in `app/` contains two required core apps, seven optional apps active by default, and two opt-in apps inactive by default:

* [GoodBase](../../app/apps/goodbase). Required core domain logic and persistence.
* [GoodBaseWeb](../../app/apps/goodbase_web). Required Phoenix web interface, JSON API, and OAuth and MCP endpoints.
* [GoodBase.Webhooks](../../app/apps/goodbase_webhooks). Optional signed outbound webhooks and durable inbound webhook inbox. See [Webhooks](../features/webhooks.md).
* [GoodBase.Issues](../../app/apps/goodbase_issues). Optional local error tracking under `/admin/errors` and optional GoodIssues Cloud forwarding. See [Error tracking](../features/error-tracking.md).
* [GoodBase.Runtime](../../app/apps/goodbase_runtime). Optional local BEAM VM inspection and audited production reads. See [GoodBase Runtime](../runtime/README.md).
* [GoodBase.Support](../../app/apps/goodbase_support). Optional sticky chat widget, ticket portal, and admin console. See [Support](../features/support.md).
* [GoodBase.Analytics](../../app/apps/goodbase_analytics). Optional page view and event tracking with GoodAnalytics. See [Analytics](../features/analytics.md).
* [GoodBase.Realtime](../../app/apps/goodbase_realtime). Optional account-scoped realtime resource invalidations over Phoenix Channels. See [Realtime invalidations](../features/realtime.md).
* [GoodBase.Search](../../app/apps/goodbase_search). Optional authorized query filtering, managed keyword indexing, optional embeddings, and cited retrieval. See [Search](../features/search/README.md).
* [GoodBase.CDC](../../app/apps/goodbase_cdc). Opt-in PostgreSQL logical replication change data capture, account-scoped routing, and authorized triggers. See [Change data capture](../features/cdc/README.md).
* [GoodBase.Observability](../../app/apps/goodbase_observability). Opt-in outcomes and latency by build for each operation the feature catalog names. Selecting the app leaves collection off, and its schema uses a [separate migration step](../../app/apps/goodbase_observability/README.md#provision-one-target).
* [GoodBase.Payments](../../app/apps/goodbase_payments). Opt-in Stripe billing, plans, entitlements, credits, and Billing Meters. Depends on `goodbase_webhooks`. See [Payments](../features/payments.md).

First-party plugins live in standalone repositories named `agoodway/goodbase-plugin-*` for `crm`, `chatgpt`, `flame`, `pgrest`, `routines`, `agent`, `webrtc`, and `integrations`. These repositories are private: links to them return 404 unless agoodway has granted you access. Install them as Mix dependencies and admit them through `config :goodbase, :extra_plugins` in `app/config/user_app.exs`.

Most optional and opt-in apps include a `README.md` that points to their feature guide in `docs/`.

### Scoping optional apps

To exclude optional upstream apps or enable opt-in apps without deleting directories or editing upstream files, create `app/user_apps.exs`. Upstream never ships this file.

```elixir
# Exclude unused optional apps:
[exclude: [:goodbase_webhooks, :goodbase_support]]

# Or list every active app explicitly (:goodbase and :goodbase_web are required):
# [only: [:goodbase, :goodbase_web, :my_app]]

# Or turn on one or both opt-in apps:
# [include: [:goodbase_cdc]]
# [include: [:goodbase_payments]]

# Or turn on opt-in apps and exclude optional apps together:
# [include: [:goodbase_payments], exclude: [:goodbase_support]]
```

`:include` and `:exclude` combine, but an app may appear in only one of them. `:only` stands alone. If you select `:goodbase_payments`, keep `:goodbase_webhooks` active because `goodbase_payments` depends on it. Selecting `:goodbase_cdc` includes its migrations, while [registering the CDC runtime and enabling capture](../features/cdc/README.md#host-configuration) are separate steps.

Mix omits excluded apps from the umbrella `:apps` list, so `mix compile`, `mix test`, `mix ecto.migrate`, `mix format`, `mix credo`, `mix doctor`, `mix sobelow`, and `mix dialyzer` skip them, and `config/*.exs` leaves their hooks unwired. `mix check` also skips `deps.unlock --unused` while the umbrella is scoped so `mix.lock` stays aligned with upstream.

For one-off runs or CI, environment variables override `app/user_apps.exs`:

* `GOODBASE_APPS=all` enables every app present under `app/apps/`. Use `just check-all` for full-suite CI and lock hygiene on a complete checkout.
* `GOODBASE_APPS=goodbase,goodbase_web,my_app` acts like `[only: ...]`.
* `GOODBASE_EXCLUDE_APPS=goodbase_webhooks,goodbase_support` acts like `[exclude: ...]`.

Toggleable core features inside `goodbase` and `goodbase_web` use ExUnit tags `:mcp`, `:horde`, `:oauth`, and `:durex`. When you set `enabled: false` for `GoodBase.MCP`, `GoodBase.Horde`, `GoodBase.Oauth`, or `GoodBase.Durex` in `config/user_app.exs`, `GoodBase.FeatureTags.configure_exclusions/0` in `test/test_helper.exs` excludes the matching tag automatically. You can also pass `--exclude mcp`, `--exclude horde`, `--exclude oauth`, or `--exclude durex` to `mix test`.

Build your product as a separate app beside the upstream apps, as shown in [Getting started](../getting-started.md). Put its configuration in files that upstream never ships so rebasing on upstream creates no conflicts:

* `config/user_app.exs`. `config/config.exs` imports this file after upstream defaults and before `dev.exs`, `test.exs`, and `prod.exs`. Keyword lists deep-merge, so `config :goodbase, GoodBase.MCP, enabled: false` changes only that key.
* `config/user_app.{dev,test,prod}.exs`. `config/config.exs` imports each file after the matching environment file, so per-environment overrides such as `:cors_origins` in dev or test win over upstream environment defaults.
* `config/user_app.runtime.exs`. `config/runtime.exs` evaluates this file at the end for runtime environment variables and production secrets. `mix release goodbase` and `app/Dockerfile` bundle it alongside `runtime.exs`, and `app/Dockerfile` also copies `config/user_app.prod.exs` during the build stage.

Put settings that Goodbase reads only at runtime, such as `config :goodbase_web, :brand` and the `:dashboard_nav`, `:admin_nav`, `:user_menu` and `:dashboard_top_bar` entries, in `config/user_app.runtime.exs`. A change to `config/user_app.exs` recompiles every app whose settings it touches, so renaming one sidebar item there recompiles all of `goodbase_web` and the apps that depend on it, while the same edit in `config/user_app.runtime.exs` recompiles nothing. These settings still work in `config/user_app.exs`. Keep settings that are read at compile time, such as `:dashboard_home`, and settings a build check reads without runtime config, such as `:extra_mcp_components` for `mix goodbase.mcp.check_assets`, in `config/user_app.exs`. `mix goodbase.plugins.check` loads runtime config, so it still catches clashes between your sidebar items and a plugin's.

Put the PgFlow and Seeds config examples below in `config/user_app.exs`.

### Background jobs (`GoodBase.PgFlow`) and seeds (`GoodBase.Seeds`)

Register product PgFlow jobs and flows declaratively without editing `config/runtime.exs`:

```elixir
# config/user_app.exs
config :goodbase, GoodBase.PgFlow,
  jobs: [MyApp.Jobs.SyncJob],
  flows: [MyApp.Flows.OnboardingFlow]
```

Optional apps register through keyword-merged `:extra_pgflow_jobs` and `:extra_pgflow_flows`, and you can disable any entry with `key: false`. Apps that start PgFlow workers dynamically after boot call `GoodBase.PgFlow.start_worker/2`, gated by `GoodBase.PgFlow.enabled?/0`, which registers PostgreSQL `NOTIFY` triggers and listeners when `:notify` signaling is active.

A `cron:` option on a job or flow declares its schedule but does not install it. Compile and schedule it in a migration with `SELECT pgflow.schedule_cron('my_sweep', '*/5 * * * *')`, which works with or without `pg_cron`. See [recurring schedules](../operations/workloads.md#recurring-schedules). PgFlow keeps finished runs until you list the queue under `config :goodbase, :extra_pgflow_prune, my_app: ["my_sweep"]`. A daily job then deletes that queue's runs after seven days.

Running `mix ecto.setup` or `mix run apps/goodbase/priv/repo/seeds.exs` calls `GoodBase.Seeds.run_user_seeds/0` after upstream seeds finish. It invokes `run/0` on modules registered under `:extra_seeds` or `config :goodbase, GoodBase.Seeds, modules: [MyApp.Seeds]`, then evaluates `priv/repo/seeds.exs` in every loaded sibling app whose `:ecto_repos` lists `GoodBase.Repo`. Apps that use only a separate repo should register a seed module under `GoodBase.Seeds`.

## Contributing

Before writing code or opening a pull request, open an RFC-style GitHub issue to discuss the proposed change. Maintainers reject pull requests without one. See [Contributing in the root README](../../README.md#contributing), or use the repository's `gb-rfc-issue-open` skill in [`.agents/skills/gb-rfc-issue-open/SKILL.md`](../../.agents/skills/gb-rfc-issue-open/SKILL.md) to draft and open the issue.

## Worktrees and their databases

Each [workie](https://github.com/agoodway/workie) worktree gets its own dev and test databases and its own dev server port, so branches with different migrations, servers, or test runs do not collide. From the main checkout:

* `workie begin feat/my-change` creates `../goodbase-worktrees/feat/my-change` and copies the gitignored `app/.env` and `app/.env.local` files when they exist. Its `post_create` hooks warm the build cache with `app/scripts/warm_worktree_build.sh`, fetch dependencies, compile, build web assets, and run `app/scripts/setup_branch_db.sh`.
* `workie finish feat/my-change` runs `app/scripts/cleanup_branch_db.sh` to drop the worktree's databases, then removes the worktree.

`app/scripts/setup_branch_db.sh` writes `BRANCH_DB=my_change` to `app/.env.dev.local` and `app/.env.test.local`. It creates `goodbase_my_change_dev` as a copy of `goodbase_dev` and creates an empty `goodbase_my_change_test`. Before migrating each database, the script sets its default time zone to UTC, including on reruns. Restart any running dev server so new connections pick up the change. If another process such as the main dev server is connected to `goodbase_dev`, the template copy fails and the script creates an empty dev database and seeds it instead. The script also saves a `PORT` between 4100 and 4299, derived from the branch ID, in `app/.env.dev.local`. Existing values in those env files remain untouched, so rerunning setup is safe.

`app/config/runtime.exs` reads `BRANCH_DB` after loading the env files. When `BRANCH_DB` is set, it picks the database name and ignores the `DATABASE_URL` from `.env.dev`. The main checkout leaves `BRANCH_DB` unset and keeps `goodbase_dev` and `goodbase_test`. Test partitions append `MIX_TEST_PARTITION` as usual, such as `goodbase_my_change_test2`, and `app/scripts/cleanup_branch_db.sh` drops those partition databases too.

To point one dev command at another database, such as a scratch database for trying a migration, clear the saved `BRANCH_DB` for that command:

```bash
BRANCH_DB= DATABASE_URL=ecto://postgres:postgres@localhost/scratch mix ecto.migrate
```

Setting only `DATABASE_URL` in the shell while an env file saves `BRANCH_DB` stops a dev `mix` command, such as `mix ecto.drop`, before it reaches either database. The error names both databases and both ways out: unset `DATABASE_URL` to use the worktree's database, or add `BRANCH_DB=` to use the URL's. An empty `DATABASE_URL` counts as unset. Tests ignore `DATABASE_URL`.

The branch ID strips the prefix before the first `/` and keeps up to 24 characters, so `feat/tags` and `fix/tags` share the same database names. For a worktree created outside workie, run `scripts/setup_branch_db.sh` from `app/`.

Before fetching dependencies, `app/scripts/warm_worktree_build.sh` copies `deps`, `_build/dev`, and `_build/test` from the main checkout when the worktree does not have them yet, shortening the first compile. Each worktree gets independent copies and never shares build files.

From the repository root, `just port` prints the dev server port for the current checkout, and `just test-scripts` runs unit tests against the worktree scripts with stubbed database commands without touching PostgreSQL.
