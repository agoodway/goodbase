# Goodbase

> [!WARNING]
> **Status: ALPHA.** Goodbase is under active early development. APIs, database schemas, configuration, extension points, umbrella apps, and starter clients are still evolving and may change between commits without deprecation notices. Treat Goodbase as experimental, review upstream changes carefully before rebasing, and expect breaking changes until components graduate out of alpha.

Goodbase is an open-source Elixir and Phoenix umbrella starter. The [admin CLI](clients/cli/README.md) and the [standalone client templates](docs/clients/templates.md) share a versioned JSON API. The web and iOS starters also use Phoenix Channels for live updates.

Goodbase ships accounts, roles and permissions, notifications, impersonation, an OAuth 2.1 + PKCE and MCP server, saved views, Liquid email templates, audit logging, feature flags, runtime app settings, distributed caching and processes (with optional Durex GenServer state checkpointing), rate limiting, and optional umbrella apps for webhooks, error tracking, search, support, analytics, realtime invalidations, and runtime inspection.

Your product lives in its own app under `app/apps/` with configuration in `app/config/user_app.exs`, leaving Goodbase's upstream apps unedited so you can rebase on upstream fixes and features without conflicts.

To explore a feature with a coding agent, try [`gb-brainstorm`](.agents/skills/gb-brainstorm/SKILL.md). For example, “Use gb-brainstorm to help me think through why reviewers miss requests. What can our existing notifications do for them?” To take an idea to a deployed first feature, try [`gb-mvp`](.agents/skills/gb-mvp/SKILL.md), for example “Use gb-mvp to build a first version where office managers log repair requests.”

## Quick start

CI tests Goodbase with these versions:

