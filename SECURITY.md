# Security policy

## Reporting a vulnerability

If you discover a security vulnerability in Goodbase, please [report it privately through GitHub](https://github.com/agoodway/goodbase/security/advisories/new).

Please do not disclose security vulnerabilities in public issues, pull requests, or discussions.

Include the affected version or commit, steps to reproduce the issue, and its potential impact. Please remove credentials and personal information from any examples.

## Response times

We aim to acknowledge vulnerability reports within three business days.

After reviewing your report, we will share our assessment and next steps. The time required to resolve a vulnerability depends on its severity and complexity.

We ask that you give us a reasonable opportunity to address the vulnerability before disclosing it publicly.

## Supported versions

Goodbase is currently in alpha. We provide security fixes on the `main` branch only.

We do not backport security fixes to earlier alpha releases. If you use Goodbase, we recommend keeping your installation up to date with `main`.

We will revisit this policy before the first stable release.

## Dependency audit results

Run `GOODBASE_APPS=all mix hex.audit` from `app/` and `bun audit` from the repository root. `bun audit` should report nothing. `mix hex.audit` reports advisories for locked packages even when Goodbase doesn't call the affected code. This review covers the shipped configuration as of 2026-12-31. Check your own plugins, generated clients and deployment settings separately.

| Locked dependency | Why the advisory still appears |
| --- | --- |
| [Boruta 2.3.9](https://osv.dev/vulnerability/EEF-CVE-2026-49758) | No fixed release for client ownership on revocation. [Goodbase's controller](app/apps/goodbase_web/lib/goodbase_web/controllers/oauth/revoke_controller.ex) authenticates the client and restricts revocation to its own tokens. API grants check the owner inside the grant transaction. Don't delegate revocation directly to Boruta. |
| [Hackney 1.25.0](https://hex.pm/api/packages/hackney/releases/1.25.0) | UA Inspector 3.12.0 requires Hackney 1.x. Its database downloader uses fixed GitHub URLs for device-detector 6.5.2. It takes no user-supplied host or query (CVE-2026-47076, 47075), sets no cookie domain or path (47069), and uses neither SOCKS5 (47071) nor private CA pinning (115693). Goodbase uses Req for S3 and production email. Recheck before changing download URLs or HTTP options. The fixes require 4.0.1, or 4.9.0 for CA pinning. |
| [Cloak 1.1.4](https://osv.dev/vulnerability/EEF-CVE-2026-95105) and [Cloak Ecto 1.3.0](https://osv.dev/vulnerability/EEF-CVE-2026-94206) | GoodAnalytics depends on these packages. Its [credential vault](app/apps/goodbase_analytics/lib/goodbase/analytics/credential_vault.ex) calls GoodBase.Vault with authenticated AES-GCM. Goodbase uses neither Cloak's AES-CTR cipher nor its PBKDF2 fields. Neither advisory lists a fixed release for these packages. |
| [Postgrex 0.22.4](https://osv.dev/vulnerability/EEF-CVE-2026-139965) | PgFlow requires `~> 0.22.4`, which excludes the fix in 0.23.1. Decimal 3 rejects oversized exponents during parsing. Goodbase doesn't construct Decimal structs from untrusted fields. Don't deserialize arbitrary structs into numeric query parameters. |

The workspace overrides cross-spawn, js-yaml, Handlebars and semver because SDK tooling pins older versions with known advisories. These overrides don't carry over to consumers who install `@agoodway/goodbase-api-client`, whose own audit can report them. Copy the matching `overrides` from the root [package.json](package.json) into the consuming application.
