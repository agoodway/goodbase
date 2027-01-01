# Plugin testing

A `goodbase-plugin-*` repository ships four kinds of checks: a host admission test, query budgets for the callbacks the host invokes, a no-raise test and reductions budget for every `:telemetry` handler it attaches, and a tested unit for each thing it does for someone. Copy the section below into the plugin repository's `AGENTS.md`. The rest of this page shows each check against real host code.

## AGENTS.md section for plugin repositories

```markdown
## Tests and budgets

See https://github.com/agoodway/goodbase/blob/main/docs/extensibility/plugin-testing.md for examples.

- **Gate on counts, not times.** CI gates on query and reduction counts. Wall-clock numbers compare only on one machine and never approve a release. Never assert a duration in ExUnit.
- **Missing evidence is a failure.** A benchmark that records lost events, a breaker trip or a skipped test fails the check, even when every assertion it ran passed.
- **Prove each test can fail.** Before committing a test, make the change it guards against once, such as storing nothing, one extra query or one extra handler call, watch the test fail, then revert it.
- **Keep handlers cheap and total.** Code in a `:telemetry` handler runs in the caller's process: no I/O, never raise into the caller, and stay inside its reductions budget.

Every change ships:

- A host admission test: the plugin's `:extra_plugins` entry builds a catalog with its registrations, and boot refuses the entry when a grant it needs is removed.
- A query budget, with the host's `assert_query_budget(max, fun)`, for each callback the host invokes on its own path, such as hook handlers and worker ticks. Set `max` to the measured count plus at most two. A `run_unit` test needs no budget, because the units report shows its count.
- For each `:telemetry` handler: a test that input it cannot process returns `:ok` and leaves the caller's result unchanged, and a Benchee scenario whose reductions per call fail CI above +10% of the committed baseline. Budget the process that finishes the handler's work too.
- For each unit the plugin adds to the host's units report, the same four steps a product takes: wrap the business call in `GoodBase.Instrumentation.operation`, declare the unit in a `GoodBase.Features.Source` module registered as a `:feature_source`, tag one `run_unit` test per declared outcome, and check. Start every unit and feature ID with the plugin's ID, such as `goodbase.crm.contacts.create`. See "Units" in plugin-testing.md.
- Commit `priv/goodbase/unit_results.json`. After any change under `lib/`, `src/` or `priv/`, run the plugin's whole suite in the Goodbase checkout, then `mix goodbase.plugins.units <app>`, and commit the file it writes. CI runs `mix test apps/<app>/test`, then `mix goodbase.plugins.units <app> --check`, which fails when an outcome has no passing test or the file is out of date.
- Never edit host files to make a test pass. Open an RFC in agoodway/goodbase for the extension point instead.
```

## Host admission

The test "post-compile, OpenAPI and boot resolve identical registrations once per candidate" in [registration_test.exs](../../app/apps/goodbase/test/goodbase/plugins/registration_test.exs) is the pattern. It puts one admission record into `:extra_plugins`, builds the catalog the way `mix goodbase.plugins.check`, the candidate and boot each do, and asserts the same registrations come out of all three:

```elixir
TestEnv.put_env_on_exit(:goodbase, :extra_plugins,
  native: %{id: "acme.native", app: :acme_native, entry: Plugin,
            activation: :installation, grants: [], allowed_kinds: [:browser_router]}
)

check = Check.catalog!()
assert [row] = Registration.list(check, :browser_router)
```

Use the record from the plugin's README host admission snippet, so the test fails when the snippet drifts. Then remove one grant and assert the build raises `ArgumentError`, as "policies require exact installation grants" does in [admission_test.exs](../../app/apps/goodbase/test/goodbase/plugins/admission_test.exs). For a Hex release, also run the [native release rehearsal](plugins.md#native-release-rehearsal).

## Query budgets

`assert_query_budget(max, fun)` from the host's `GoodBase.QueryBudget` (`app/apps/goodbase/test/support/query_budget.ex`, imported with `import GoodBase.QueryBudget`) counts `[:goodbase, :repo, :query]` events from the test process and from every process that lists it in `$callers`, including `begin` and `commit`. It returns `fun`'s result and lists each query's source and operation when the count is over `max`. Call the hook handler or worker tick directly inside `fun`. A PgFlow job the test did not start is not counted, so budget each job in its own test.

## Units

A plugin adds units to the host's [units report](../../app/AGENTS.md#add-a-unit-wrap-declare-tag-check) with the same four steps a product takes: wrap, declare, tag, check. Its tests run in the Goodbase checkout its CI copies it into, so `run_unit` is available there. Products never run a plugin's tests, so the plugin ships its results with its code. The examples below add a `goodbase.crm.contacts.create` unit to the CRM plugin.

1. **Wrap the business call** in the context function every entry point calls:

   ```elixir
   def create_contact(scope, attrs) do
     GoodBase.Instrumentation.operation(
       scope,
       "goodbase.crm.contacts.create",
       [classify: &create_outcome/1],
       fn -> Access.guarded(scope, @edit, fn -> insert(scope, prepare(scope, attrs)) end) end
     )
   end
   ```

