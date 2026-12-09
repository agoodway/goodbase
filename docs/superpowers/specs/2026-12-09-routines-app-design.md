# Routines app design

## Intent

Goodroutines (`agoodway/goodroutines`, commit `2503ffb`) is an MCP server whose tools run durable workflows, single actions and stateful agents written in Elixir. An AI client lists what exists, then calls it by name, through nine generic tools. Bring these features into goodbase as an optional third upstream app, `apps/goodbase_routines`, so a product can expose its own flows, actions and agents over its existing per-account MCP endpoint by writing modules, with no MCP code.

Most of goodroutines is already in goodbase: accounts, the OAuth 2.1 server, the MCP endpoint and its access checks (see `2026-12-07-oauth-mcp-design.md`), and pgflow, which runs notifications and audit delivery. This spec covers what is left: goodroutines' `core/` registry, runs, Jido instance and tool modules, and its examples.

## Goals

- The nine goodroutines tools, unchanged in name and arguments: `list_flows`, `describe_flow`, `start_flow`, `get_run`, `list_runs`, `list_actions`, `run_action`, `list_agents`, `ask_agent`.
- A product adds a flow (`use PgFlow.Flow`), an action (`use Jido.Action`) or an agent (`use Jido.Agent`) by putting a module under a configured namespace in its own app. No registration, no MCP code.
- Every tool call is checked twice, as for every goodbase tool: the token's OAuth scope, and a role permission in the account.
- Runs, and agent state, belong to one account. A token for one account never sees another's.
- The app is optional twice over: it exposes nothing until a product names its tools in config, and a product that never wants it deletes the directory and nothing else breaks.
- The greeter examples are discovered in dev with no config.

## Non-goals

- The stdio transport (`bin/mcp-stdio`, `MCP_TRANSPORT`). It skips OAuth and sees every account, which suits goodroutines' single-business copy, not a multi-tenant product. The OAuth MCP design excluded it too.
- The client-side `CredentialStore`.
- A runs page or any other browser UI. goodbase_web has hooks for API routes and the admin nav, but none for a user app's browser routes.
- Hiding tools from `tools/list` by permission, as in the OAuth MCP design.
- Starting jobs (`PgFlow.Job` modules) over MCP. Jobs found by the registry get workers, as in goodroutines, but no tool starts them.

## Anti-goals

- `apps/goodbase` or `apps/goodbase_web` depending on `:goodbase_routines`, or naming one of its modules.
- A product having to edit `apps/goodbase_routines` to add a flow, action or agent.
- A Member running an action that the account's roles do not allow.
- A run started over MCP that no account owns, or an MCP caller reading a run that belongs to another account or to no account.
- Jido or `jido_action` becoming dependencies of a product that deleted the app.

## Constraints

- `apps/goodbase` and `apps/goodbase_web` are upstream apps, extended through config, behaviours and hooks (root `AGENTS.md`). `apps/goodbase_routines` is a third upstream app: users leave it unmodified, and their flows, actions and agents live in their own app.
- Arbor composes tools at compile time. The server module that lists the routines tools lives in `goodbase_routines` or in the user app, and `config :goodbase, GoodBase.MCP, server:` names it (README, "Adding tools in your app").
- `GoodBase.MCP.Policy` rejects a tool with no `access` rule, and an `access` permission missing from the catalog, when the MCP supervisor starts.
- The permission catalog is validated in `GoodBase.Application.start/2`, before `:goodbase_routines` starts, so routines cannot register its feature at runtime. It must be listed in `config :goodbase, GoodBase.Authorization, features:`.
- goodbase starts a single `PgFlow` supervisor from `config :goodbase, PgFlow` in `runtime.exs` (not in test). `PgFlow.start_worker/2` starts a worker for a flow at runtime, and worker startup compiles the flow into `pgflow.flows` (`PgFlow.Worker.Bootstrap`).
- `GoodBase.Release.migrate/0` and `mix ecto.migrate` only run `apps/goodbase/priv/repo/migrations` today.
- Module prefix `GoodBase.Routines`, OTP app `:goodbase_routines`.
- Follow `app/AGENTS.md`.

## Approaches

1. **A third upstream app that depends only on `:goodbase` (picked).** Routines needs no routes, session or LiveView, only MCP tool modules, a context and a supervisor, so it needs no hooks into `goodbase_web`. Jido comes in with the app and leaves with it. Costs: one small generic hook in goodbase for migrations.
2. **Port into `apps/goodbase` behind a flag.** Fewer moving parts, but every product compiles Jido and carries the tables, and a product cannot remove it without editing an upstream app. Rejected.
3. **Leave it as a separate repo that products add as a Hex or git dependency.** Clean boundary, but it must track goodbase's MCP and authorization APIs from outside the umbrella, and goodroutines' license forbids distribution. Rejected.

