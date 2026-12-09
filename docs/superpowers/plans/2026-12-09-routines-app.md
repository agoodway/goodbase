# Routines App Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Add `apps/goodbase_routines`, an optional third upstream app that exposes a product's pgflow flows, Jido actions and Jido agents over goodbase's per-account MCP endpoint through goodroutines' nine generic tools.

**Architecture:** Port goodroutines' `core/` registry, runs, Jido instance and tool modules into a new umbrella app that depends only on `:goodbase`. Its tools are `GoodBase.MCP.Tools` components with `access` rules backed by a new `routines` permission feature. Its supervisor starts flow workers at runtime with `PgFlow.start_worker/2`. Goodbase gets one generic change: `GoodBase.Release.migrate/0` runs every app's migrations for `GoodBase.Repo`.

**Tech Stack:** Elixir, Ecto, PostgreSQL, pgflow, `arbor_mcp ~> 2.0.0-rc.7` (through `:goodbase`), `jido ~> 2.4`, `jido_action ~> 2.4`, ExUnit.

**Spec:** `docs/superpowers/specs/2026-12-09-routines-app-design.md`. Read it first.

**Sources.** `GR` = `agoodway/goodroutines` at commit `2503ffb`, directory `app/`. Clone it read-only (`gh repo clone agoodway/goodroutines /tmp/goodroutines`); do not copy its license or README into goodbase.

## Global Constraints

- All paths are under `app/`. Run commands from `app/`.
- `apps/goodbase` and `apps/goodbase_web` never name a `GoodBase.Routines` module or read `:goodbase_routines` config. The only goodbase change is in Task 1 and is generic.
- `apps/goodbase_routines` depends at runtime on `:goodbase` only. `:goodbase_web` is a `runtime: false` dependency, used only by tests for `GoodBaseWeb.MCPCase`.
- "Port" means: copy the GR file, rename `GoodRoutines.Core` to `GoodBase.Routines` (dropping `Core`), `GoodRoutines.Example` to `GoodBase.Routines.Example`, `GoodRoutines.Repo` to `GoodBase.Repo`, `:good_routines` to `:goodbase_routines`, then apply the changes the task lists. Keep moduledocs, `@doc` and `@spec` (`doctor` requires them).
- Tool names and arguments are GR's, unchanged.
- Permissions are exactly `routines:view` ("See this account's workflows, actions, agents and runs", default roles `[:admin, :member]`) and `routines:run` ("Start workflows, run actions and message agents", default roles `[:admin]`). Feature key `"routines"`, name `"Routines"`.
- Not ported: the stdio transport, `bin/mcp-stdio`, `MCP_TRANSPORT`, `Core.MCP.Scope`, `Core.MCP.Result`, `Core.MCP.CredentialStore`, GR's `custom/` directory, any web or LiveView code.
- Follow `app/AGENTS.md`. Emit no new telemetry unless a task says so.
- Plain Ecto migrations in `apps/goodbase_routines/priv/repo/migrations`. No ecto_evolver.
- Do not commit. The owner commits.
- Finish with `mix precommit` passing.

## Review Focus

- **Account A's token reads account B's run:** `get_run` answers "No run", and `list_runs` omits it. Same for a run started with a `nil` caller. Pinned in Task 2 (context) and Task 5 (over HTTP).
- **A Member without `routines:run` calls `start_flow`, `run_action` or `ask_agent`:** JSON-RPC `-32003`, and nothing runs. Pinned in Task 5.
- **Two accounts use the same `agent_id`:** each sees only its own agent state. Pinned in Task 5.
- **An agent's action starts a flow:** the run is recorded under the caller's account through the signal subject, not left unowned. Pinned in Task 5.
- **`Release.migrate/0` in a release:** other apps are not loaded by `eval`, so discovery must load them first, or the routines table is never created in production. Pinned in Task 1.
- **The app is deleted:** `goodbase` and `goodbase_web` still compile and pass their tests. Checked in Task 6.

---

### Task 1: Migrations from other apps

**Files:**
- Modify: `apps/goodbase/lib/goodbase/release.ex`
- Test: `apps/goodbase/test/goodbase/release_test.exs`

**Interfaces:**
- Produces: `GoodBase.Release.migration_paths(repo :: module()) :: [String.t()]`, every existing `priv/repo/migrations` directory of a loaded OTP app whose `:ecto_repos` env lists `repo`, `:goodbase`'s first. `migrate/0` passes the list to `Ecto.Migrator.run(repo, paths, :up, all: true)`.

