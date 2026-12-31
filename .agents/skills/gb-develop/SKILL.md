---
name: gb-develop
disable-model-invocation: true
description: Guides upstream Goodbase development. Use when changing the Elixir umbrella, optional apps, shared Bun or Swift packages, OpenAPI generators, SDK releases, CLI base or upstream checks. Excludes downstream product features.
---

# Developing Goodbase

Use this skill whenever you are changing Goodbase itself rather than building a downstream user product.

Internal development, typos and small bug fixes need no RFC. For other external contributions, use `gb-rfc-issue-open` and agree on the proposal before writing code. See [CONTRIBUTING.md](../../../CONTRIBUTING.md) for the boundary.

## Ownership & Rebase-Safety Rules

Goodbase is a base repository that downstream users clone and rebase on `upstream/main`. Every change to upstream code must keep downstream rebases conflict-free:

- **Keep upstream generic.** Product-specific behaviour belongs in a user app (`app/apps/<user_app>`, `clients/cli/src/commands/app.rs`).
- **Expose extension points instead of hardcoding.** When a downstream product needs to customize upstream behaviour, add a generic extension point (config, behaviour, plug, router hook, or slot) and have the user app use it.
- **Keep dependencies one-way.** Upstream apps and packages never depend on a user app. Core `apps/goodbase` and `apps/goodbase_web` never depend on or reference optional upstream apps.
- **Never edit user-owned stubs.** Upstream must never ship or populate `app/config/user_app.exs` or `app/user_apps.exs`, and must keep these shipped empty stubs untouched:
  - `app/apps/goodbase_web/assets/js/user_app.js`
  - `app/apps/goodbase_web/assets/css/user_app.css`
  - `clients/cli/src/commands/app.rs`

## Upstream Surfaces & Dependency Map

- **Elixir umbrella (`app/apps/`)**:
  - Core: `apps/goodbase` and `apps/goodbase_web` (Mix-managed `:esbuild` + `:tailwind`; never convert `app/` to Bun).
  - Optional upstream apps (users may delete or exclude any of these via `app/user_apps.exs`):
    - `apps/goodbase_webhooks` — depends on `apps/goodbase` and `apps/goodbase_web`.
    - `apps/goodbase_issues` — depends on `apps/goodbase` and `apps/goodbase_web`.
    - `apps/goodbase_runtime` — depends on `apps/goodbase` and `apps/goodbase_web`.
    - `apps/goodbase_support` — depends on `apps/goodbase` and `apps/goodbase_web`.
    - `apps/goodbase_analytics` — depends on `apps/goodbase` and `apps/goodbase_web`.
    - `apps/goodbase_realtime` — depends on `apps/goodbase` and `apps/goodbase_web`.
    - `apps/goodbase_search` — depends on `apps/goodbase` and `apps/goodbase_web`.
    - `apps/goodbase_cdc` — opt-in via [umbrella selection](../../../docs/core/umbrella.md#scoping-optional-apps). Depends on core and WalEx. Selection includes migrations and leaves capture disabled. Webhooks and Realtime implement its destination contract.
    - `apps/goodbase_observability` — opt-in via umbrella selection. Depends on core. Stores per-minute counts for declared operations and stays off until a target is configured.
    - `apps/goodbase_payments` — opt-in via umbrella selection. Depends on core and `apps/goodbase_webhooks`.
  - First-party plugins (`agoodway/goodbase-plugin-{crm,chatgpt,flame,pgrest,routines,agent,webrtc,integrations}`) live in standalone repositories and register into core via `config :goodbase, :extra_plugins`.
  - Optional apps register into core exclusively through keyword-merged `:extra_*` config keys and generic `goodbase_web` hooks so user-app config in `user_app.exs` is never clobbered.
- **Bun workspace (`packages/*`)**:
  - Reusable GoodBase JS/TS code belongs in `packages/*` (`@agoodway/goodbase-theme`, `@agoodway/goodbase-api-client`, `@agoodway/goodbase-react`, `@agoodway/goodbase-ui`, `@agoodway/goodbase-search-react`, `@agoodway/goodbase-webmcp`, `@agoodway/goodbase-webmcp-react`) with strictly acyclic dependencies.
- **Admin CLI (`clients/cli`)**:
  - Upstream commands live in `clients/cli/src/commands/base.rs`. Every new `/api/v1` route needs `just cli spec` and a matching CLI command (a test fails until both are done).
- **Swift SDK**: Maintain `sdks/swift/` here. The SwiftPM mirror is published by release CI. Keep contract validation in `packages/api-client/codegen/contract.ts`.

## UI & Design System Governance

- Read [`DESIGN.md`](../../../DESIGN.md) before designing or changing any upstream page or component.
- Place shared upstream LiveView components by placement order: the page first, then an upstream UI pattern module (`GoodBaseWeb.Components.Actions`, `Forms`, `Dialogs`, `Data`, `Status`, `Page`), and a feature module only for UI truly specific to a feature. When a feature needs a difference, add a variant to the pattern module.
- Maintain Tailwind v4 `@import` / `@source` syntax in `app/apps/goodbase_web/assets/css/app.css` and keep `@agoodway/goodbase-theme/tokens.css` in exact lockstep (`theme.test.ts` fails `bun run test` on drift).
- Keep upstream CSS rules inside `@layer components` so unlayered `user_app.css` rules win without `!important`.
- Keep `apps/goodbase_web/test/goodbase_web/design/` (contrast test and visual-system guard) passing.

## Verification Gates

Run the relevant gates from the repo root before finishing a change:

- **Elixir umbrella**: `just check` (or `cd app && mix precommit`) — compile with warnings-as-errors, `deps.unlock --unused`, format, Credo strict, Doctor, Sobelow, Dialyzer, tests.
- **JS/TS packages**: Run `bun run typecheck`, `bun run lint` and `bun run test`. After upstream API changes refresh snapshots with `just spec-web` and `just spec-swift`.
- **CLI**: `just cli check` (after `just cli spec` for any `/api/v1` change).
- **Swift SDK**: Run `swift test` in `sdks/swift/` on macOS.
- **Repo / worktree scripts**: `just test-scripts`.
- **Live end-to-end verification (`verify-goodbase`)**: Drive verification runs in the agent's own session rather than delegating them to a subagent.

## Detailed References

Read the reference file matching the surface you are changing:

- **[`references/elixir.md`](references/elixir.md)** — Optional-app `:extra_*` registration contract, upstream CSS/asset rules, per-subsystem internal invariants (auth, MCP, OAuth, rate limits, webhooks, support, JSON API, templates, feature flags, settings, storage, Horde, Durex), and upstream test harnesses.
- **[`references/testing-and-benchmarks.md`](references/testing-and-benchmarks.md)** — What tests and budgets each Elixir change ships: units in upstream apps, query budgets for callbacks that are not units, and benchmarks with reductions budgets for code on a caller's path such as telemetry handlers.
- **[`references/js-and-cli.md`](references/js-and-cli.md)** — Package map and constraints for `@agoodway/goodbase-{theme,api-client,react,ui,search-react,webmcp,webmcp-react}`, and `clients/cli` maintenance rules.
