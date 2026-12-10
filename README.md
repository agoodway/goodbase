# Goodbase

Goodbase is an open-source Elixir and Phoenix umbrella starter for building web products. It ships accounts, roles and permissions, notifications, impersonation, an OAuth and MCP server, a versioned JSON API with a Rust CLI, saved views, Liquid email templates, audit logging, feature flags, runtime app settings, distributed caching and processes, rate limiting, and optional apps for durable routines (`goodbase_routines`), outbound webhooks (`goodbase_webhooks`), and error tracking and monitoring (`goodbase_issues`).

Your product lives in its own app under `app/apps/` with configuration in `app/config/user_app.exs`, leaving Goodbase's upstream apps unedited so you can rebase on upstream fixes and features without conflicts.

## Documentation

- [GETTING_STARTED.md](GETTING_STARTED.md): Forking or cloning Goodbase, adding your product app, and staying current with upstream.
- [app/README.md](app/README.md): Umbrella architecture, worktree databases, and technical reference for every upstream subsystem.
- [clients/cli/README.md](clients/cli/README.md): Starter Rust command-line client for `/api/v1`.
- [DESIGN.md](DESIGN.md): UI design system and shared component rules.
- [AGENTS.md](AGENTS.md): Ownership boundaries and agent guidelines for the repository.

## Contributing

**Every contribution requires an RFC-style GitHub issue before any code is written or any pull request is opened. Pull requests opened without an RFC-style GitHub issue will be rejected.**

Opening an RFC issue first lets contributors and maintainers discuss the problem, design tradeoffs, and Goodbase's upstream vs. user-app ownership boundary before anyone invests time writing code.

### How to open an RFC issue

1. **Using a coding agent (recommended):** Run the repository's `opening-rfc-issues` skill ([`.agents/skills/opening-rfc-issues/SKILL.md`](.agents/skills/opening-rfc-issues/SKILL.md), also linked at `.claude/skills/opening-rfc-issues`). It checks existing issues and current extension points in the codebase, drafts the RFC in the expected format, and opens the GitHub issue once you review and approve it.
2. **Manually on GitHub:** Open a [new RFC issue](https://github.com/agoodway/goodbase/issues/new?template=rfc.yml) using the RFC proposal form (titled `RFC: <short description of the proposed change>`) covering these sections:
   - `Summary`: What you are proposing and the intended outcome.
   - `Motivation`: The concrete problem or use case, and why existing config, behaviours, or hooks do not solve it.
   - `Proposed design`: Public APIs, extension points, configuration, schema, or UI/API/MCP/CLI changes.
   - `Ownership boundary and compatibility`: Which apps are touched, how downstream user apps rebase cleanly, and whether optional apps stay removable.
   - `Alternatives considered`: Other approaches you weighed, including keeping the change in a user app.
   - `Open questions`: Tradeoffs or decisions you want feedback on before implementation.
   - `Scope and non-goals`: What is explicitly out of scope.

Wait for alignment in the RFC issue discussion before writing code, and link the RFC issue in your pull request when you open it.