| Requirement | Version |
| --- | --- |
| Elixir | 1.19.4 |
| Erlang/OTP | 27.3.4 |
| PostgreSQL | 17 (15 is the oldest supported) |
| [`just`](https://just.systems) | 1.40 or newer |

PostgreSQL must listen on `localhost:5432` and have a `postgres` superuser with the password `postgres`. [mise](https://mise.jdx.dev/getting-started.html) installs the rest. [Getting started](docs/getting-started.md#1-make-your-copy) has the steps for a Mac.

```bash
git clone https://github.com/agoodway/goodbase
cd goodbase
mise trust && mise install
just setup
just up
```

Open [localhost:4000](http://localhost:4000) and log in as `user@example.com` with the password `password1234password1234`. To build your product on Goodbase, continue with [Getting started](docs/getting-started.md).

## Components and status

### Umbrella apps (`app/apps/`)

| App | Scope | Status | Description |
| --- | --- | --- | --- |
| [`goodbase`](app/apps/goodbase) | Core | `ALPHA` | Core domain logic: accounts, roles and permissions, notifications, impersonation, OAuth 2.1 + PKCE, MCP server, saved views, Liquid email templates, audit logging, feature flags, runtime settings, distributed caching/processes, and rate limiting. |
| [`goodbase_web`](app/apps/goodbase_web) | Core | `ALPHA` | Phoenix web interface, LiveView dashboard, admin console, `/api/v1` JSON API, and Phoenix Channels. |
| [`goodbase_cdc`](app/apps/goodbase_cdc) | Opt-in | `ALPHA` | PostgreSQL logical replication change data capture, account-scoped routing, and authorized triggers. Select the app, then [configure capture](docs/features/cdc/README.md#host-configuration) separately. |
| [`goodbase_observability`](app/apps/goodbase_observability) | Opt-in | `ALPHA` | Outcomes and latency by minute and build for each operation the feature catalog names. Collection defaults to off. |
| [`goodbase_payments`](app/apps/goodbase_payments) | Opt-in | `ALPHA` | Stripe billing, plans, entitlements, credits, and Billing Meters. Requires `goodbase_webhooks`. Select the app, then [configure Stripe](docs/features/payments.md). |
| [`goodbase_analytics`](app/apps/goodbase_analytics) | Optional | `ALPHA` | App-wide and per-account page view and event tracking with GoodAnalytics. |
| [`goodbase_issues`](app/apps/goodbase_issues) | Optional | `ALPHA` | Local error tracking (`/admin/errors`), GoodIssues Cloud forwarding, monitoring, OpenTelemetry, and cloud IP blocking. |
| [`goodbase_realtime`](app/apps/goodbase_realtime) | Optional | `ALPHA` | Account-scoped realtime resource invalidations over Phoenix Channels. |
| [`goodbase_runtime`](app/apps/goodbase_runtime) | Optional | `ALPHA` | Local BEAM VM inspection, LiveView workload replay, and optional audited production reads. |
| [`goodbase_search`](app/apps/goodbase_search) | Optional | `ALPHA` | Authorized query filtering, managed keyword indexing, optional embeddings, and cited retrieval. |
| [`goodbase_support`](app/apps/goodbase_support) | Optional | `ALPHA` | Sticky LiveView support chat widget, customer ticket portal, superadmin console, and optional AI responder. |
| [`goodbase_webhooks`](app/apps/goodbase_webhooks) | Optional | `ALPHA` | Signed outbound webhooks (Standard Webhooks) with retries/redelivery and a durable inbound webhook inbox. |

### First-party plugins (`agoodway/goodbase-plugin-*`)

**In Development** — All eight plugins live in separate repositories. **These repositories are private**, so links to them return 404 and installing one needs access granted by agoodway. To enable a plugin, add it as a Mix dependency and register it with `config :goodbase, :extra_plugins`. See the [plugin guide](docs/extensibility/plugins.md) for host configuration.

- `goodbase-plugin-crm` — Account-scoped contacts, companies, and vCard transfers.
- `goodbase-plugin-chatgpt` — ChatGPT MCP app distribution and auditing helpers.
- `goodbase-plugin-flame` — Elastic FLAME compute pools and admin console.
- `goodbase-plugin-pgrest` — PostgREST v14-compatible REST API (`/rest/v1`), disabled by default.
- `goodbase-plugin-routines` — Exposes PgFlow flows, Jido actions, and Jido agents over MCP.
- `goodbase-plugin-agent` — Conversational AI agents, approvals, schedules, and spending controls.
- `goodbase-plugin-webrtc` — Audio/video rooms, 1:1 calls, WHIP/WHEP, recording, and media endpoints.
- `goodbase-plugin-integrations` — External account OAuth connections, refresh, proofs, and retention.

### Clients

The Rust CLI lives in this repository. The six starter templates each have their own repository. See [Client templates and SDK distribution](docs/clients/templates.md) for repository layouts and [goodbase-swift](https://github.com/agoodway/goodbase-swift) for the Swift package.

| Client | Status | Description |
| --- | --- | --- |
| [Astro](https://github.com/agoodway/goodbase-astro) | `ALPHA` | Static marketing site with Starlight docs, blog, changelog and optional Support and Analytics. |
| [Web](https://github.com/agoodway/goodbase-web) | `ALPHA` | TanStack Router + TanStack Query + Tailwind CSS v4 starter SPA consuming `/api/v1` and Phoenix Channels. |
| [iOS](https://github.com/agoodway/goodbase-ios) | `ALPHA` | SwiftUI starter for iPhone and iPad (iOS 18+) with offline reads, Phoenix Channels, push notifications, and deep links. |
| [`clients/cli`](clients/cli/README.md) | `ALPHA` | Admin CLI for product owners: superadmin commands, `goodbase runtime` inspection and `/api/v1`. |
| [Customer CLI](https://github.com/agoodway/goodbase-cli) | `ALPHA` | Rust starter for the command line you give your customers, with browser sign-in and API keys. |
| [Browser extension](https://github.com/agoodway/goodbase-extension) | `ALPHA` | WXT Manifest V3 browser extension starter for Chrome and desktop Firefox. |
| [Desktop](https://github.com/agoodway/goodbase-desktop) | `ALPHA` | Native Rust desktop starter built with GPUI and the Goodbase Rust SDK. |

## Documentation

- [docs/README.md](docs/README.md): Master documentation index for all platform, extensibility, feature, MCP, and operations guides.
- [Getting started](docs/getting-started.md): Forking or cloning Goodbase, adding your product app, and staying current with upstream.
- [GoodBase Umbrella](docs/core/umbrella.md): Umbrella architecture, optional apps, and worktree databases.
- [WebMCP guide](docs/mcp/webmcp.md) **(Experimental, off by default)** shows how to expose UI actions, authorized reads, and user-confirmed writes to browser agents in LiveView and React.
- [clients/cli/README.md](clients/cli/README.md): Admin CLI for product owners. For a CLI to give your customers, use the [customer CLI template](https://github.com/agoodway/goodbase-cli).
- [GoodBase Runtime](docs/runtime/README.md) shows how to inspect a development VM, diagnose a LiveView save and compare runs. The [operator guide](docs/runtime/production.md) covers optional production reads.
- [DESIGN.md](DESIGN.md): UI design system and shared component rules.
- [AGENTS.md](AGENTS.md): Agent guidelines for building a product on Goodbase and extending it without modifying upstream files. To work on Goodbase itself, see [`.agents/skills/gb-develop/SKILL.md`](.agents/skills/gb-develop/SKILL.md).

## Contributing

**Every code contribution requires an RFC-style GitHub issue before any code is written or any pull request is opened. Pull requests opened without an RFC-style GitHub issue will be rejected.**

Opening an RFC issue first lets contributors and maintainers discuss the problem, design tradeoffs, and Goodbase's upstream vs. user-app ownership boundary before anyone invests time writing code. If you only want to report broken behavior without proposing a fix, open a bug report instead.

### How to report a bug

If you suspect a security vulnerability, follow the [security policy](SECURITY.md) and [report it privately](https://github.com/agoodway/goodbase/security/advisories/new). Do not open a public bug report or RFC.

1. **Using a coding agent (recommended):** Run the repository's `gb-bug-issue-open` skill ([`.agents/skills/gb-bug-issue-open/SKILL.md`](.agents/skills/gb-bug-issue-open/SKILL.md), also linked at `.claude/skills/gb-bug-issue-open`). It checks for duplicate issues, drafts the report in the expected format, and opens the GitHub issue once you review and approve it.
2. **Manually on GitHub:** Open a [new bug report](https://github.com/agoodway/goodbase/issues/new?template=bug.yml) using the bug report template ([`.github/ISSUE_TEMPLATE/bug.yml`](.github/ISSUE_TEMPLATE/bug.yml), titled `Bug: <short description of the broken behavior>`) covering these sections:
   - `Summary`: What breaks, who is affected, and how often.
   - `Steps to reproduce`: Prerequisites and numbered steps, or known triggers for intermittent failures.
   - `Expected behavior`: What should happen.
   - `Actual behavior`: What happened, including relevant redacted errors or logs.
   - `Environment`: Goodbase revision, relevant versions, enabled optional apps, and configuration if known.

Leave out credentials and private data. You can report a bug without proposing a fix; if you plan to contribute a fix, link the bug report in an RFC issue before writing code.

### How to open an RFC issue

1. **Using a coding agent (recommended):** Run the repository's `gb-rfc-issue-open` skill ([`.agents/skills/gb-rfc-issue-open/SKILL.md`](.agents/skills/gb-rfc-issue-open/SKILL.md), also linked at `.claude/skills/gb-rfc-issue-open`). It checks existing issues and current extension points in the codebase, drafts the RFC in the expected format, and opens the GitHub issue once you review and approve it.
2. **Manually on GitHub:** Open a [new RFC issue](https://github.com/agoodway/goodbase/issues/new?template=rfc.yml) using the RFC proposal template ([`.github/ISSUE_TEMPLATE/rfc.yml`](.github/ISSUE_TEMPLATE/rfc.yml), titled `RFC: <short description of the proposed change>`) covering these sections:
   - `Summary`: What you are proposing and the intended outcome.
   - `Motivation`: The concrete problem or use case, and why existing config, behaviours, or hooks do not solve it.
   - `Proposed design`: Public APIs, extension points, configuration, schema, or UI/API/MCP/CLI changes.
   - `Ownership boundary and compatibility`: Which apps are touched, how downstream user apps rebase cleanly, and whether optional apps stay removable.
   - `Alternatives considered`: Other approaches you weighed, including keeping the change in a user app.
   - `Open questions`: Tradeoffs or decisions you want feedback on before implementation.
   - `Scope and non-goals`: What is explicitly out of scope.

Wait for alignment in the RFC issue discussion before writing code, and link the RFC issue in your pull request when you open it.

## License

Goodbase is released under the [MIT License](LICENSE).
