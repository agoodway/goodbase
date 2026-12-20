# Hex plugins and schema upgrades

For [coordinated deployments](../../docs/deployment.md), the runner executes signed postdeploy after fleet convergence. Use resume for recovery. Direct sync instructions below apply only to standalone hosts. Explicitly admit plugin [data migrations](../../docs/data-migrations.md) and retain their implementations until completed or retired.


Use [source and provider modules](hooks.md) directly for application-local
hooks. A plugin is a trusted, compiled OTP library with no startup callback.
Review the package, its SQL and transitive dependencies before adding it to
a downstream umbrella app and committing the lock. Package code runs with
the VM's privileges. Admission controls dispatch and provides no sandbox.

## Host setup

Add both fixture libraries to the owning app at version `~> 1.1.0`. Keep
the same build and release configuration in `config/user_app.exs`. Here the
host supplies the commerce and settings sources. GoodBase already registers
the member invitation source.

```elixir
config :shop, ecto_repos: [GoodBase.Repo]

config :goodbase, GoodBase.Hooks,
  sources: [Shop.Commerce, Shop.Settings],
  activation: {GoodBase.Plugins.Activation, nil},
  delivery: {GoodBase.Hooks.DeliveryAdapter,
             with_effect: &GoodBase.Plugins.Activation.with_local_effect/3}

config :goodbase, GoodBase.Plugins,
  admitted: [
    %{id: "acme.settings", app: :acme_settings, entry: AcmeSettings.Plugin,
      activation: :account, adapter: Shop.Adapter, grants: ["settings.notify"]},
    %{id: "acme.loyalty", app: :acme_loyalty, entry: AcmeLoyalty.Plugin,
      activation: :account, adapter: Shop.Adapter, grants: ["loyalty.credit"],
      migration: AcmeLoyalty.Migration, owner: :shop}
  ]
```

Omit both migration and owner for a stateless library. Named
`:extra_plugins` entries precede the primary list. Set a named entry to
`false` to suppress it. Leave the hooks admission port unset when using
this builder. Boot validates all sources once, resolves descriptors, then
publishes them with the hook runtime. Packages outside the list get no
manifest call. With admitted plugins, build and release checks validate the
same hooks configuration without publishing it. Configure the activation and
delivery ports in the build environment as well. Dispatch uses the catalog
that selected the handler. Restart after changing configuration.

## Package and adapter

The [loyalty entry](../apps/goodbase/test/fixtures/plugins/acme_loyalty/lib/plugin.ex)
and [stateless settings entry](../apps/goodbase/test/fixtures/plugins/acme_settings/lib/plugin.ex)
show the closed string-keyed v1 manifest. All keys are required. Version
must equal the installed application SemVer. Host API is 1.0.0.
Use qualified lowercase IDs and single-segment handler IDs, allowing
digits and underscores after the initial letter. Keep each handler ID
stable. Declare hard dependencies as `%{"id" => "acme.wallet", "version" => "~> 2.0"}`.
Providers must be installed and compatible. Dependency order is independent
of hook priority.

Declare the hook key, contract revision, handler ID and kind. Checks,
filters, contributions and actions accept integer priority (default 100).
A filter must declare its writable field subset. Use `resolve` for an
override and `live` or `durable` for permitted event modes. The source
must allow plugin consumption. The package exports `manifest/0` and
`handle(handler_id, context, data, service)`. The projected context has
string keys for account_id, correlation_id and event_id. Return the
[hook result](hooks.md) or, for observers, `:ok` or `{:error, reason}`.

If services and grants are both empty, omitting the adapter selects
`GoodBase.Plugins.NoServices`, which rejects every call. Otherwise implement
`GoodBase.Plugins.Adapter` locally. Its `services/0` lists known
service IDs. Host grants must exactly match the manifest services and be
a subset of this list. Only actions and observers can call the local
two-argument service function, during that invocation and in its process.
In `call/4`, authorize the handler and service together. Use the trusted
invocation or event for account, scope and deduplication. Check arguments
against authoritative data. See the [fixture adapter](../apps/goodbase/test/fixtures/plugins/shop/lib/adapter.ex).
A service calling `Repo.rollback/1` aborts the caller's transaction even if
the caller ignores the hook result. Bump `contract_version/0` (default 1) when callback semantics change.

