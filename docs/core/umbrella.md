# GoodBase Umbrella

You need PostgreSQL 15 or newer. The migrations use a foreign key option that
older versions do not have.

To start your Phoenix server: 

* Run `mix setup` to install and setup dependencies
* Start Phoenix endpoint with `mix phx.server` or inside IEx with `iex -S mix phx.server` 

Now you can visit [`localhost:4000`](http://localhost:4000) from your browser.

## Downstream extension guides

- [Account lifecycle, metadata, audit sinks, roles and policy checks](../extensibility/domain.md)
- [Browser and API routing, authentication, settings sections, channels and test helpers](../extensibility/web.md)
- [OAuth, MCP, notifications and templates](../extensibility/platform.md)
- [Views, command palette, caches, settings, rate limits and storage](../extensibility/registries.md)

## Umbrella project

This is an Elixir umbrella project. It is composed of multiple apps:

* [GoodBase](../../app/apps/goodbase) - The core logic
* [GoodBaseWeb](../../app/apps/goodbase_web) - The Phoenix web interface
* [GoodBase.Webhooks](../../app/apps/goodbase_webhooks) - Optional: signed outbound
  webhooks and durable inbound webhook inbox (see "Webhooks")
* [GoodBase.Issues](../../app/apps/goodbase_issues) - Optional: local error tracking
  under `/admin/errors` and optional GoodIssues Cloud forwarding (see "Error tracking")
* [GoodBase.Runtime](../../app/apps/goodbase_runtime) - Optional: local BEAM VM inspection
  and optional audited production reads
* [GoodBase.Support](../../app/apps/goodbase_support) - Optional: sticky chat widget,
  ticket portal, and admin console (see "Support")
* [GoodBase.Analytics](../../app/apps/goodbase_analytics) - Optional: page view and
  event tracking with GoodAnalytics (see "Analytics")
* [GoodBase.Realtime](../../app/apps/goodbase_realtime) - Optional: account-scoped
  realtime resource invalidations over Phoenix Channels
* [GoodBase.Search](../../app/apps/goodbase_search) - Optional: authorized query
  filtering, managed keyword indexing, optional embeddings, and cited retrieval
* [GoodBase.CDC](../../app/apps/goodbase_cdc) - Opt-in: PostgreSQL logical replication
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
[Registering the CDC runtime and enabling capture](../features/cdc/README.md#host-configuration)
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
[getting-started.md](../getting-started.md). Its config lives in files that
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
rejected. See [Contributing in the root README](../../README.md#contributing), or
use the repository's `gb-rfc-issue-open` skill
([`.agents/skills/gb-rfc-issue-open/SKILL.md`](../../.agents/skills/gb-rfc-issue-open/SKILL.md))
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

