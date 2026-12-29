# Client templates and SDK distribution

Goodbase ships six standalone client templates in separate GitHub repositories: `agoodway/goodbase-astro`, `agoodway/goodbase-extension`, `agoodway/goodbase-web`, `agoodway/goodbase-ios`, `agoodway/goodbase-desktop`, and `agoodway/goodbase-cli`. Each template consumes versioned SDKs published from this repository: `@agoodway/goodbase-*` packages on npm, `goodbase-client` and `goodbase-gpui` on crates.io, and [agoodway/goodbase-swift](https://github.com/agoodway/goodbase-swift) for SwiftPM. The source directories `clients/cli`, `packages/*`, `crates/*`, and `sdks/swift/` stay in `agoodway/goodbase`.

There are two command lines. `clients/cli` builds `goodbase`, the [admin CLI](../../clients/cli/README.md) that product owners use to run their installation. The `goodbase-cli` template is a starter for the CLI you give your customers, and has no admin commands.

## Template and SDK ownership

| Template or SDK | Sibling dir | GitHub repo under `agoodway` | Distributed SDK dependencies |
| --- | --- | --- | --- |
| Astro site | `../goodbase-astro` | [agoodway/goodbase-astro](https://github.com/agoodway/goodbase-astro) | `@agoodway/goodbase-theme`, `@agoodway/goodbase-ui` |
| Browser extension | `../goodbase-extension` | [agoodway/goodbase-extension](https://github.com/agoodway/goodbase-extension) | `@agoodway/goodbase-theme`, `@agoodway/goodbase-ui`, `@agoodway/goodbase-api-client` |
| Web SPA | `../goodbase-web` | [agoodway/goodbase-web](https://github.com/agoodway/goodbase-web) | `@agoodway/goodbase-theme`, `@agoodway/goodbase-ui`, `@agoodway/goodbase-api-client`, `@agoodway/goodbase-react`, `@agoodway/goodbase-search-react`, `@agoodway/goodbase-webmcp`, `@agoodway/goodbase-webmcp-react` |
| iOS starter | `../goodbase-ios` | [agoodway/goodbase-ios](https://github.com/agoodway/goodbase-ios) | [agoodway/goodbase-swift](https://github.com/agoodway/goodbase-swift) libraries `GoodBaseAPI`, `GoodBaseScope`, and `GoodBaseMobile`; `@agoodway/goodbase-api-client` for codegen |
| Desktop starter | `../goodbase-desktop` | [agoodway/goodbase-desktop](https://github.com/agoodway/goodbase-desktop) | `goodbase-client`, `goodbase-gpui` |
| Customer CLI | `../goodbase-cli` | [agoodway/goodbase-cli](https://github.com/agoodway/goodbase-cli) | `goodbase-client` |

## Isolation verification

Run `scripts/test_client_template.sh <name> <candidate-dir>` to verify that a template builds and passes tests on its own. The script copies the candidate into a temporary directory outside the Goodbase checkout without Git metadata, build outputs, or warm caches, rejects any symlink that resolves outside the candidate root, and runs the template's install and check commands against fresh caches. For `ios`, it runs `just check-generated` everywhere and also runs `just check` on macOS.

```bash
bash scripts/test_client_template.sh web ../goodbase-web
bash scripts/test_client_template.sh astro ../goodbase-astro
bash scripts/test_client_template.sh extension ../goodbase-extension
bash scripts/test_client_template.sh ios ../goodbase-ios
bash scripts/test_client_template.sh desktop ../goodbase-desktop
bash scripts/test_client_template.sh cli ../goodbase-cli
```

## Standalone and nested product layouts

Every template works in either layout:

- **Standalone checkout.** Clone the template or create a new repository from `agoodway/goodbase-<name>`.
- **Nested product layout.** Place the template's files under `clients/<name>` inside your product repository. Its own lockfile, whether `bun.lock`, `Package.resolved`, or `Cargo.lock`, resolves dependencies independently of any parent workspace. `clients/cli` holds the admin CLI, so give the customer CLI another directory, such as `clients/customer-cli`.

## Backend fixture parity

Canonical plugin page and management JSON fixtures live under `app/apps/goodbase_web/test/fixtures/`, split between `native_plugin/` and `plugins/management.json`. Each template keeps pinned local copies in its own test suite along with the source revision and SHA-256 hashes, so standalone template tests run without a backend checkout.
