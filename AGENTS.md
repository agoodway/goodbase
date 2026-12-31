# Goodbase

This repository is built on Goodbase, an Elixir umbrella starter in `app/` with a Rust admin CLI (`clients/cli`), shared TypeScript SDK packages (`packages/*` published under `@agoodway/goodbase-*`), shared Rust SDK crates (`crates/goodbase-client`, `crates/app-client`, `crates/goodbase-gpui`), and shared Swift SDK (`sdks/swift/` mirrored to `agoodway/goodbase-swift`).

Standalone client starter templates are distributed as independent GitHub template repositories under `agoodway`:
- **Public Astro website:** `agoodway/goodbase-astro`
- **Browser extension (Chrome & Firefox MV3):** `agoodway/goodbase-extension`
- **TanStack Router web SPA:** `agoodway/goodbase-web`
- **SwiftUI iOS starter:** `agoodway/goodbase-ios`
- **Native Rust GPUI desktop starter:** `agoodway/goodbase-desktop`
- **Customer CLI starter (Rust):** `agoodway/goodbase-cli`

> **Working on Goodbase itself?** If you are modifying upstream Goodbase apps (`app/apps/goodbase*`), workspace packages (`packages/*`), `sdks/swift/`, `crates/goodbase-*`, or `clients/cli/src/commands/base.rs`, load the **`gb-develop`** skill ([`.agents/skills/gb-develop/SKILL.md`](.agents/skills/gb-develop/SKILL.md)) before making changes.

For external contributions, follow [CONTRIBUTING.md](CONTRIBUTING.md). Typos and small bug fixes need no issue or RFC. Discuss other changes in an RFC before writing code.

## Ownership boundary

Keep all product code in user-owned locations and leave upstream Goodbase files unmodified so you can rebase on `upstream/main` cleanly:

- **Your Elixir app**: add a separate umbrella app under `app/apps/<your_app>` (scaffold with `cd app && mix goodbase.gen.app <name>`). See [`app/AGENTS.md`](app/AGENTS.md) for every extension point.
- **Your Elixir config**:
  - `app/config/user_app.exs` — imported by `config.exs` when present. Put all product config here, never in upstream `app/config/*.exs`.
  - `app/user_apps.exs` — read by `mix.exs` to choose which optional upstream apps (`goodbase_issues`, `goodbase_runtime`, `goodbase_support`, `goodbase_analytics`, `goodbase_webhooks`, `goodbase_realtime`, `goodbase_search`, and the opt-in `goodbase_cdc`, `goodbase_observability` and `goodbase_payments`) are active (`[exclude: [...]]`, `[only: [...]]`, or `[include: [:goodbase_cdc]]`). You may also delete optional apps you do not use. First-party plugins (`crm`, `chatgpt`, `flame`, `pgrest`, `routines`, `agent`, `webrtc`, `integrations`) are installed as standalone Mix dependencies (`agoodway/goodbase-plugin-*`) and admitted via `config :goodbase, :extra_plugins` in `app/config/user_app.exs`.
  - `app/user_deploy.exs` — read by the `just deploy*` commands. Lists your deployment environments and their providers, without secrets. See [deployment](docs/operations/deployment.md).
- **Your client templates**: Use any of `agoodway/goodbase-{astro,extension,web,ios,desktop,cli}` standalone or nested under your product repo's `clients/<name>` directory — you own all files inside your created client templates and receive upstream fixes by upgrading `@agoodway/goodbase-*`, `goodbase-client`/`goodbase-gpui`, or `agoodway/goodbase-swift`. Export backend contracts via `just export-client-contract <dir>` and `just export-plugin-contract <plugin-id> <dir>`.
- **Upstream files (do not modify)**:
  - `app/apps/goodbase`, `app/apps/goodbase_web`, and any optional `app/apps/goodbase_*` apps
  - Upstream `app/config/*.exs` files (except your `app/config/user_app.exs`)
  - `packages/**`
  - `crates/goodbase-*`
  - `sdks/swift/**`
  - `clients/cli/src/commands/base.rs`

If your product needs upstream behaviour that no config, behaviour, plug, or hook reaches, propose an upstream extension point with the `gb-rfc-issue-open` skill rather than editing upstream files.

## Optional Plugins

First-party plugins (`agoodway/goodbase-plugin-{crm,chatgpt,flame,pgrest,routines,agent,webrtc,integrations}`) ship as standalone Elixir Mix packages in private repositories, which return 404 without access from agoodway. They are admitted via `config :goodbase, :extra_plugins` in `app/config/user_app.exs`. See each plugin repository's `README.md` for its `:extra_plugins` host admission snippet, `user_app.runtime.exs` environment variables, and migration instructions.

## UI

Before designing or changing any page or component, read [DESIGN.md](DESIGN.md). Reuse Goodbase's shared UI components (`GoodBaseWeb.Components.*` in Phoenix, `@agoodway/goodbase-ui` in the web SPA, `goodbase_gpui::ui` and `gpui-kit` in the desktop client) rather than duplicating primitives.

## Admin CLI

`clients/cli` builds `goodbase`, the command line for product owners and superadmins who run the installation. Its README covers the layout. It is not for customers: build their CLI from the `agoodway/goodbase-cli` template, nested outside `clients/cli` (for example `clients/customer-cli`).

- Add commands for running your product in `clients/cli/src/commands/app.rs` (do not edit `src/commands/base.rs`).
- After adding a `superadmin: true` route in your user app, run `just cli spec-app` to refresh `clients/cli/src/commands/app_openapi.json` and add a matching command in `app.rs`. Other routes may have one but do not need it.
- Run `just cli check` to verify.

## Standalone clients

See [client templates](docs/clients/templates.md) for the web, iOS, desktop, extension, Astro and customer CLI repositories. Follow the selected template's own instructions and run its checks from its checkout. Product teams own their template files, including nested copies.

For product routes, run `just export-client-contract <dir>` here, then `just spec-app <dir>` in the web or iOS checkout using the same absolute directory. Register Phoenix Channels through `:api_channels` under the `app:<name>:<subtopic>` namespace. Keep Phoenix assets Mix-managed and independent of Bun.
