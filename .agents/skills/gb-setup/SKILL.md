---
name: gb-setup
disable-model-invocation: true
description: Onboard a downstream Goodbase product, check remotes and PostgreSQL/PgFlow prerequisites, scaffold an umbrella app, select optional apps, set branding, write product AGENTS.md and REVIEW.md, install ownership and test CI or document upstream updates. Use for full setup or any requested subset in a product repository.
---

# Set up a Goodbase product

Work from the downstream repository root. Confirm product intent from the request and checkout. If the target could be upstream Goodbase itself, resolve that ambiguity before writing. Read root and relevant nested AGENTS.md files and docs/getting-started.md.

Honor the requested scope. For review-only setup go straight to **Review** and change only root REVIEW.md. For full setup inspect existing files first, then ask one batch of questions for missing choices. Identify the app name, display name, clients, optional features and whether to install CI. Offer the existing defaults. Remember choices through the project files. Skip completed work and merge missing sections without replacing custom guidance or creating duplicates.

## Preflight

- Inspect fetch and push URLs for `origin` (product) and `upstream` (Goodbase, normally `agoodway/goodbase`). Redact credentials in reports. Check `git merge-base HEAD upstream/main` after fetching upstream if needed. For a fresh clone with Goodbase as the sole origin, use the remote rename and add commands in docs/getting-started.md once the product URL and change are confirmed. Preserve other remotes. Never push as part of setup.
- Check `git --version`, `just --version`, `elixir --version`, `mix --version` and `psql --version`. Check Bun for web, Cargo for CLI and Python 3 for ownership CI. Report missing prerequisites with the affected steps. Continue independent work.

## PostgreSQL and PgFlow

Resolve the actual development connection from GoodBase.Repo, including user overrides. In app/config/runtime.exs, BRANCH_DB selects goodbase_<branch>_dev ahead of DATABASE_URL. Use matching libpq connection settings (PGHOST, PGPORT, PGUSER and private authentication). Never print credentials. Set `target` to the resolved database name and `connection` to the same name, using the maintenance database `postgres` for preflight only if the target does not yet exist.

Run the [read-only check](scripts/check_pgflow.sql) from the product root. Set `require_cron=off` by default. Recurring jobs run without pg_cron, so use `on` only if the user wants pg_cron itself. Keep the same choice for both phases.

```sh
pg_isready -d "$connection"
psql -Xq -d "$connection" -v target="$target" -v phase=pre -v require_cron="$require_cron" -f .agents/skills/gb-setup/scripts/check_pgflow.sql
```

