---
name: gb-rfc-issue-open
disable-model-invocation: true
description: Drafts and opens Goodbase RFC issues for features, extension points and larger fixes. Use for external proposals or explicit RFC requests. Typos and small bug fixes need no RFC. For standalone bug reports use gb-bug-issue-open.
---

# Opening RFC Issues

Drafts a structured RFC-style GitHub issue for Goodbase and opens it for maintainer discussion before any code is written.

Check [CONTRIBUTING.md](../../../CONTRIBUTING.md) first. For a typo or small bug fix, recommend a direct pull request unless the user explicitly wants an RFC. For suspected vulnerabilities, follow [SECURITY.md](../../../SECURITY.md) privately before any public search or post.

While running this skill, do not write implementation code, edit application files, or open a pull request. Never run `gh issue create` until the user has reviewed and explicitly confirmed the full draft, title, and target repository.

## Workflow

### 1. Check existing issues and the codebase

Determine the target GitHub repository first. Check `git remote -v`: Goodbase contributors often clone into a fork or rename the upstream remote to `upstream`, so target `agoodway/goodbase` by default unless the user asks for another repository.

Search open and recently closed issues for duplicates or related proposals before drafting:

```bash
gh issue list -R agoodway/goodbase --state all --search "<keywords>" --limit 20
```

Read the relevant code and docs (`AGENTS.md`, `.agents/skills/gb-develop/SKILL.md`, `docs/getting-started.md`, `docs/README.md`, and affected modules) to confirm how Goodbase behaves today. Check whether an existing extension point (`app/config/user_app.exs`, a behaviour, a plug, a router hook, or an optional app) already solves the user's need. If it does, explain that before proposing an upstream change.

### 2. Clarify genuine gaps

Ask short, direct questions only for details you cannot infer from the user's message or the repository, such as the concrete downstream use case, constraints, or preferred extension-point shape. Skip questions whose answers are already clear from context.

### 3. Draft the RFC

Use the title prefix `RFC: ` followed by a short, specific description of the proposed change (for example, `RFC: Add pluggable rate-limit key resolver for API routes`).

Include all seven headings below in order so maintainers can scan every RFC the same way. Scale the depth to the change: keep a focused bug fix or small extension point to a few crisp sentences per section, and give a new subsystem or optional app deeper design detail.

- `## Summary`: State what is proposed and the intended outcome in 2 to 4 plain sentences.
- `## Motivation`: Describe the concrete problem, use case, or limitation today, and explain why existing config, behaviours, or hooks do not solve it. Cite relevant modules or docs where helpful.
- `## Proposed design`: Describe how the change works from a downstream app or user perspective: extension points, config keys, public APIs, schema/migration changes, and affected surfaces (web UI, JSON API, MCP, CLI). Stay concrete enough to evaluate tradeoffs without writing full implementation code.
- `## Ownership boundary and compatibility`: Explain how the change fits Goodbase's upstream vs. user-app boundary from `AGENTS.md` and `gb-develop`: which apps or packages are touched (`goodbase`, `goodbase_web`, optional `goodbase_*` apps, `packages/*`, `clients/cli`), whether downstream user apps rebase cleanly, whether existing config, routes, and migrations remain compatible, and whether optional apps remain removable.
- `## Alternatives considered`: Name at least one real alternative, including solving it in a user app or leaving upstream unchanged, and explain why the proposed approach is better.
- `## Open questions`: List specific design choices, tradeoffs, or edge cases where maintainer feedback is needed before writing code.
- `## Scope and non-goals`: State what is explicitly out of scope for this proposal.

### 4. Review with the user

Present the target repository, proposed title, any label you plan to apply, and the complete Markdown body to the user. Ask whether they want edits or are ready to open the issue. Revise the draft until they approve it.

### 5. Open the GitHub issue

Check GitHub CLI authentication and existing repository labels before creating the issue:

```bash
gh auth status
gh label list -R agoodway/goodbase --limit 50
```

Only pass `--label` for labels that exist on the target repository (apply `rfc` if present; otherwise apply an existing label such as `enhancement` or `bug` only when it clearly fits, or omit `--label`). Pass the body via `--body-file -` with a quoted heredoc so backticks, Elixir sigils, and shell characters stay intact:

