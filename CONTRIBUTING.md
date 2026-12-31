# Contributing to Goodbase

Thanks for helping improve Goodbase. Please follow our [code of conduct](CODE_OF_CONDUCT.md). For local setup, start with the [quick start](README.md#quick-start).

## Do I need a proposal?

**Typos and small bug fixes can go straight to a pull request.** No issue or request for comments (RFC) is required. A small fix restores existing behavior without changing a public contract or requiring a migration. For example, fixing a broken documentation link qualifies. Changing an API response format needs discussion.

For other external contributions, [open an RFC](#how-to-open-an-rfc-issue) and agree on the approach with maintainers before writing code. This gives downstream teams a chance to flag changes that could break their apps. If you're unsure, ask in [Issues](https://github.com/agoodway/goodbase/issues).

## How to report a bug

If you suspect a security vulnerability, follow the [security policy](SECURITY.md) and [report it privately](https://github.com/agoodway/goodbase/security/advisories/new). Do not open a public bug report or RFC.

1. **Using a coding agent (recommended):** Run the repository's `gb-bug-issue-open` skill ([`.agents/skills/gb-bug-issue-open/SKILL.md`](.agents/skills/gb-bug-issue-open/SKILL.md), also linked at `.claude/skills/gb-bug-issue-open`). It checks for duplicate issues, drafts the report in the expected format, and opens the GitHub issue once you review and approve it.
2. **Manually on GitHub:** Open a [new bug report](https://github.com/agoodway/goodbase/issues/new?template=bug.yml) using the bug report template ([`.github/ISSUE_TEMPLATE/bug.yml`](.github/ISSUE_TEMPLATE/bug.yml), titled `Bug: <short description of the broken behavior>`) covering these sections:
   - `Summary`: What breaks, who is affected, and how often.
   - `Steps to reproduce`: Prerequisites and numbered steps, or known triggers for intermittent failures.
   - `Expected behavior`: What should happen.
   - `Actual behavior`: What happened, including relevant redacted errors or logs.
   - `Environment`: Goodbase revision, relevant versions, enabled optional apps, and configuration if known.

Leave out credentials and private data. You can report a bug without proposing a fix. If the fix needs an RFC, link the report in the proposal.

## How to open an RFC issue

1. **Using a coding agent (recommended):** Run the repository's `gb-rfc-issue-open` skill ([`.agents/skills/gb-rfc-issue-open/SKILL.md`](.agents/skills/gb-rfc-issue-open/SKILL.md), also linked at `.claude/skills/gb-rfc-issue-open`). It checks existing issues and current extension points in the codebase, drafts the RFC in the expected format, and opens the GitHub issue once you review and approve it.
2. **Manually on GitHub:** Open a [new RFC issue](https://github.com/agoodway/goodbase/issues/new?template=rfc.yml) using the RFC proposal template ([`.github/ISSUE_TEMPLATE/rfc.yml`](.github/ISSUE_TEMPLATE/rfc.yml), titled `RFC: <short description of the proposed change>`) covering these sections:
   - `Summary`: What you are proposing and the intended outcome.
   - `Motivation`: The concrete problem or use case, and why existing config, behaviours, or hooks do not solve it.
   - `Proposed design`: Public APIs, extension points, configuration, schema, or UI/API/MCP/CLI changes.
   - `Ownership boundary and compatibility`: Which apps are touched, how downstream user apps rebase cleanly, and whether optional apps stay removable.
   - `Alternatives considered`: Other approaches you weighed, including keeping the change in a user app.
   - `Open questions`: Tradeoffs or decisions you want feedback on before implementation.
   - `Scope and non-goals`: What is explicitly out of scope.

## Sending a pull request

Fork the repository, make a branch and keep the change focused. Link the agreed RFC when required and any related bug report. For a typo, show the correction. For a bug, describe how to reproduce it and include a regression test when practical.

Tell reviewers what you checked. For example, run `just check` for the Elixir umbrella, `just cli check` for the admin CLI, or `bun install --frozen-lockfile` followed by `bun run typecheck`, `bun run lint` and `bun run test` for the TypeScript packages. For a documentation fix, check the affected links and examples.