- Stop database setup on errors. A readiness response alone cannot verify authentication or extension availability. Resolve missing citext, pg_trgm or pgcrypto using the server's matching contrib package or provider controls. Goodbase installs PGMQ from bundled SQL, so a native pgmq extension is unnecessary.
- A pg_cron notice is not a problem. PgFlow then runs recurring jobs from worker nodes, except in development, where `cron_backend` is `:disabled` (see [recurring schedules](../../../docs/operations/workloads.md#recurring-schedules)). Only one database per cluster can host pg_cron. Never repoint a shared server for a worktree or test database. Explain any required preload, restart or cron.database_name changes before modifying server settings.
- After preflight succeeds, run `just setup` once for a fresh, confirmed local development environment. Skip setup on initialized projects. Never reset existing data. Run postflight on the actual target in both cases.

```sh
psql -Xq -d "$target" -v target="$target" -v phase=post -v require_cron="$require_cron" -f .agents/skills/gb-setup/scripts/check_pgflow.sql
```

If postflight fails, inspect `mix ecto.migrations` from app/ and resolve pending migrations with `mix ecto.migrate` on the confirmed local target. Recheck after repairs. If pg_cron was enabled after migrating, existing schedules do not move to it. Follow the recurring schedules guide to register them again.

## Product

For iOS products, follow the [SwiftUI quick start](https://github.com/agoodway/goodbase-ios) on a Mac. Set the requested app name and bundle ID in `Starter/Starter.xcconfig`, customize assets and tint in `Starter/Product/`, and match the native OAuth registration to the bundle ID. Use `just run` and `just check` in the iOS checkout for verification. Keep Apple credentials out of the checkout.

1. Inspect `app/apps/*/mix.exs`, `app/config/user_app*.exs` and `app/user_apps.exs`. Reuse the selected app. For a new one, run the generator from `app/`, for example `mix goodbase.gen.app widget_shop --brand "Widget Shop"`. Substitute the chosen snake_case name. Use a simple display name safe in Elixir source or set it afterwards as an escaped string. Add `--mcp` (or `--with-routines` when the `goodbase-plugin-routines` plugin is installed) only when selected. Never force overwrite. If config was skipped, merge the required registrations from the generator output with existing hooks.
2. Offer webhooks, issues, runtime, support, analytics, realtime, search, and the opt-in CDC and payments apps (`[include: [:goodbase_cdc, :goodbase_payments]]` for both) as available in this checkout (and first-party plugins such as `goodbase-plugin-crm`, `goodbase-plugin-pgrest`, `goodbase-plugin-routines`, `goodbase-plugin-agent`, `goodbase-plugin-webrtc`, `goodbase-plugin-integrations`, `goodbase-plugin-flame`, `goodbase-plugin-chatgpt` as Mix dependencies; their repositories are private, so offer them only when the user has access from agoodway). Keep defaults unless requested. Follow “Scoping optional apps” in `docs/core/umbrella.md`. For example, write `[exclude: [:goodbase_support]]` to `app/user_apps.exs` to omit support. To add an opt-in app to an existing `:exclude` selection, add `:include` beside it, as in `[include: [:goodbase_payments], exclude: [:goodbase_support]]`; never list an app in both, and never combine `:only` with either. Payments also needs `:goodbase_webhooks`. Preserve both core apps and all product apps. Follow the [CDC guide](../../../docs/features/cdc/README.md) for runtime admission and capture, and the [payments guide](../../../docs/features/payments.md) for Stripe setup. Check GOODBASE_APPS and GOODBASE_EXCLUDE_APPS overrides. Never delete apps during setup.
3. Set requested name, mark and optional existing logo path in `config :goodbase_web, :brand` in `app/config/user_app.runtime.exs`, where the generator puts the brand and sidebar. For SPA users merge name and mark into `userApp.brand` in the web template’s `src/user_app.ts`. Read DESIGN.md before visual changes. Apply requested theme overrides only in the Phoenix and SPA user_app.css files. Offer `gb-dev-oauth-setup` for local SPA login.
4. Create or merge `app/apps/<app>/AGENTS.md`. Use actual module names, context and router paths, product conventions, migration directory, enabled integrations, relevant client extension points and verified test commands. Link to "Add a unit" in `app/AGENTS.md` instead of copying it, and name the product's feature source modules, its recipe folder `app/apps/<app>/verify/` and its recipe ID prefix. Reference the umbrella guidance and root REVIEW.md. Keep shared root AGENTS.md intact.

## Review

Read [the ownership section](assets/review-section.md). Copy it to root REVIEW.md if absent. Otherwise append it once or merge missing rules into existing equivalent guidance. Preserve stricter policies. Verify one policy covers upstream changes and product exceptions, including sibling routes.

## Ownership CI

For opted-in GitHub Actions projects with shared Goodbase history, copy [the workflow](assets/ownership.yml) to `.github/workflows/goodbase-ownership.yml` or integrate its job into existing CI. Adapt the public upstream URL and branch for mirrors. For other providers use the same script with full history, the PR merge base and fetched Goodbase ref. Skip installation if history is unrelated and explain why.

Run `python3 .agents/skills/gb-setup/scripts/check_ownership.py HEAD upstream/main` to verify refs, then replace HEAD with the product change's base commit to check committed changes. CI checks the proposed merge against its first parent. It flags protected paths, allows whole optional app removals. Product SDKs belong in the client directories. It cannot verify generator output or removal intent.

## Test CI

For opted-in GitHub Actions projects, copy [the tests workflow](assets/tests.yml) to `.github/workflows/goodbase-tests.yml`, or merge its steps into the CI that already runs the app's tests. It runs `mix test` once from `app/` with `GOODBASE_TEST_RESULTS` and `GOODBASE_TEST_COMMIT` and keeps the commit's full run as the artifact `unit-results-<commit>`. Whoever deploys downloads it for `just deploy`, so the units page shows whether the deployed commit is tested. When merging, keep that artifact name and one full run: a partitioned run, a path or tag filter, or `--max-failures` writes only a partial run, which no deploy ships and nothing merges. A run that passes its own `--formatter` list must list `GoodBase.Features.ResultsFormatter` too. For other providers, run the same `mix test` and set `GOODBASE_TEST_RESULTS` to its directory for `just deploy`; [test results](../../../docs/operations/deployment.md#test-results) covers the download and the rest.

## Updates and verification

Merge [the update instructions](assets/updating.md) into the product's maintenance guide or create `docs/updating-goodbase.md`. Adapt remote and branch names. Leave branch history untouched during setup.

Inspect `git status --short` and `git diff --check`, including a separate review of new files. For app changes run `just check`, plus `just check` in the web checkout or `just cli check` for affected clients. Verify existing guidance survived and a second run would add nothing. Summarize completed, skipped and blocked steps and how to start with `just up`.
