# Goodbase documentation

This index links to the guides for building, extending, operating, and testing an application on Goodbase.

Start with [DESIGN.md](../DESIGN.md) before changing UI pages or components. For client tooling and SDKs, see the [admin CLI](../clients/cli/README.md), [Client templates and SDKs](clients/templates.md), the [Swift SDK](../sdks/swift/README.md), the Rust crates under `crates/`, and the npm packages `@agoodway/goodbase-`[api-client](../packages/api-client/README.md), [react](../packages/react/README.md), [theme](../packages/theme/README.md), [ui](../packages/ui/README.md), `search-react`, `webmcp`, and `webmcp-react`.

## Start here

- [Getting started](getting-started.md). Clone Goodbase, generate your umbrella app, run locally, and deploy.
- [GoodBase umbrella](core/umbrella.md). Review the umbrella layout, optional app scoping, and worktree databases.
- [Platform services](core/platform-services.md). Configure Vault encryption, caching, feature flags, settings, saved views, email, the audit log, and file storage.
- [Distributed processes and rate limiting](core/distributed.md). Configure Horde, Durex checkpointing, and Hammer rate limiting.

## Authentication and access

- [Authentication, roles, and permissions](auth/authentication.md). Configure login methods, RBAC, and impersonation.
- [Service accounts](auth/service-accounts.md). Create non-human identities, API keys, `client_credentials` OAuth clients, and trusted internal executions.
- [OAuth grant lifecycle](auth/oauth-grant-lifecycle.md). Track API grant families, generations, revocation, and socket authorization.
- [iOS OAuth setup](auth/ios-oauth.md). Configure PKCE sign-in and native client registration for the SwiftUI starter.
- [Browser extension OAuth setup](auth/extension-oauth.md). Register PKCE clients for Chromium and Firefox WXT extensions.

## Extensibility, hooks, and plugins

- [Domain extensions](extensibility/domain.md). Add account lifecycle hooks, scope loaders, policies, metadata, and audit sinks.
- [Web extensions](extensibility/web.md). Wire custom routers, dashboard layouts, settings sections, API routes, and channels.
- [Platform extensions](extensibility/platform.md). Register installation catalogs, OAuth and MCP scopes, notification channels, templates, and Vault key sources.
- [Registries and installation services](extensibility/registries.md). Extend saved views, the command palette, cache inspection, settings, rate limits, and storage.
- [Hooks](extensibility/hooks.md). Declare `GoodBase.Hooks.Source` and `GoodBase.Hooks.Provider` modules in downstream apps.
- [Account hook delivery](extensibility/hooks-delivery.md). Configure durable projections, live subscriptions, and `hooks_deliver` operations.
- [Account hook rules](extensibility/hook-rules.md). Use the `/dashboard/accounts/:account_slug/plugin-rules` UI, rule engine, and preview contract.
- [Hex plugins and schema upgrades](extensibility/plugins.md). Admit plugins, declare manifests, run migrations, and retire plugins.
- [Plugin testing](extensibility/plugin-testing.md). See the tests, budgets and units each plugin repository ships.
- [Plugin activation](extensibility/plugin-activation.md). Manage installation, managed, and account activation modes, Vault namespaces, and drain budgets.

## Optional apps and features

- [Payments](features/payments.md). Enable opt-in Stripe billing, plans, entitlements, credits, and Billing Meters.
- [Account profiles](features/account-profiles.md). Apply layered policy limits, usage limits, system profiles, and alerts.
- [Shared spending](features/spending.md). Enforce transactional provider spend caps, maintenance jobs, and category backfills.
- [Metering a provider](features/provider-adapters.md). Implement `GoodBase.Spending.Adapter` for paid external calls.
- [Notifications and push delivery](features/notifications.md). Send in-app notifications, manage preferences, and configure Apple Push Notification service.
- [Realtime invalidations](features/realtime.md). Subscribe to account-scoped `ChangesChannel` invalidations with React and API client hooks.
- [Webhooks](features/webhooks.md). Deliver signed outbound Standard Webhooks and process inbound webhooks through the inbox and plugin receivers.
- [Support](features/support.md). Run the chat widget, ticket portal, admin console, AI responder, and support hooks.
- [Analytics](features/analytics.md). Track page views and events locally with GoodAnalytics.
- [Error tracking](features/error-tracking.md). Capture errors in Postgres, forward to GoodIssues Cloud, and configure OpenTelemetry and health checks.
- [Change data capture](features/cdc/README.md). Stream PostgreSQL logical replication changes and configure [triggers](features/cdc/triggers.md), [actions](features/cdc/actions.md), [routine summaries](features/cdc/routine-summaries.md), [service workflows](features/cdc/service-workflows.md), and [integration testing](features/cdc/integration-testing.md).
- [Observability](../app/apps/goodbase_observability/README.md). Record outcomes and latency by minute and build for each operation the feature catalog names.
- [Search](features/search/README.md). Run full-text and pgvector retrieval with guides for [operations](features/search/operations.md) and [evaluation](features/search/evaluation.md).

## MCP and AI interfaces

- [OAuth and MCP](mcp/overview.md). Configure the OAuth 2.1 server, MCP tools, resources, and token lifetimes.
- [MCP Apps](mcp/apps/README.md). Build interactive MCP views, cover [packaging](mcp/apps/build.md) and [forms](mcp/apps/forms.md), and run [blue/green rollouts](mcp/apps/rollout.md).
- [WebMCP](mcp/webmcp.md). Expose experimental browser-agent reads, confirmation-gated writes, and local DOM actions.

## Runtime and diagnostics

- [GoodBase Runtime](runtime/README.md). Inspect a local development VM, replay LiveView workloads, trace OTP calls, and run offline verification.
- [Local MCP setup](runtime/mcp-setup.md). Configure coding-agent MCP clients with `just mcp` for Tidewave and Runtime.
- [Runtime in production](runtime/production.md). Run audited, tenant-scoped, read-only production inspection.

## Operations and deployment

- [GoodFlows checks](operations/goodflows.md). Run the upstream checks locally and configure a downstream repository.
- [Coordinated deployment](operations/deployment.md). Run Ed25519-signed deploys to named environments, with recovery steps.
- [Deploy runner and adapter contract](operations/deploy-runner.md). Read the `GoodBase.Deploy` coordinator rules and termination budgets.
- [Fly.io deployment adapter](operations/deploy-fly.md). Configure `GoodBase.Deploy.Fly` hosts and releases.
- [Docker over SSH adapter](operations/deploy-ssh.md). Run single-host blue/green deploys with `GoodBase.Deploy.SSH`.
- [Data migrations](operations/data-migrations.md). Run phased pre, post, and background data migrations and monitor `/admin/data-migrations`.
- [Workloads](operations/workloads.md). Split web and PgFlow worker roles with `GOODBASE_WORKLOADS`.
- [Setup checks](operations/setup-checks.md). Run the `/admin/setup` checklist, `mix goodbase.setup` and the background recheck.

## Clients and API

- [Client templates and SDKs](clients/templates.md). Choose from the standalone Astro, browser extension, web, iOS, desktop, and customer CLI templates.
- [JSON API](clients/json-api.md). Authenticate `/api/v1` requests, check scopes and permissions, export OpenAPI specs, and add product routes.
