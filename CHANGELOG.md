# Goodbase changelog

This log highlights changes that affect downstream apps and operators. For the next update, use [gb-changelog](.agents/skills/gb-changelog/SKILL.md) to draft entries from public history.

## Unreleased

### Breaking changes

- Deployment commands now require an environment name. Define environments in `app/user_deploy.exs` and run, for example, `just deploy staging`. The old GitHub deploy workflow is gone. See the [deployment guide](docs/operations/deployment.md).

### Added

- Superadmins can list and inspect users, manage feature flags and change runtime settings through the [admin CLI](clients/cli/README.md) and API.
- Check installation readiness at `/admin/setup` or run `mix goodbase.setup --check` from `app/` to skip automatic fixes. See [setup checks](docs/operations/setup-checks.md).
- You can now combine `:include` and `:exclude` in `app/user_apps.exs`. For example, enable payments and disable support in the [same configuration](docs/core/umbrella.md#scoping-optional-apps).

## [v0.1.0-alpha.1](https://github.com/agoodway/goodbase/tree/v0.1.0-alpha.1) (2026-12-20)

The first tagged release includes the Phoenix umbrella, optional apps, versioned JSON API, Rust CLI and client SDKs.
