## Goodbase ownership

Flag downstream changes to Goodbase-owned files as review findings, including additions inside protected directories, edits, renames and deletions. Cite the affected path and line, explain the rebase risk and suggest the product extension point. If no hook fits, recommend an upstream RFC via `gb-rfc-issue-open`.

Use the ownership rules in `AGENTS.md` and `app/AGENTS.md`.

- **Elixir** — Flag changes in `app/apps/goodbase/`, `app/apps/goodbase_web/`, optional Goodbase apps and upstream `app/config/*.exs`. Use `app/apps/<your_app>/`, `app/config/user_app.exs`, its environment and runtime overrides, and `app/user_apps.exs`. Allow intentional removal of a whole optional app and edits to `app/apps/goodbase_web/assets/js/user_app.js` and `app/apps/goodbase_web/assets/css/user_app.css`.
- **SDKs** — Flag changes in `packages/**`, `crates/goodbase-*` and `sdks/swift/**`. Standalone and nested template copies belong to the product.
- **CLI** — Flag changes to `clients/cli/src/commands/base.rs`. Put commands for running the product in `clients/cli/src/commands/app.rs`, and customer commands in the product's copy of the `goodbase-cli` template.

Exclude unchanged imports from upstream updates and reproducible generated output required by product changes (such as `just cli spec-app`). Review local conflict resolutions and flag manual edits to generated files.