- [ ] **Step 1: Write a failing test**

```elixir
defmodule GoodBase.ReleaseTest do
  use ExUnit.Case, async: false

  alias GoodBase.Release

  test "migration_paths/1 lists every app that migrates the repo" do
    paths = Release.migration_paths(GoodBase.Repo)
    assert hd(paths) == Path.join(:code.priv_dir(:goodbase), "repo/migrations")

    Application.put_env(:phoenix_pubsub, :ecto_repos, [GoodBase.Repo])
    on_exit(fn -> Application.delete_env(:phoenix_pubsub, :ecto_repos) end)

    # phoenix_pubsub has no priv/repo/migrations, so it is skipped.
    assert Release.migration_paths(GoodBase.Repo) == paths
  end
end
```

Task 2 adds the case for an app that does have migrations. It lives in `goodbase_routines`' tests, because `:goodbase`'s test run never has that app on its code path.

Run: `mix test apps/goodbase/test/goodbase/release_test.exs` — Expected: FAIL, `migration_paths/1` undefined.

- [ ] **Step 2: Implement**

- Before collecting paths, load every app on the code path: find `*.app` files under `:code.get_path()`, take each base name as an atom, `Application.load/1` it (ignore `{:error, {:already_loaded, _}}`). A release started with `bin/goodbase eval` loads only what the code loads, so without this the routines app is invisible.
- Filter `Application.loaded_applications()` by `repo in Application.get_env(app, :ecto_repos, [])`, map to `Path.join(:code.priv_dir(app), "repo/migrations")`, keep those that exist, put `:goodbase`'s first, sort the rest by app name.
- `migrate/0` and `rollback/2` use the list. Update the moduledoc.

Run: `mix test apps/goodbase/test/goodbase/release_test.exs` — Expected: PASS.

---

### Task 2: The app, its permissions and runs