Optional `extensions/0` returns a map with source modules under `:sources`
and descriptors under `:settings`, `:secret_slots`, `:workers`, `:choices`
`:surfaces` or `:inbound_webhooks`. The default catalog validates workers, [rule choices](hook-rules.md)
and operation surfaces. Custom settings and secret slots require a host
activation catalog and validators under `GoodBase.Plugins`. Each
`validate!(plugin_id, value)` must reject unknown operations and return
normalized public JSON data using stable IDs and contract revisions. Keep secrets and executable
callbacks out of this projection. Workers, choices and surfaces each
need a unique string `"id"` distinct from every handler ID.

## Native registrations

Keep the v1 manifest and add `registrations/0` to the package entry. It returns
a list of maps. For example, a shared pool can declare a node-local child.

```elixir
def registrations do
  [%{kind: :runtime, key: "pool", capability: nil,
     options: %{scope: :node, supervisor: Acme.Pool}}]
end
```

Add `allowed_kinds: [:runtime]` to the host admission record for this example.
The host validates each kind after compilation. Only modules belonging to the
admitted OTP application can implement registrations. A package cannot choose
its own host grants. The plugin ID comes from admission. Give each declaration
a stable string key. Set `owns: true` on exactly one declaration for each new
capability. Other declarations can refer to it or to an existing local
operation. Infrastructure uses `capability: nil`. Increment `revision` when
changing callback semantics. Review the resulting contract hash before rollout.

