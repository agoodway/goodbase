# Goodbase documentation

Everything you need to build, extend, operate, and test an application on Goodbase.

- **Visual design system:** [DESIGN.md](../DESIGN.md)
- **CLI & SDKs:** [goodbase CLI](../clients/cli/README.md), [Client templates & SDKs](clients/templates.md), [Swift SDK](../sdks/swift/README.md), and npm packages (`@agoodway/goodbase-`[api-client](../packages/api-client/README.md), [react](../packages/react/README.md), [theme](../packages/theme/README.md), [ui](../packages/ui/README.md))

## Start here

- [Getting started](getting-started.md) — clone Goodbase, scaffold your umbrella app, run locally, and deploy
- [GoodBase Umbrella](core/umbrella.md) — umbrella structure, scoping optional apps, and worktree databases
- [Platform services](core/platform-services.md) — Vault encryption, cache, feature flags, settings, saved views, email, audit log, and file storage
- [Distributed processes & rate limiting](core/distributed.md) — Horde, Durex checkpointing, and rate limiting

## Authentication & access

- [Authentication, roles, and permissions](auth/authentication.md) — login methods, RBAC, and impersonation
- [Service accounts](auth/service-accounts.md) — non-human identities, API keys, `client_credentials` OAuth, and trusted execution
- [OAuth grant lifecycle](auth/oauth-grant-lifecycle.md) — API grant families, generations, revocation, and socket authorization
- [iOS OAuth setup](auth/ios-oauth.md) — PKCE sign-in and native client registration for the SwiftUI starter
- [Browser extension OAuth setup](auth/extension-oauth.md) — PKCE registration for Chromium and Firefox WXT extensions

## Extensibility, hooks & plugins

- [Domain extensions](extensibility/domain.md) — account lifecycle hooks, scope loaders, policies, metadata, and audit sinks
- [Web extensions](extensibility/web.md) — custom routers, dashboard layouts, settings slots, API routes, and channels
- [Platform extensions](extensibility/platform.md) — installation catalogs, OAuth/MCP scopes, notification channels, templates, and Vault key sources
- [Registries & installation services](extensibility/registries.md) — saved views, command palette, cache inspection, settings, rate limits, and storage
- [Hooks](extensibility/hooks.md) — declaring `GoodBase.Hooks.Source` and `Provider` modules in downstream apps
- [Account hook delivery](extensibility/hooks-delivery.md) — durable projections, live subscriptions, and `hooks_deliver` operations
- [Account hook rules](extensibility/hook-rules.md) — `/plugin-rules` UI, rule engine, and preview contract
- [Hex plugins & schema upgrades](extensibility/plugins.md) — host admission, manifests, migrations, and retirement
- [Plugin activation](extensibility/plugin-activation.md) — installation/managed/account activation modes, vault namespaces, and drain budgets

## Optional apps & features

- [Payments](features/payments.md) — Stripe billing, plans, entitlements, credits, and Billing Meters
- [Account profiles](features/account-profiles.md) — layered policy/usage limits, system profiles, and alerts
- [Shared spending](features/spending.md) — transactional provider spend caps, maintenance jobs, and category backfill
- [Metering a provider](features/provider-adapters.md) — implementing `GoodBase.Spending.Adapter` for paid external calls
- [Notifications & push delivery](features/notifications.md) — in-app notifications, preferences, and Apple Push Notification service (APNs)
- [Realtime invalidations](features/realtime.md) — account-scoped `ChangesChannel` invalidations and React/API client hooks
- [Webhooks](features/webhooks.md) — outbound Standard Webhooks delivery, inbound inbox handlers, and plugin receivers
- [Support](features/support.md) — chat widget, ticket portal, admin console, AI responder, and support hooks
- [Analytics](features/analytics.md) — optional GoodAnalytics tracking
- [Error tracking](features/error-tracking.md) — optional local/cloud error tracking, OTel, and health checks
- [Change data capture (CDC)](features/cdc/README.md) — PostgreSQL logical replication, [triggers](features/cdc/triggers.md), [actions](features/cdc/actions.md), [routine summaries](features/cdc/routine-summaries.md), [service workflows](features/cdc/service-workflows.md), and [integration testing](features/cdc/integration-testing.md)
- [Search](features/search/README.md) — full-text and pgvector retrieval, [operations](features/search/operations.md), and [evaluation](features/search/evaluation.md)

## MCP & AI interfaces

- [OAuth and MCP](mcp/overview.md) — OAuth server setup, MCP tools, resources, and token lifetimes
- [MCP Apps](mcp/apps/README.md) — interactive MCP views, [packaging](mcp/apps/build.md), [forms](mcp/apps/forms.md), and [blue/green rollouts](mcp/apps/rollout.md)
- [WebMCP](mcp/webmcp.md) — experimental browser-agent reads, confirmation-gated writes, and local DOM actions

## Runtime & diagnostics

- [GoodBase Runtime](runtime/README.md) — local diagnostics, LiveView workload replay, OTP tracing, and offline verification
- [Local MCP setup](runtime/mcp-setup.md) — configuring coding-agent MCP clients (`just mcp`) for Tidewave and Runtime
- [Runtime in production](runtime/production.md) — audited, tenant-scoped, read-only production inspection

## Operations & deployment

- [Coordinated deployment](operations/deployment.md) — Ed25519-signed deploys, GitHub Environments, and recovery
- [Deploy runner & adapter contract](operations/deploy-runner.md) — `GoodBase.Deploy` coordinator and termination budgets
- [Fly.io deployment adapter](operations/deploy-fly.md) — `GoodBase.Deploy.Fly` host and release integration
- [Docker over SSH adapter](operations/deploy-ssh.md) — `GoodBase.Deploy.SSH` single-host blue/green deployment
- [Data migrations](operations/data-migrations.md) — phased pre/post/background data migrations and `/admin/data-migrations`
- [Workloads](operations/workloads.md) — splitting web and PgFlow worker roles with `GOODBASE_WORKLOADS`

## Clients & API

- [Client templates & SDKs](clients/templates.md) — standalone Astro, extension, web, iOS, and desktop templates
- [JSON API](clients/json-api.md) — `/api/v1` authentication, pagination, OpenAPI, and product routes