## Design

### Source and placement

Goodroutines is the base for every ported file. Rename `GoodRoutines.Core` to `GoodBase.Routines` and drop the `Core` level:

| Goodroutines | `apps/goodbase_routines` |
|---|---|
| `Core.Registry` | `GoodBase.Routines.Registry`, reworked as below |
| `Core.Runs`, `Core.AccountRun`, migration `20261125114530_create_account_flow_runs` | `GoodBase.Routines.Runs`, `GoodBase.Routines.AccountRun`, `priv/repo/migrations` with a new timestamp after goodbase's latest |
| `Core.Jido` | `GoodBase.Routines.Jido` (`otp_app: :goodbase_routines`) |
| `Core.Supervisor` | `GoodBase.Routines.Supervisor`: the Jido instance and the flow workers. No Arbor runtime: goodbase's MCP supervisor serves the server |
| `Core.MCP.FlowTools`, `ActionTools`, `AgentTools` | `GoodBase.Routines.MCP.FlowTools`, `ActionTools`, `AgentTools`, using `GoodBase.MCP.Tools` |
| `Core.MCP.Server` | `GoodBase.Routines.MCP.Server`, using `GoodBase.MCP.Server` |
| `Core.MCP.Result` | Not ported: use `GoodBase.MCP.Result` |
| `Core.MCP.Scope` | Not ported: use `GoodBase.MCP.Context` |
| `example/` (greeter flow, `greet` and `start_greeting_flow` actions, greeter agent) | `GoodBase.Routines.Example.{Flows,Actions,Agents}.*` |
| `test/good_routines/core/registry_test.exs`, `mcp_tools_test.exs`, `example/greeting_flow_test.exs` | The matching tests, adapted |

`apps/goodbase_routines/mix.exs` depends on `{:goodbase, in_umbrella: true}`, `{:jido, "~> 2.4"}` and `{:jido_action, "~> 2.4"}`. pgflow and Arbor arrive through `:goodbase`. Its tests use `GoodBaseWeb.MCPCase` and the OAuth flow, so it lists `{:goodbase_web, in_umbrella: true, runtime: false}`: `only: :test` makes phoenix's `:only` diverge from phoenix_live_reload's in dev. `runtime: false` keeps goodbase_web out of the app's start and release; the test helper starts it.

### Who a call acts for

Without stdio every call has an account, so goodroutines' "no account sees everything" branch goes.

- Tools read the caller with `GoodBase.MCP.Context.current().scope`, a `GoodBase.Accounts.Scope` holding the user and the account.
- An action's context is `%{scope: scope}`, replacing goodroutines' `%{user:, account:}`, so an action passes the scope to the product's context functions as the dashboard does.
- `Runs.start_flow(flow, input, caller)` takes a `Scope`, an action context, an agent action's context (whose signal subject names the account and user, as in goodroutines), or `nil`. With an owner it inserts the `AccountRun` in the same transaction as the run, as now. With `nil` the run belongs to no account; that is for flows a product starts outside MCP.
- `Runs.fetch/2` and `Runs.list/2` take a `Scope` and require it: a run with no `account_flow_runs` row, or another account's row, is `{:error, :not_found}` and absent from lists.
- Agent instance ids stay `"account:<account_id>:<agent_id>"`.

### Access rules

`GoodBase.Routines.Permissions` is a `GoodBase.Authorization.Feature` with key `"routines"`:

| Permission | Description | Default roles |
|---|---|---|
| `routines:view` | See this account's workflows, actions, agents and runs | admin, member |
| `routines:run` | Start workflows, run actions and message agents | admin |

| Tools | `access` |
|---|---|
| `list_flows`, `describe_flow`, `get_run`, `list_runs`, `list_actions`, `list_agents` | `scope: :read, permission: "routines:view"` |
| `start_flow`, `run_action`, `ask_agent` | `scope: :write, permission: "routines:run"` |

`routines:run` is admin-only by default because an action can do anything the product wrote it to do; an account grants it to Members on the Roles page. (My call.)

A per-action permission (an action declaring the permission it needs) is left out: one gate for the whole app is enough until a product asks for finer control.

### Registry

Ported with two changes:

- It scans the modules of the OTP apps in `apps:`, not only its own app, since user code lives in the user app.
- Namespaces and apps come from `config :goodbase_routines, GoodBase.Routines.Registry`. Defaults are `namespaces: []` and `apps: []`, so nothing is discovered until configured. The explicit `flows:`, `actions:` and `agents:` lists stay as in goodroutines.

```elixir
config :goodbase_routines, GoodBase.Routines.Registry,
  apps: [:my_app],
  namespaces: [MyApp.Routines]
# discovers MyApp.Routines.Flows.*, MyApp.Routines.Actions.*, MyApp.Routines.Agents.*
```

