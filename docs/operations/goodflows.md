# GoodFlows checks

Run a named workflow from the repository root. GitHub Actions still runs the original checks alongside the GoodFlows jobs. A shadow result does not authorize publishing.

```sh
export PATH="$HOME/.local/bin:$PATH"
bash scripts/install_goodflows.sh
goodflows --version
goodflows validate --reject-overrides
goodflows run backend --reject-overrides --require-complete
```

Check that the executable reports 0.18.0. Version 0.17.0 cannot read `require_passed`. Refresh existing runner images before using this config. To roll back, revert the callers and config before downgrading the CLI.

## Choose the smallest workflow that covers the change

| Workflow | What it checks |
| --- | --- |
| `backend` | All umbrella apps, including opt-ins. Use `just check` for a product's selected apps and `just check-all` for the serial reference. |
| `contracts` | Phoenix OpenAPI snapshots for the web, Swift and Rust clients. |
| `scripts` | Both Python suites, including the Mix exporter. |
| `packages` and `typescript` | Bun workspace checks and client generation. Regeneration writes to the checkout. Start with a clean tree. |
| `rust` and `gpui` | Rust workspace and CLI checks, then the separate GPUI crate. Install the Linux libraries listed in [the Rust workflow](../../.github/workflows/rust-sdk.yml). |
| `swift` | Swift package tests on macOS with the [pinned plugin approval](../../.github/workflows/swift-sdk.yml). |
| `release-check` | Local SDK validation including the packed consumer and verified Rust package. It does not publish. |

`goodflows run ci --reject-overrides --require-complete` runs the seven Linux workflows with two slots across the entire graph. It serializes jobs that write to the same Mix and Cargo trees and runs package checks before regeneration. Actions invokes the individual workflows instead. Run Swift and release checks separately.

The backend needs local PostgreSQL on port 5432 with the test credentials in `app/config/test.exs` and permission to create databases. Each group creates and drops its own database. Set `TEST_SEED` to replay a failure. For `scripts` or `ci`, also point `DATABASE_URL` at a disposable development database and run `mix ecto.migrate` in `app/` first. The exporter starts the application.

## Keep downstream settings separate

Upstream CI rejects overrides. In a downstream repository, commit shared changes in `goodflows.repo.toml` and omit `--reject-overrides` in your own callers. Keep personal changes in `goodflows.local.toml`, which CI ignores. Arrays replace entire lists, including `require_passed`. Use `goodflows config show` to inspect the merged result and `--base-only` to run without either layer. Selecting `--config` alone still loads sibling overrides.

Each workflow requires its own substantive jobs. The caller's `--require-passed` list adds requirements only at the root. Preserve the CLI exit code. Use `--jobs`, `--failed` or `--no-require-passed` only for diagnosis, never with `--require-complete`.

## Reporting is opt-in

The upstream config has no upload destination. To enable reporting in a downstream repository, add this to `goodflows.repo.toml`:

```toml
[reporting]
project_env = "GOODFLOWS_PROJECT"
history = true
```

Keep `GOODFLOWS_PROJECT`, `GOODFLOWS_URL`, `GOODFLOWS_API_KEY` and publishing secrets out of PR, fork and shadow runs. Check the environment after shell initialization. `--no-history` controls local history only.

For a trusted downstream run, set the project slug and server origin in trusted runner settings and supply a scoped key through the secret store. Use `--require-reporting` only if receipt is mandatory. Missing reporting prerequisites then exit 2, and an unacknowledged root or child exits 1. Use `goodflows last` to inspect execution before retrying delivery with `goodflows reports upload <run-directory>`.