**Files:**
- Create: `apps/goodbase_routines/{mix.exs,.formatter.exs,README.md,test/test_helper.exs}`
- Create: `apps/goodbase_routines/lib/goodbase/routines.ex` (moduledoc only, pointing at the README section)
- Create: `apps/goodbase_routines/lib/goodbase/routines/application.ex`
- Create: `apps/goodbase_routines/lib/goodbase/routines/permissions.ex`
- Create: `apps/goodbase_routines/lib/goodbase/routines/{runs,account_run}.ex` (port of `GR/lib/good_routines/core/{runs,account_run}.ex`)
- Create: `apps/goodbase_routines/priv/repo/migrations/20261210100000_create_account_flow_runs.exs` (port of `GR/priv/repo/migrations/20261125114530_create_account_flow_runs.exs`; any timestamp after goodbase's latest, `20261209102612`, works)
- Modify: `config/config.exs` (`config :goodbase_routines, ecto_repos: [GoodBase.Repo]`)
- Test: `apps/goodbase_routines/test/goodbase/routines/runs_test.exs`

**Interfaces:**
- Produces:
  - `GoodBase.Routines.Permissions`, a `GoodBase.Authorization.Feature`.
  - `GoodBase.Routines.Runs.start_flow(flow, input, caller) :: {:ok, Ecto.UUID.t()} | {:error, term()}`, `fetch(Scope.t(), run_id) :: {:ok, Run.t()} | {:error, :not_found}`, `list(Scope.t(), keyword()) :: [map()]`, `signal_subject(caller) :: String.t() | nil`, `action_context(Scope.t()) :: %{scope: Scope.t()}`, `agent_instance_id(Scope.t(), String.t()) :: String.t()`.
  - `caller` is a `GoodBase.Accounts.Scope`, an action context (`%{scope: scope}`), an agent action's context (`%{signal: %{subject: "accounts/..."}}`), or `nil`.

- [ ] **Step 1: Scaffold the app**

`mix.exs` follows `apps/goodbase/mix.exs` (umbrella paths, `elixirc_paths(:test)` adds `test/support`), app `:goodbase_routines`, `mod: {GoodBase.Routines.Application, []}`. Deps:

```elixir
{:goodbase, in_umbrella: true},
{:goodbase_web, in_umbrella: true, runtime: false},
{:jido, "~> 2.4"},
{:jido_action, "~> 2.4"},
{:mimic, "~> 1.10", only: :test}  # only if a test needs it; drop otherwise
```

Aliases:

```elixir
setup: ["deps.get", "ecto.migrate"],
"ecto.migrate": ["ecto.migrate --migrations-path ../goodbase/priv/repo/migrations --migrations-path priv/repo/migrations"],
test: ["ecto.create --quiet", "ecto.migrate --quiet", "test"]
```

Both paths are passed so goodbase's tables exist first when this app is migrated on its own. Confirm `mix ecto.migrate` from the umbrella root runs this alias in the child (it recurses into each app); if it does not, add the path to a root alias instead and note it in the README.

`.formatter.exs`: `import_deps: [:goodbase, :jido, :jido_action]`, same inputs as goodbase's.

`Application.start/2` starts an empty `Supervisor` for now (Task 4 fills it).

Run: `mix deps.get && mix compile` — Expected: compiles. If Jido's deps conflict with the lockfile, stop and report the conflict; do not loosen goodbase's deps.

- [ ] **Step 2: Permissions**

`GoodBase.Routines.Permissions` mirrors `GoodBase.Authorization.Features.Mcp` with the two permissions from Global Constraints. `test/test_helper.exs` appends it to `config :goodbase, GoodBase.Authorization, features:` before `ExUnit.start()`, the way `apps/goodbase/test/test_helper.exs` adds `FixtureFeature`, and adds `FixtureFeature` too (MCPCase's fixture server needs it).

- [ ] **Step 3: Write failing tests for `Runs`**

Use `GoodBase.DataCase` and the account fixtures. Compile the example flow in setup with `PgFlow.Worker.Bootstrap.prepare(GoodBase.Repo, flow.__pgflow_definition__())`, as GR's tool test does. Until Task 3 adds the example, define a one-step test flow in `test/support/routines_fixtures.ex`.

```elixir
test "a run belongs to the account that started it" do
  a = account_scope_fixture(user_a, account_a)
  b = account_scope_fixture(user_b, account_b)

  {:ok, run_id} = Runs.start_flow(TestFlow, %{}, a)
  assert {:ok, %{run_id: ^run_id}} = Runs.fetch(a, run_id)
  assert {:error, :not_found} = Runs.fetch(b, run_id)
  assert [%{run_id: ^run_id}] = Runs.list(a, flow_slugs: [slug])
  assert [] = Runs.list(b, flow_slugs: [slug])
end

test "a run started with no caller is visible to nobody over MCP" do
  {:ok, run_id} = Runs.start_flow(TestFlow, %{}, nil)
  assert {:error, :not_found} = Runs.fetch(scope, run_id)
  assert [] = Runs.list(scope, flow_slugs: [slug])
end

test "the signal subject carries the owner into an agent's action" do
  subject = Runs.signal_subject(scope)
  {:ok, run_id} = Runs.start_flow(TestFlow, %{}, %{signal: %{subject: subject}})
  assert {:ok, _} = Runs.fetch(scope, run_id)
end

test "an action context carries the owner" do
  {:ok, run_id} = Runs.start_flow(TestFlow, %{}, Runs.action_context(scope))
  assert {:ok, _} = Runs.fetch(scope, run_id)
end
```

Also: a malformed subject (`"accounts/not-a-uuid"`) starts an unowned run rather than raising; `fetch/2` with `"not-a-uuid"` is `{:error, :not_found}`.

Run: `mix test apps/goodbase_routines` — Expected: FAIL, `Runs` undefined.

- [ ] **Step 4: Port `Runs` and `AccountRun`**

Changes beyond the rename:
- `owner/1` matches `%Scope{account: %Account{id: a}, user: user}`, `%{scope: %Scope{} = scope}`, and GR's signal-subject clause. Drop GR's `%{account:, user:}` map clause.
- `fetch/2` and `list/2` require a `%Scope{}` with an account (function-head match). Drop the `nil` "see everything" clauses of `visible?/2` and `filter_account/2`.
- Move GR's `Scope.action_context/1` and `Scope.agent_instance_id/2` here as `action_context/1` (returns `%{scope: scope}`) and `agent_instance_id/2` (`"account:#{account.id}:#{id}"`). Update the moduledoc's example to `Runs.start_flow(MyFlow, %{"id" => params.id}, context)`.

Add `apps/goodbase_routines/test/goodbase/routines/migrations_test.exs`:

```elixir
test "Release.migrate/0 finds this app's migrations after goodbase's" do
  paths = GoodBase.Release.migration_paths(GoodBase.Repo)
  goodbase = Path.join(:code.priv_dir(:goodbase), "repo/migrations")
  routines = Path.join(:code.priv_dir(:goodbase_routines), "repo/migrations")
  assert [^goodbase | rest] = paths
  assert routines in rest
end
```

Run: `mix test apps/goodbase_routines` — Expected: PASS.

---

### Task 3: Registry and examples

**Files:**
- Create: `apps/goodbase_routines/lib/goodbase/routines/registry.ex` (port of `GR/lib/good_routines/core/registry.ex`)
- Create: `apps/goodbase_routines/lib/goodbase/routines/example/{flows/greeting_flow,actions/greet,actions/start_greeting_flow,agents/greeter_agent}.ex` (port of `GR/lib/good_routines/example/`)
- Modify: `config/dev.exs`, `config/test.exs`
- Test: `apps/goodbase_routines/test/goodbase/routines/registry_test.exs`, `example/greeting_flow_test.exs` (ports of GR's)

**Interfaces:**
- Produces: GR's `Registry` functions unchanged: `flows/0`, `jobs/0`, `actions/0`, `agents/0`, `fetch_flow/1`, `fetch_action/1`, `fetch_agent/1`, `flow_slug/1`.
- Config: `config :goodbase_routines, GoodBase.Routines.Registry, apps: [atom()], namespaces: [module()], flows: :discover | [module()], actions: ..., agents: ...`. Defaults: `apps: []`, `namespaces: []`, each kind `:discover`.

- [ ] **Step 1: Port the examples**

`StartGreetingFlow` calls `GoodBase.Routines.Runs.start_flow/3` with its `context`. Keep the "EXAMPLE, safe to delete" moduledocs.

- [ ] **Step 2: Port the registry tests and make them fail**

GR's four tests, with `configure/1` writing `:goodbase_routines` env. Add:

```elixir
test "nothing is discovered with the defaults" do
  configure([])
  assert Registry.flows() == [] and Registry.actions() == [] and Registry.agents() == []
end

test "discovers modules in another configured app" do
  # GoodBase.Routines.TestApp.Actions.Echo lives in test/support, which is
  # compiled into :goodbase_routines; GoodBaseWeb.* is in :goodbase_web.
  configure(apps: [:goodbase_routines, :goodbase_web], namespaces: [GoodBase.Routines.TestApp])
  assert GoodBase.Routines.TestApp.Actions.Echo in Registry.actions()
  refute GoodBase.Routines.Example.Actions.Greet in Registry.actions()
end
```

Also a case where `apps:` omits the app holding a namespace's modules: nothing from it is found.

`config/test.exs`: `config :goodbase_routines, GoodBase.Routines.Registry, apps: [:goodbase_routines], namespaces: [GoodBase.Routines.Example]`, so the tool tests see the examples.

Run: `mix test apps/goodbase_routines` — Expected: FAIL.

- [ ] **Step 3: Port the registry**

- `discover/1` unions `Application.spec(app, :modules)` for every app in `apps:` instead of only its own.
- Defaults are `apps: []` and `namespaces: []`. Remove GR's `@default_namespaces`.
- Update the moduledoc example to a user app (`apps: [:my_app], namespaces: [MyApp.Routines]`).

`config/dev.exs`: the same line as test, with a comment that it turns the examples on in dev and that a product adds its own app and namespace here.

Run: `mix test apps/goodbase_routines` — Expected: PASS, including the ported greeting-flow test.

---

### Task 4: Jido instance and flow workers

**Files:**
- Create: `apps/goodbase_routines/lib/goodbase/routines/jido.ex` (port of `GR/lib/good_routines/core/jido.ex`)
- Create: `apps/goodbase_routines/lib/goodbase/routines/supervisor.ex`
- Modify: `apps/goodbase_routines/lib/goodbase/routines/application.ex`
- Test: `apps/goodbase_routines/test/goodbase/routines/supervisor_test.exs`

**Interfaces:**
- Produces: `GoodBase.Routines.Supervisor`, children `[GoodBase.Routines.Jido | worker_children()]`. `GoodBase.Routines.Supervisor.start_workers(modules :: [module()]) :: :ok`, called by a `Task` child that runs once.

- [ ] **Step 1: Write a failing test**

```elixir
test "start_workers/1 logs a worker that fails and keeps going" do
  Mimic.stub(PgFlow, :start_worker, fn
    BrokenFlow -> {:error, :boom}
    _ok -> {:ok, self()}
  end)

  log = capture_log(fn -> assert :ok = Supervisor.start_workers([BrokenFlow, OkFlow]) end)
  assert log =~ "BrokenFlow"
end

test "no worker task without config :goodbase, PgFlow" do
  # Test config omits it, as runtime.exs does.
  refute Enum.any?(Supervisor.which_children(GoodBase.Routines.Supervisor), &match?({:workers, _, _, _}, &1))
end
```

Add `Mimic.copy(PgFlow)` to `test_helper.exs` if Mimic is used; otherwise write the test against a function argument. Prefer whichever needs fewer moving parts.

Run: `mix test apps/goodbase_routines/test/goodbase/routines/supervisor_test.exs` — Expected: FAIL.

- [ ] **Step 2: Implement**

- `worker_children/0` returns `[Supervisor.child_spec({Task, fn -> start_workers(Registry.flows() ++ Registry.jobs()) end}, id: :workers)]` when `Application.get_env(:goodbase, PgFlow)` is a list, else `[]`. Same check as `GoodBase.Application.pgflow_children/0`.
- `start_workers/1` calls `PgFlow.start_worker/2` for each module and `Logger.error`s any `{:error, reason}` with the module and reason. It never raises.
- `GoodBase.Routines.Application` starts `GoodBase.Routines.Supervisor`. `:goodbase_routines` starts after `:goodbase` because it depends on it, so `PgFlow` and `GoodBase.Repo` are up.

Run: `mix test apps/goodbase_routines` — Expected: PASS.

- [ ] **Step 3: Check a real worker once**

Start the dev server (`iex -S mix phx.server` from `app/`) on a migrated database and confirm `PgFlow.check_worker(GoodBase.Routines.Example.Flows.GreetingFlow)` returns a running worker and `pgflow.flows` has `example_greeting`. Not a kept test.

---

### Task 5: MCP tools and server

**Files:**
- Create: `apps/goodbase_routines/lib/goodbase/routines/mcp/{flow_tools,action_tools,agent_tools,server}.ex` (ports of `GR/lib/good_routines/core/mcp/`)
- Test: `apps/goodbase_routines/test/goodbase/routines/mcp_tools_test.exs` (port of `GR/test/good_routines/core/mcp_tools_test.exs`)

**Interfaces:**
- Produces: `GoodBase.Routines.MCP.FlowTools`, `ActionTools`, `AgentTools` (`use GoodBase.MCP.Tools`), and `GoodBase.Routines.MCP.Server` (`use GoodBase.MCP.Server, name: "goodbase-routines", version: "0.1.0", instructions: GR's text, components: the three`).
- Consumes: `GoodBase.MCP.Context.current().scope`, `GoodBase.MCP.Result`, `Runs`, `Registry`.

- [ ] **Step 1: Port the tests and make them fail**

`use GoodBaseWeb.MCPCase, async: false`, then in the module's own `setup_all` call `GoodBase.MCPEnv.put_mcp_server(GoodBase.Routines.MCP.Server)` (it runs after MCPCase's, and its `on_exit` restores first). Compile `GreetingFlow` in setup with `Bootstrap.prepare/2`, as GR does. GR's `mcp_post` becomes `post_mcp/5`; `call_tool/3` returns structured content and fails on a tool error, so write error cases with `post_mcp` and assert `result["isError"]`.

The tools/list test now expects the nine tools plus `whoami`.

New tests, matching the Review Focus:

```elixir
test "another account cannot read a run", %{mcp: mcp} do
  %{"run_id" => run_id} = call_tool(mcp, "start_flow", %{"flow" => "example_greeting", "input" => %{"name" => "Ada"}})
  other = other_account_mcp()  # a second user + account + token, as setup_mcp_account builds
  assert tool_error(other, "get_run", %{"run_id" => run_id}) =~ "No run"
  assert %{"runs" => []} = call_tool(other, "list_runs", %{})
end

test "a Member without routines:run is refused writes but may list" do
  %{user: user, account: account} = member_with_template_role(:member)
  mcp = %{account: account, token: access_token(user, account)}
  assert %{"flows" => _} = call_tool(mcp, "list_flows")

  for {tool, args} <- [{"start_flow", %{"flow" => "example_greeting"}}, {"run_action", %{"action" => "greet"}},
                       {"ask_agent", %{"agent" => "greeter", "signal" => "greet"}}] do
    body = json_response(post_mcp(build_conn(), account, mcp.token, call(tool, 1, args)), 200)
    assert body["error"]["code"] == -32_003
  end

  assert Repo.aggregate(GoodBase.Routines.AccountRun, :count) == 0
end

test "agent state is per account for the same agent_id" do
  # ask_agent greeter/greet with agent_id "shared" as account A ("Ada") and B ("Bo");
  # each reply's state holds only its own name.
end

test "a flow started by an agent's action belongs to the caller's account", %{mcp: mcp} do
  # ask_agent with the signal routed to start_greeting_flow; take run_id from the
  # agent state; get_run as the same account finds it, as another account does not.
end
```

`tool_error/3` and `other_account_mcp/0` are small helpers in the test module. Check `GreeterAgent`'s signal routes for the exact signal names before writing the last two tests.

Run: `mix test apps/goodbase_routines` — Expected: FAIL.

- [ ] **Step 2: Port the tool modules**

Changes beyond the rename:
- `use GoodBase.MCP.Tools` instead of the two Arbor `use` lines, and an `access` line before every tool, per the spec's table.
- `Scope.current()` becomes `GoodBase.MCP.Context.current().scope`. Read it inside `run`, never in a spawned process.
- `Scope.action_context/1` and `Scope.agent_instance_id/2` become `Runs.action_context/1` and `Runs.agent_instance_id/2`.
- `GoodRoutines.Core.MCP.Result` becomes `GoodBase.MCP.Result`. If a GR call site needs a function `GoodBase.MCP.Result` lacks, add it to the tool module, not to goodbase.
- Moduledocs: drop references to stdio and to `custom/`; say user code lives under a namespace configured for the registry.
- `Server`: drop GR's explicit `init/1` (the macro provides it).

Run: `mix test apps/goodbase_routines` — Expected: PASS.

- [ ] **Step 3: A misconfiguration fails loudly**

Add a test that `GoodBase.MCP.Policy.build(GoodBase.Routines.MCP.Server)` returns an error naming `routines:view` when the feature is not in the catalog (remove it from config in the test, restoring on exit). This is the "listed the tools without the feature" case.

---

### Task 6: Config, docs, verification

**Files:**
- Modify: `config/config.exs` (commented opt-in lines)
- Modify: `README.md`, `AGENTS.md` (both in `app/`), root `AGENTS.md`
- Modify: `apps/goodbase_routines/README.md`

- [ ] **Step 1: Opt-in config**

Next to `config :goodbase, GoodBase.MCP, ...` in `config/config.exs`, add commented-out lines from the spec's "Turning it on". A fresh clone still serves only `whoami`.

- [ ] **Step 2: Docs**

- `app/README.md`, new section "Routines", after "OAuth and MCP": what the nine tools do; turning it on (the two config lines, or adding the components to your own server); adding a flow, an action and an agent in your app (GR README's walkthrough with `MyApp.Routines.*`, the registry config and `context.scope`); starting a flow from an action with `Runs.start_flow/3`; the two permissions and their defaults; the examples being on in dev; removing the app (delete the directory, remove config lines naming it, `mix deps.unlock --unused`).
- "Adding tools in your app": one sentence that routines components can sit beside your own.
- `app/AGENTS.md`, new section "Routines", in the file's style: user flows, actions and agents live in the user app under a namespace listed in the registry config; never edit `GoodBase.Routines.*`; pass an action's `context` to `Runs.start_flow/3`; read `context.scope` and pass it to context functions; guard writes in actions with `Authorization.permission_transaction/3`.
- Root `AGENTS.md`: list `apps/goodbase_routines` among the upstream apps, optional.
- `apps/goodbase_routines/README.md`: two lines pointing at the `app/README.md` section.

- [ ] **Step 3: Prove the app is removable**

Move `apps/goodbase_routines` out of the tree temporarily, comment any config lines naming it, then run `mix compile --warnings-as-errors && mix test` from `app/`. Expected: PASS. Restore it. Not a kept test.

- [ ] **Step 4: Full check**

Run: `mix precommit` — Expected: PASS (format, credo, doctor, sobelow, dialyzer, tests).

- [ ] **Step 5: Verify in the running app**

Use the `verify-goodbase` skill with the two opt-in config lines on: on a disposable database, get an OAuth token for a seeded owner, then over HTTP call `run_action` `greet` with `{"name": "Ada"}`, `start_flow` `example_greeting`, `get_run` until it completes with `HELLO, ADA!`-shaped output, and `ask_agent` `greeter`. Then the same calls with a Member's token: lists succeed, the three writes get `-32003`. Save the evidence under `.verify/goodbase/`.
