# Goodbase

Goodbase is a base repo: a starter that users clone to get a working web app, MCP server, OpenAPI API, and the rest of the plumbing a new product needs. It is an Elixir umbrella in `app/`.

## Ownership boundary

The repo is split by who maintains the code, so that users can rebase on upstream to pull updates and bug fixes.

- **Upstream apps**: `apps/goodbase` and `apps/goodbase_web`, plus the optional `apps/goodbase_routines` (depends only on `apps/goodbase`), `apps/goodbase_webhooks` (depends on `apps/goodbase` and `apps/goodbase_web`), `apps/goodbase_issues` (depends on `apps/goodbase` and `apps/goodbase_web`), `apps/goodbase_support` (depends on `apps/goodbase` and `apps/goodbase_web`), `apps/goodbase_analytics` (depends on `apps/goodbase` and `apps/goodbase_web`), and the default-off `apps/goodbase_pgrest` (depends on `apps/goodbase` and `apps/goodbase_web`). A user may delete any optional app. We maintain these. Users leave them unmodified.
- **User app**: a separate app the user adds under `apps/`. All of their product code lives there.
- **User config**: `app/config/user_app.exs`, which `config.exs` imports when it exists, and `app/user_apps.exs`, which `mix.exs` reads to choose which optional apps are active (`[exclude: [...]]` or `[only: [...]]`). Upstream never ships or edits either file. A user app's config goes in `user_app.exs`, never in the upstream config files.

Every change to an upstream app must keep a user's rebase clean:

- Keep upstream apps generic. Product-specific behaviour belongs in the user app.
- When a user app needs to change upstream behaviour, give it an extension point in the upstream app (config, a behaviour, a plug, a router hook) and have the user app use that.
- Upstream apps never depend on a user app. The dependency runs from the user app to the upstream apps.

## UI

Before designing or changing any page or component, read [DESIGN.md](DESIGN.md). Place a shared component by its placement order: the page, then a UI pattern module, and a feature module only for UI truly specific to a feature.

## Verification drivers

Drive verification runs in the agent's own session.

## CLI

`clients/cli` is the starter Rust command-line client for `/api/v1`. Its README covers the layout.

- Upstream's commands are in `src/commands/base.rs`. A user's go in `src/commands/app.rs`, which upstream ships empty and never edits.
- A new API route needs `just cli spec` to refresh the `openapi.json` snapshot, then a command for it. A test fails until both are done.
- `just cli check` is its gate.