The [native example](../apps/goodbase/test/fixtures/plugins/acme_native/lib/entry.ex)
and [host admission](../apps/goodbase/test/fixtures/plugins/native_host/admit.exs.in)
show the full setup. For a permission group, register `:permission_feature`
with a feature module. For `:mcp_component`, declare an account permission on
each tool. Discovery and invocation both check current authority. See
[web registrations](extensibility-web.md#native-plugin-routes) and
[activation and execution](../../docs/plugin-activation.md#activation-modes).

## Install CRM

**Back up existing databases first.** The vCard migration `20261215140000`
is irreversible. Keep one source of CRM code and one migration owner.

Install [the CRM plugin](https://github.com/agoodway/goodbase-plugin-crm/blob/main/test/fixtures/package/README.md) as a Mix dependency. Follow its migration instructions before registering it through `:extra_plugins`. Keep import thresholds and free-mail domains in host configuration.

Drain old import consumers before switching builds. Keep the same database
and queue. Run the `goodbase_crm:imports` workload on consumer nodes. Verify
existing contacts, grants, operation IDs and completion of the pending import.
To roll back, stop the new build and restore the backup with the previous
build. To remove CRM, drain jobs and remove admission, routes and the dependency
together, then rebuild. Retain public migration history and data for recovery.

## Activation authority

The host must set `activation` on every admission, including named entries.
Changing the mode changes the contract and retires existing approvals.
Missing and `nil` values fail admission.

| Mode | Configuration authority | Permitted required providers | Receiver targets |
| --- | --- | --- | --- |
| `:installation` | Host, once for existing and future accounts | Installation | Installation or account |
| `:managed` | Host, per assigned account | Installation or managed | Assigned account |
| `:account` | Human account members with plugin management permissions | Any active provider in the account | Opted-in account |

The [activation guide](../../docs/plugin-activation.md) covers deployment sync
and host commands. Account plugin management allows changes only to `:account` admissions. Native installation entries are read-only.
Existing domain permissions still control features in every mode. Hooks,
rules, subscriptions and workers keep their account scope.

For an [inbound integration](../apps/goodbase_webhooks/README.md#plugin-receivers),
the admitted adapter returns the following extension. A webhook-only entry
uses an empty manifest handlers list and still exports `handle/4`.

```elixir
def extensions do
  %{inbound_webhooks: [%{id: "receive_events", handler: AcmeEvents.Inbound, version: 1}]}
end
```

The capability ID must be unique across the plugin. The handler key must be
unique across the whole host, including explicit handlers. Bump the declaration
version whenever callback semantics change. Admission checks the complete
candidate before publication and requires the optional webhook validator.

## Account pages

For account-mode plugins, use the account dashboard’s Plugins page to approve individual capabilities.
A page uses an input-free read and can offer typed write actions. Discovery
checks the activation mode and each operation permission. The server
checks permissions again on submit and rejects stale generations. The
browser supports strings, integers and booleans. It disables configuration
when the host cannot supply safe credential choices.

## API, CLI and MCP

| CLI operation | API route | Required access |
| --- | --- | --- |
| `plugins list` | `GET /api/v1/plugins` | `api:read`, filtered by operation permissions |
| `plugins read` | `GET /api/v1/plugins/:id/reads/:operation` | `api:read` and the operation permission |
| `plugins run` | `POST /api/v1/plugins/:id/actions/:operation` | `api:write` and the operation permission |
| `plugins installed` and `plugins inspect` | `GET /api/v1/plugin-management` and `GET /api/v1/plugin-management/:id` | Human OAuth with `api:read` and `plugins:view` |
| `plugins update` | `PATCH /api/v1/plugin-management/:id` | Human OAuth with `api:write` and `plugins:manage` |

Use the generation from discovery or a read to invoke an action. For
management, submit the binding revision from inspection. The update receipt
contains only `plugin_id`, `enabled`, `revision` and `generation`. Read the
binding separately to inspect retained configuration. See the
[CLI examples](../../clients/cli/help/plugins.txt) for request bodies.

For MCP, register a host tools component with an `access` rule and a
`plugin_tool` declaration for each exposed operation. The bridge verifies
the version and schema at startup. Account activation and permissions
control discovery and invocation. See the
[example tools](../apps/goodbase/test/support/mcp_plugin_tools.ex).

## Runtime handoff

Read `GoodBase.Plugins.catalog()` after boot. Use `Catalog.fetch/2` and
`Catalog.fetch_handler/3` in the plugins namespace. The catalog exposes
`requires`, `dependents` and provider-first `order`. Compare each
descriptor's `contract_id` separately from settings version and
`Schema.ready?(repo, descriptor)`. The descriptor's `extensions` map holds
normalized string-keyed data, including empty settings at version 1.
Use `Catalog.public/1` for authorized inventory. Never persist module names
or service closures for dispatch.

Enable `acme.settings` before `acme.loyalty` in each account. The provider
must remain enabled and compatible while the dependent runs. Disable in
reverse order. This example approves only the settings default filter for
a new binding. Use the current revision for subsequent changes.

```elixir
alias GoodBase.Plugins
id = "acme.settings"
plugin = Plugins.catalog().by_id[id]
attrs = %{
  contract_id: plugin.contract_id,
  settings_version: 1,
  capabilities: ["defaults"],
  settings: %{},
  secret_refs: %{}
}
Plugins.Activation.enable(scope, id, attrs, 0)
```

See [account activation](../../docs/plugin-activation.md) for permissions and
host extensions. The [local delivery gate](../../docs/hooks-delivery.md) holds
the binding lock through local writes. Use a separate gate for external IO.

## PostgreSQL and releases

Use EctoEvolver 0.1.x with immutable, two-digit up/down pairs under
`priv/plugin/sql/versions/v01/` through the declared target (1–99).
Include priv in the Hex archive. Follow the [migration fixture](../apps/goodbase/test/fixtures/plugins/acme_loyalty/lib/migration.ex).
Reserve a dedicated lowercase schema and the ordinary schema_version table
comment for Evolver. Use the global Ecto ledger. Wrappers reject a tenant
`--prefix` on both up and down. Version zero requires an absent schema. Use one
transactional statement per literal `--SPLIT--` chunk and qualify owned
objects with `$SCHEMA$`. Both tokens are reserved even inside comments
and strings. Keep cross-package SQL in separately ordered host migrations.

From `app/`, after compilation, run

```sh
mix goodbase.plugins.gen.migration acme.loyalty --app shop
mix goodbase.plugins.check
```

Review and commit the generated wrappers. Never edit applied wrappers or
old SQL. In CI compare historical files against the previous release and
recheck global timestamps after merging branches. From the umbrella
root, check changed and deleted wrappers against the previous release ref
in `PREVIOUS_RELEASE`.

```sh
git diff --exit-code --no-renames --diff-filter=MD "$PREVIOUS_RELEASE" HEAD -- 'apps/*/priv/repo/migrations/*_goodbase_plugin_*.exs'
```

A code-only upgrade needs no new wrapper. Compare the Mix fingerprint with the assembled
release's final check. For standalone releases deploy once with `bin/migrate`. SQL plugin deployments
take a PostgreSQL advisory lock, check applied prefixes before DDL and
verify exact targets before OAuth and post-migrate tasks. The lock covers
those tasks too. An overlapping deployment fails immediately. Wait for the
first deployment to finish and check its outcome before retrying. Gate rollout on

```sh
bin/goodbase eval 'GoodBase.Release.check_plugins!()'
```

After all nodes run the verified release, synchronize activation with
`bin/goodbase eval 'GoodBase.Release.sync_plugins!()'`. Repeat this step
after a rollback. An error stops deployment. Investigate drift before retrying. Earlier
committed steps survive later failures. Local `mix ecto.migrate` runs the
same guarded wrappers. Activation and disable never run DDL.

Prefer a forward fix. Before rollback, quiesce affected work, test a
backup, inspect all apps' migrations and use the newer release containing
the down SQL. `GoodBase.Release.rollback(GoodBase.Repo, timestamp)` includes
the named version and all later applied migrations. Both release and
umbrella rollback verify packaged history and the applied prefix under
the same lock before the first down step. They reject ranges crossing
configured irreversible versions even if the migration file is missing. Verify against the intended older release before starting it.

To retire a plugin, block enables, remove dependents first, disable
bindings, drain pending work and remove rule and surface references.
Keep the dependency and replace admission with a `:retained_migrations`
entry under `GoodBase.Plugins` containing `:id`, `:app`, `:owner`,
`:migration`, `:prefix` and frozen `:target`. It reserves the identity and
replays SQL without exposing handlers. Removing the dependency requires
a reviewed migration-only replacement or a verified history baseline.

## Rehearsal

From `app/` with dependencies fetched, run `bash apps/goodbase/test/fixtures/plugins/rehearse.sh`.
It builds and unpacks actual Hex archives, exercises account activation,
filters, live invitations and durable delivery, and uses a disposable umbrella and isolated UTC PostgreSQL
databases for release, upgrade, rollback, corruption and retention checks.
It requires local postgres/postgres credentials and database creation rights.

### Native release rehearsal

From `app/` with local PostgreSQL and fetched dependencies, run
`bash apps/goodbase/test/fixtures/plugins/native_host.sh` to check admission,
activation and retirement of a Hex package.

## Fresh archive consumer

Run the [synthetic host](../apps/goodbase/test/fixtures/plugins/app_packages/synthetic.sh)
from `app/` with dependencies already fetched and a private scratch directory.

```bash
export TMPDIR=$(mktemp -d "$HOME/gb-proof.XXXXXXXX")
bash apps/goodbase/test/fixtures/plugins/app_packages/synthetic.sh
```

The example builds a library archive, selects Core, Web and a consumer,
installs the [host configuration](../apps/goodbase/test/fixtures/plugins/app_packages/synthetic/host.exs),
then repeats with the optional umbrella apps and rebuilds after removal.
Compare the [package entry](../apps/goodbase/test/fixtures/plugins/app_packages/synthetic/lib/proof.ex)
with the host's allowlist. Keep one startup owner per service. In a deployed
host use measured shutdown settings and a selected workload. For database
packages configure the owning application's `ecto_repos`, keep existing
migration versions and include packaged private files. Run release migrations
before traffic and postdeploy after readiness. See [workloads](extensibility-platform.md#package-workload-selection),
[providers](extensibility-domain.md#installation-providers) and
[removal](../../docs/plugin-activation.md#replacement-and-removal).

### Host-specific runtime settings

The [Runtime installation](../apps/goodbase/test/fixtures/plugins/app_packages/runtime/install.exs)
uses the host's `config_env()` to choose development, test or production
even though Mix compiles the dependency in production mode. An OTP release
always uses production. Keep the production API in the native catalog
and install observation ingress through the host's `:pre_parser_plugs`.
The two surfaces share a prefix and cannot both claim that prefix in the
catalog. Remove ingress, admission and the optional Issues sink together.