```bash
gh issue create -R agoodway/goodbase --title "RFC: <title>" --body-file - <<'EOF'
<approved RFC markdown>
EOF
```

If `gh` is unavailable or not authenticated, give the user the approved title, the Markdown body in a copyable block, and the link `https://github.com/agoodway/goodbase/issues/new?template=rfc.yml` so they can open it in the browser.

After the issue is open, share the issue URL and remind the user to discuss and reach alignment with maintainers on the RFC before writing implementation code or opening a pull request.

## Gotchas

- **Product-specific changes in upstream apps**: Goodbase keeps `apps/goodbase`, `apps/goodbase_web`, optional `apps/goodbase_*` platform apps, and `clients/cli/src/commands/base.rs` generic. When a contributor needs product-specific behavior, shape the RFC around a generic upstream extension point (config, behaviour, plug, or hook) rather than hardcoding product logic into upstream.
- **Opening on a fork by mistake**: Always pass `-R agoodway/goodbase` (or the confirmed target repo) instead of relying on `gh`'s default repo detection, which can point at a contributor's fork.
- **Missing labels**: Never pass `--label rfc` without confirming that label exists via `gh label list`; `gh issue create` fails if any requested label is missing.
- **Jumping into implementation**: Stop after opening the issue. Do not start coding or open a pull request unless the user separately asks to implement an already-discussed RFC.

## Example RFC

Title: `RFC: Allow user apps to supply a custom rate-limit key function`

```markdown
## Summary

Allow `by: {Module, :function}` in `GoodBaseWeb.Plugs.RateLimit` so user apps can key custom rate-limit buckets on domain attributes (such as an organization header or route parameter) without reimplementing the plug.

## Motivation

`GoodBaseWeb.Plugs.RateLimit` currently supports fixed `by:` presets (`:ip`, `:account`, `:api_key`). A downstream product adding public webhook ingestion or tenant-specific endpoints cannot rate-limit by a request parameter or header without duplicating the plug's bucket lookup, `retry-after` header calculation, and `[:goodbase, :rate_limit, :denied]` telemetry.

## Proposed design

Allow `by: {Module, :function}` (an MFA returning `{:ok, key}` or `:skip`) in `GoodBaseWeb.Plugs.RateLimit` alongside the existing atom presets.

- When `{mod, fun}` returns `{:ok, key}` with a string key, the plug checks the configured bucket under that key using the existing `GoodBase.RateLimit.check/3` path.
- When it returns `:skip`, the plug lets the request through without consuming a token.
- Validate the option shape at plug init time (`ArgumentError` on unsupported values) so misconfigured routers fail at compile/boot time.

No schema, migration, UI, MCP, or CLI changes are needed.

## Ownership boundary and compatibility

- Touches `apps/goodbase_web` (`GoodBaseWeb.Plugs.RateLimit`) and its tests and docs.
- Keeps upstream generic: product-specific key extraction stays in the user app.
- Existing `by: :ip | :account | :api_key` calls behave identically; downstream user apps rebase without conflicts.
- Does not affect optional `goodbase_webhooks`, `goodbase_issues`, or other platform apps.

## Alternatives considered

- **Implement a separate plug in the user app**: Possible today, but forces each downstream app to duplicate `retry-after` formatting, JSON vs. HTML error responses, and denial telemetry.
- **Accept an anonymous function `by: fn conn -> ... end`**: Does not work cleanly in compiled router plug options under Elixir releases; an MFA avoids closure serialization issues.

## Open questions

1. Should `:skip` be supported, or should missing identifiers fall back to `:ip`?
2. Should `GoodBase.RateLimit` enforce a prefix on custom keys so user buckets cannot collide with upstream buckets?

## Scope and non-goals

- In scope: MFA key resolution in `GoodBaseWeb.Plugs.RateLimit`, option validation, tests, and documentation in `docs/` and `app/AGENTS.md`.
- Out of scope: changes to upstream bucket defaults, `/admin/settings` UI, or Hammer backends.
```