2. **Declare the unit** in a `GoodBase.Features.Source` module in the plugin, and register it in the plugin's `registrations/0`:

   ```elixir
   %{kind: :feature_source, key: "contacts", capability: nil,
     options: %{module: GoodBase.CRM.Features.Contacts}}
   ```

   Every feature and unit ID starts with the plugin's ID, such as `goodbase.crm.contacts` and `goodbase.crm.contacts.create`, so it can't collide with a product's or another plugin's. The catalog check fails on any other ID. A unit may still name a Goodbase operation, such as `members.invite`.

3. **Tag one test per declared outcome.** Import `GoodBase.Features.Testing`, run the call inside `run_unit` and assert the stored state:

   ```elixir
   import GoodBase.Features.Testing

   @tag unit: "goodbase.crm.contacts.create", outcome: :rejected
   test "someone without the permission adds nothing", ctx do
     %{user: user, account: account} = member_with_custom_role(permissions: [])
     scope = account_scope_fixture(user, account)

     assert {:error, :forbidden} =
              run_unit(ctx, fn ->
                CRM.create_contact(scope, %{"given_name" => "Ada"})
              end)

     assert contacts(account) == []
   end
   ```

4. **Check** in the Goodbase checkout, from `app/`, with the plugin copied into `apps/<app>` and admitted in `config/user_app.test.exs`, as the plugin's CI does:

   ```sh
   mix test apps/goodbase_crm/test
   mix goodbase.plugins.units goodbase_crm --check
   ```

   To write the results file, run `mix goodbase.plugins.units goodbase_crm` after the full suite instead. It writes `apps/goodbase_crm/priv/goodbase/unit_results.json` with each outcome's result, the Goodbase commit the tests ran against and a fingerprint of the plugin's `lib/`, `src/` and `priv/`. Copy that file into the plugin repository and commit it. `--check` fails when an outcome has no passing test, or when the committed file is out of date because the plugin's code or an outcome's result changed. A new Goodbase commit alone doesn't make it out of date. Both refuse to run unless the last `mix test` ran the plugin's whole suite, with no file or `--only` filter. That run prints `partial run`, because it leaves out the host's tests, and still counts.

The plugin's CI runs the tests, then the check:

```yaml
- name: Run plugin tests
  run: |
    mix ecto.create --quiet
    mix ecto.migrate --quiet
    mix test apps/goodbase_crm/test

- name: Check shipped unit results
  run: mix goodbase.plugins.units goodbase_crm --check
```

A product that installs the plugin admits `:feature_source` in the plugin's `:extra_plugins` entry in `config/user_app.exs`. Put the same entry in the plugin's README host admission snippet and its test host fixture:

```elixir
config :goodbase, :extra_plugins,
  crm: %{
    id: "goodbase.crm",
    app: :goodbase_crm,
    entry: GoodBase.CRM.Plugin,
    activation: :installation,
    grants: [],
    allowed_kinds: [
      :feature_source,
      :permission_feature,
      :hook_source,
      :browser_router,
      :navigation,
      :api_router,
      :post_session_plug,
      :mcp_component,
      :workload
    ]
  }
```

**A plugin's first unit is a breaking upgrade.** A product whose entry lacks `:feature_source` stops at boot, with an error that names the kind to add. Say so in the plugin's README and release notes.

**List the plugin's permissions in its README, with the roles each is for.** Installing it gives them only to Owners and to accounts created later, so a product with customers needs a migration that calls `GoodBase.Authorization.grant_to_template_roles/2`.

In the product, a full `mix test` uses the plugin's shipped results only while their fingerprint matches the installed code, and copies them into the product's results, so a deploy ships them with no other step. The units pages show such an outcome as "Tested by plugin" with the Goodbase commit its tests ran against, and say when the plugin's results are out of date, missing or unreadable. A product can tag its own test with the plugin's unit, and that result replaces the plugin's. **A plugin's missing or failed test doesn't fail the product's check**: `mix goodbase.units` lists it under the plugin's name, because only the plugin can fix it. It fails the plugin's own CI. A product's own failing test of a plugin's unit still fails the product's check.

The host's operations are observed first, then each plugin's. An operation past the limit of 32 isn't recorded, and the units pages show it as "Not recorded: over the limit" without stopping development or tests.

## Telemetry handlers

A handler runs inside whichever process emitted the event, so its cost and its crashes land on the host's callers. Runtime's [`Callback.handle/4`](../../app/apps/goodbase_runtime/lib/goodbase/runtime/production/collector/callback.ex) is the pattern for the handler: it catches every error, clears its own state and returns `:ok`. [runtime_handlers.exs](../../tools/goodbase_bench/workers/benchee/runtime_handlers.exs) is the pattern for the benchmark: each scenario runs against an empty-handler control, checks after the timed call that the handler did its full work, and fails the run on lost events.

`just bench check` measures [Runtime's handlers and writer](../../tools/goodbase_bench/README.md#runtime-handler-budget), not installed plugins. A plugin checks its own baseline in its own CI. Fail above 110% of the committed average reductions for each handler minus its control and separately for each writer pass per save. Otherwise moving work to the writer can hide a regression. Rebaseline only when changing the pinned OTP version.
