# Client Templates & SDK Distribution

Goodbase ships five standalone client templates (`agoodway/goodbase-{astro,extension,web,ios,desktop}`) backed by versioned SDKs published from Goodbase (`@agoodway/goodbase-*` on npm, `goodbase-client` and `goodbase-gpui` on crates.io, and [agoodway/goodbase-swift](https://github.com/agoodway/goodbase-swift) for SwiftPM). `clients/cli`, `packages/*`, `crates/*`, and `sdks/swift/` remain in `agoodway/goodbase`.

## Template and SDK ownership

| Template / SDK | Sibling dir | GitHub repo (`agoodway`) | Distributed SDK dependencies |
| --- | --- | --- | --- |
| Astro site | `../goodbase-astro` | [agoodway/goodbase-astro](https://github.com/agoodway/goodbase-astro) | `@agoodway/goodbase-theme`, `@agoodway/goodbase-ui` |
| Browser extension | `../goodbase-extension` | [agoodway/goodbase-extension](https://github.com/agoodway/goodbase-extension) | `@agoodway/goodbase-theme`, `@agoodway/goodbase-ui`, `@agoodway/goodbase-api-client` |
| Web SPA | `../goodbase-web` | [agoodway/goodbase-web](https://github.com/agoodway/goodbase-web) | `@agoodway/goodbase-{theme,ui,api-client,react,search-react,webmcp,webmcp-react}` |
| iOS starter | `../goodbase-ios` | [agoodway/goodbase-ios](https://github.com/agoodway/goodbase-ios) | [agoodway/goodbase-swift](https://github.com/agoodway/goodbase-swift) (`GoodBaseAPI`, `GoodBaseScope`, `GoodBaseMobile`), `@agoodway/goodbase-api-client` (codegen) |
| Desktop starter | `../goodbase-desktop` | [agoodway/goodbase-desktop](https://github.com/agoodway/goodbase-desktop) | `goodbase-client`, `goodbase-gpui` |

## Isolation Verification

Use `scripts/test_client_template.sh <name> <candidate-dir>` to copy a template candidate into a fresh directory outside the Goodbase checkout without Git metadata, build outputs, or warm caches, reject any escaping symlinks, and run its standalone checks:

```bash
bash scripts/test_client_template.sh web ../goodbase-web
bash scripts/test_client_template.sh astro ../goodbase-astro
bash scripts/test_client_template.sh extension ../goodbase-extension
bash scripts/test_client_template.sh ios ../goodbase-ios
bash scripts/test_client_template.sh desktop ../goodbase-desktop
```

## Standalone vs Nested Product Layouts

Every template supports both:
- **Standalone checkout:** Clone or create directly from the GitHub template repository (`goodbase-<name>`).
- **Nested product layout:** Place the template's files under `clients/<name>` inside a product repository; its local lockfile (`bun.lock`, `Package.resolved`, or `Cargo.lock`) governs dependency resolution independently of any parent workspace.

## Backend Fixture Parity

Canonical plugin page and management JSON fixtures live under `app/apps/goodbase_web/test/fixtures/`. Each template ships pinned local copies in its own test suite (recording the source revision and SHA-256 hashes) so standalone tests run with zero backend checkout present.