`config/dev.exs` sets `apps: [:goodbase_routines]` and `namespaces: [GoodBase.Routines.Example]`, which is how the examples are on in dev. A product adds its own app and namespace to those lists, or replaces them to drop the examples.

### Flow workers

Goodroutines merges `Registry.flows()` and `Registry.jobs()` into the PgFlow config before starting PgFlow. That cannot work here, because goodbase starts PgFlow first, from its own config. Instead, `GoodBase.Routines.Supervisor` starts a task that calls `PgFlow.start_worker/2` for every registered flow and job, but only when `config :goodbase, PgFlow` is set. That is the same check `GoodBase.Application` uses, so tests start no workers. Worker startup compiles each flow into `pgflow.flows`. A flow whose shape changed is recompiled and loses its run history, which pgflow logs. That is goodroutines' behaviour today.

A worker that fails to start is logged and does not stop the app, so one broken flow does not take the MCP endpoint down. (My call.)

### Turning it on

Nothing is exposed until a product names the routines tools in its server and lists the feature. With no tools of its own:

```elixir
# config/config.exs
config :goodbase, GoodBase.MCP, server: GoodBase.Routines.MCP.Server
config :goodbase, GoodBase.Authorization, features: [GoodBase.Routines.Permissions]
```

With its own server, a product adds `GoodBase.Routines.MCP.FlowTools`, `ActionTools` and `AgentTools` to `components:`.

Listing the tools without the feature fails at boot in `GoodBase.MCP.Policy`, with the permission name, so a half-done setup is loud.

Upstream config ships these lines commented out, next to the existing `GoodBase.MCP` line, so a fresh clone serves only `whoami` as now.

### Removing it

A product that does not want routines deletes `apps/goodbase_routines`, removes any config lines naming its modules, and runs `mix deps.unlock --unused` to drop Jido from the lockfile. goodbase and goodbase_web compile unchanged because neither names it. The `account_flow_runs` table stays in an existing database; that is harmless.

### Goodbase change: migrations from other apps

`GoodBase.Release.migrate/0` runs the migrations of every loaded OTP app whose `:ecto_repos` env lists `GoodBase.Repo` and which has a `priv/repo/migrations` directory, in one `Ecto.Migrator.run(repo, paths, :up, all: true)` call, so versions interleave by timestamp. `apps/goodbase_routines` sets `config :goodbase_routines, ecto_repos: [GoodBase.Repo]`.

This is generic: a user app with its own tables has the same gap today. The `mix ecto.migrate` side relies on the umbrella recursing into each app. In `goodbase_routines`, an `"ecto.migrate"` alias passes `--migrations-path priv/repo/migrations`. Left to the builder: confirm that umbrella recursion runs a child app's alias. If it does not, the root `mix.exs` alias passes every app's path.

### Docs

- `app/README.md` gets a "Routines" section: turning it on, adding a flow, an action and an agent in your app (goodroutines' README walkthrough, with the renamed modules and `scope` in the action context), starting a flow from an action with `Runs.start_flow/3`, the two permissions, and removing the app.
- The "Adding tools in your app" section mentions that routines components can sit beside a product's own.
- Root `AGENTS.md` lists `apps/goodbase_routines` as an upstream app.

## Testing

- Port goodroutines' registry, tool and greeting-flow tests. Run the tools through `GoodBase.MCPEnv.put_mcp_server/1` with `GoodBase.Routines.MCP.Server`, against `GoodBase.MCPFixtures` users and accounts.
- New tests, each aimed at a mistake a port could make:
  - Account A's token cannot `get_run` or see in `list_runs` a run account B started, and cannot see a run started with `nil`.
  - A Member without `routines:run` is refused `start_flow` and `run_action`, but can call `list_flows`.
  - `ask_agent` from two accounts with the same `agent_id` keeps separate state.
  - An action started through an agent records the run under the caller's account (the signal subject path).
  - The registry finds a module in another app under a configured namespace, and ignores one outside it.
  - `Release.migrate/0` applies a migration from `goodbase_routines` (or a test path set the same way).
  - Removing the app: `mix compile` of `goodbase` and `goodbase_web` alone succeeds (check once by hand or in CI; not a kept test).
- Drive the examples once over HTTP with an OAuth token, using the `verify-goodbase` skill: `run_action greet`, `start_flow example_greeting` then `get_run`, `ask_agent greeter`.

## Left to the builder

- Order of work and how it is split into commits.
- The `ecto.migrate` alias question above.
- How the routines tests compile a flow into `pgflow.flows` without a running PgFlow supervisor (goodroutines' tests show one way).
- Whether `PgFlow.start_worker/2` runs in a `Task` under the supervisor or in `Application.start/2` after the supervisor starts.
