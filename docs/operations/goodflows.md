# GoodFlows checks

GitHub Actions runs the eight checks below when a pull request opens, reopens or receives new commits, on every push to `main`, including merges, and on pushes of tags matching `v*`, such as `v0.1.0-alpha.1`. Pushes to other branches run them only through a pull request. Pushing a tag does not publish SDKs.

New commits cancel older runs of the same workflow on that PR. Each push to `main` and each tag gets its own run.

A failed check fails its Actions workflow. To block merges, require these GitHub Actions checks in the protection rules for `main`:

| GitHub check | GoodFlows workflow |
| --- | --- |
| `backend` | `backend` |
| `goodflows-packages` | `packages` |
| `goodflows-scripts` | `scripts` |
| `upstream` | `contracts` |
| `core-and-cli` | `rust` |
| `goodbase-gpui` | `gpui` |
| `generation` | `typescript` |
| `swift-sdk` | `swift` |

The manual [SDK Release workflow](../../.github/workflows/sdk-release.yml) requires both `gates` and `swift-gate` to pass. `local-dry-run` checks the SDKs without publishing. `publish-npm` publishes only the seven npm packages. `publish` also releases Rust and Swift.

Before publishing, configure [npm trusted publishing](https://docs.npmjs.com/trusted-publishers/) on **each package** for GitHub Actions, owner `agoodway`, repository `goodbase`, workflow `sdk-release.yml`, with no environment. The npm job uses GitHub's identity token and requests provenance. Bun packs the tarballs so workspace dependencies resolve to versions.

Give all seven manifests unused versions, refresh `bun.lock` with `bun install`, and run `local-dry-run` on the release commit. The workflow's `tag` input only tags Swift. npm uses the manifest versions and updates `latest`, even for prereleases. After release, check each package's provenance link on npm against the release commit.

Run a named workflow locally from the repository root:

```sh
export PATH="$HOME/.local/bin:$PATH"
bash scripts/install_goodflows.sh
goodflows --version
goodflows validate --reject-overrides
goodflows run backend --reject-overrides --require-complete
```

Check that the executable reports 0.20.0. Refresh older runner images with the installer above. To keep writing caches for older clients, set `GOODFLOWS_CACHE_COMPRESSION=gzip` instead of downgrading.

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

`goodflows run ci --reject-overrides --require-complete` runs the seven Linux workflows with two slots across the entire graph. It serializes jobs that write to the same Mix and Cargo trees and runs package checks before regeneration. Run Swift and release checks separately.

GitHub Actions invokes the individual workflows. The backend runs two jobs at a time after the build snapshot. Each uses its own copy of the build.

The backend needs local PostgreSQL on port 5432 with the test credentials in `app/config/test.exs` and permission to create databases. Each group creates and drops its own database. Set `TEST_SEED` to replay a failure. For `scripts` or `ci`, also point `DATABASE_URL` at a disposable development database and run `mix ecto.migrate` in `app/` first. The exporter starts the application.

## Keep downstream settings separate

Upstream CI rejects overrides. In a downstream repository, commit shared changes in `goodflows.repo.toml` and omit `--reject-overrides` in your own callers. Keep personal changes in `goodflows.local.toml`, which CI ignores. Arrays replace entire lists, including `require_passed`. Use `goodflows config show` to inspect the merged result and `--base-only` to run without either layer. Selecting `--config` alone still loads sibling overrides.

Each workflow requires its own substantive jobs. The caller's `--require-passed` list adds requirements only at the root. Preserve the CLI exit code. Use `--jobs`, `--failed` or `--no-require-passed` only for diagnosis, never with `--require-complete`.

## Share build caches without uploading run history

GitHub Actions caches Mix dependencies, their compiled test builds, Dialyzer tables and the GPUI build directory. It rebuilds the Goodbase apps and runs every check even on cache hits. Only successful jobs on pushes to `main` save missing entries. PRs and tags can reuse them without a GoodFlows key. The keys include the platform, toolchain, GoodFlows configuration and dependency manifests.

Keep the repository cache limit at GitHub's included 10 GB. GitHub evicts old entries as the cache fills. Use standard GitHub-hosted runners to keep public repository runs free.

For a trusted Goodbase checkout, supply `GOODFLOWS_CACHE_KEY` through your secret store, then run:

```sh
export GOODFLOWS_PROJECT=goodbase
export GOODFLOWS_URL=https://app.goodflows.dev
goodflows run gpui --reject-overrides --require-complete
```

Use a read-only cache key on developer machines. The CLI falls back to `GOODFLOWS_API_KEY` if there is no cache key. Keep both credentials out of untrusted checkouts. Without a project, URL or key, local caching still works. Existing build trees take precedence over local archives, then remote archives. A clean checkout with an empty local store reports `exact, remote` on a matching entry.

GoodFlows write keys expire within 24 hours and need rotation. A read-only key can reuse caches populated by a trusted writer.

## Reporting is opt-in

`[reporting]` identifies the cache project, but `history = false` disables run uploads. To enable reporting in a downstream repository, add this to `goodflows.repo.toml`:

```toml
[reporting]
project_env = "GOODFLOWS_PROJECT"
history = true
```

Keep reporting and publishing credentials out of PRs, forks and dry runs. Check the environment after shell initialization. `--no-history` controls local history only.

For a trusted downstream run, set the project slug and server origin in trusted runner settings and supply a scoped key through the secret store. Use `--require-reporting` only if receipt is mandatory. Missing reporting prerequisites then exit 2, and an unacknowledged root or child exits 1. Use `goodflows last` to inspect execution before retrying delivery with `goodflows reports upload <run-directory>`.
