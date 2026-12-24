# Hex plugins and schema upgrades

Use [source and provider modules](hooks.md) directly for application-local hooks. A Goodbase plugin is a trusted, compiled OTP library with no application startup callback. Review each package, its SQL files, and its transitive dependencies before adding it to a downstream umbrella app and committing `mix.lock`. Plugin code runs with the BEAM VM's full privileges. Admission controls dispatch and provides no sandbox.

For [coordinated deployments](../operations/deployment.md), the deploy runner runs signed post-deploy steps after fleet convergence, and you use `resume` for recovery. The direct sync commands below apply only to standalone hosts. Explicitly admit any plugin [data migrations](../operations/data-migrations.md) and keep their implementations in the release until they complete or are retired.

## Host setup

Add both fixture libraries to the owning app at version `~> 1.1.0`, and keep the same build and release configuration in `config/user_app.exs`. In this example, the host supplies the commerce and settings sources, while Goodbase already registers the member invitation source.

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

Omit both `:migration` and `:owner` for a stateless library. Named `:extra_plugins` entries precede the primary `:admitted` list. Set a named entry to `false` to suppress it. Leave the hooks `:admission` port unset when you use `GoodBase.Plugins`. At boot, Goodbase validates all sources once, resolves plugin descriptors, and publishes them alongside the hook runtime. Packages outside the admitted list receive no manifest call. When plugins are admitted, build and release checks validate the same hooks configuration without publishing it, so configure the activation and delivery ports in the build environment as well. Dispatch uses the catalog that selected the handler. Restart nodes after changing plugin configuration.

## Package and adapter

The [loyalty entry](../../app/apps/goodbase/test/fixtures/plugins/acme_loyalty/lib/plugin.ex) and [stateless settings entry](../../app/apps/goodbase/test/fixtures/plugins/acme_settings/lib/plugin.ex) show the closed string-keyed v1 manifest. Every key is required. `version` must equal the installed OTP application's SemVer string, and `host_api` is matched against `1.0.0`. Use qualified lowercase package IDs and single-segment handler IDs starting with a lowercase letter followed by lowercase letters, digits, or underscores. Keep each handler ID stable. Declare hard dependencies as `%{"id" => "acme.wallet", "version" => "~> 2.0"}`. Required providers must be installed and version-compatible. Dependency order is independent of hook priority.

Each handler entry declares its hook `key`, `contract` revision, `id`, and `kind`. Checks, filters, contributions, and actions accept an integer `priority` that defaults to `100`. A filter must declare its writable field subset under `fields`. Use `"resolve"` for an override, and `"live"` or `"durable"` for permitted event delivery modes. The hook source must include `:plugin` in its `consumers`. The entry module exports `manifest/0` and `handle(handler_id, context, data, service)`. The projected context map has string keys `"account_id"`, `"correlation_id"`, and `"event_id"`. Return the standard [hook result](hooks.md), or for observers return `:ok` or `{:error, reason}`.

When both `services` and `grants` are empty, omitting `:adapter` selects `GoodBase.Plugins.NoServices`, which rejects every service call. Otherwise, implement `GoodBase.Plugins.Adapter` in the host app. Its `services/0` callback lists known service IDs. Host `grants` must match the manifest's `services` list and be a subset of `adapter.services/0`. Only actions and event observers can call the local two-argument `service` function, and only during that invocation in the same process. In `call/4`, authorize the handler ID and service key together. Read the account, scope, and deduplication keys from the trusted invocation or event rather than plugin arguments, and check arguments against authoritative data. See the [fixture adapter](../../app/apps/goodbase/test/fixtures/plugins/shop/lib/adapter.ex). A service that calls `Repo.rollback/1` aborts the caller's transaction even if the caller ignores the hook result. Bump `contract_version/0`, which defaults to `1`, whenever callback semantics change.

An optional `extensions/0` callback returns a map with source modules under `:sources` and descriptors under `:settings`, `:secret_slots`, `:workers`, `:choices`, `:surfaces`, or `:inbound_webhooks`. The default catalog validates `:workers`, [rule `:choices`](hook-rules.md), and `:surfaces` operations. Custom settings and secret slots require a host activation catalog and validators under `GoodBase.Plugins`. Each validator's `validate!(plugin_id, value)` must reject unknown operations and return normalized public JSON data with stable IDs and contract revisions. Keep secrets and executable callbacks out of that projection. Entries under `:workers`, `:choices`, `:surfaces`, and `:inbound_webhooks` each need a unique string `"id"` distinct from every handler ID.

## Native registrations

Keep the v1 manifest and add `registrations/0` to the package entry module to declare native extensions. It returns a list of maps. For example, a shared pool can declare a node-local supervised child.

```elixir
def registrations do
  [%{kind: :runtime, key: "pool", capability: nil,
     options: %{scope: :node, supervisor: Acme.Pool}}]
end
```

Add `allowed_kinds: [:runtime]` to the host admission record for this example. The host validates each declared kind after compilation. Only modules belonging to the admitted OTP application can implement registrations, and a package cannot choose its own host grants. The plugin ID comes from the admission record. Give each declaration a stable string `key`. Set `owns: true` on one declaration for each new capability. Other declarations can reference that capability or an existing local capability. Infrastructure declarations use `capability: nil` and `owns: false`. Increment `revision` when callback semantics change, and review the resulting contract hash before rollout.

The [native example](../../app/apps/goodbase/test/fixtures/plugins/acme_native/lib/entry.ex) and [host admission](../../app/apps/goodbase/test/fixtures/plugins/native_host/admit.exs.in) show the full setup. For a permission group, register `:permission_feature` with a feature module. For `:mcp_component`, declare an account permission on each tool. Discovery and invocation both check current authority. See [web registrations](web.md#native-plugin-routes) and [activation and execution](plugin-activation.md#activation-modes).

## Install CRM

Back up existing databases before installing CRM, because the vCard migration `20261215140000` is irreversible. Keep one source of CRM code and one migration owner.

Install [the CRM plugin](https://github.com/agoodway/goodbase-plugin-crm/blob/main/test/fixtures/package/README.md) as a Mix dependency. Its repository, like every `agoodway/goodbase-plugin-*` repository, is private, so you need access from agoodway to fetch it. Follow its migration instructions before registering it through `:extra_plugins`. Keep import thresholds and free-mail domains in host configuration.

Drain old import consumers before switching builds, and keep the same database and queue. Run the `goodbase_crm:imports` workload on consumer nodes. Verify existing contacts, grants, operation IDs, and completion of pending imports. To roll back, stop the new build and restore the backup with the previous build. To remove CRM, drain jobs, remove admission, routes, and the dependency together, and rebuild. Keep public migration history and data for recovery.

## Activation authority

The host must set `:activation` on every admission record, including named `:extra_plugins` entries. Changing the activation mode changes the contract digest and retires existing approvals. Missing or `nil` values fail admission.

| Mode | Configuration authority | Permitted required providers | Receiver targets |
| --- | --- | --- | --- |
| `:installation` | Host, once for existing and future accounts | Installation | Installation or account |
| `:managed` | Host, per assigned account | Installation or managed | Assigned account |
| `:account` | Human account members with plugin management permissions | Any active provider in the account | Opted-in account |

The [activation guide](plugin-activation.md) covers deployment sync and host commands. Account plugin management allows edits only for `:account` admissions, while native installation entries appear read-only. Existing domain permissions still govern features in every mode, and hooks, rules, subscriptions, and workers keep their account scope.

For an [inbound integration](../features/webhooks.md#plugin-receivers), return `:inbound_webhooks` from the admitted adapter's `extensions/0`. A webhook-only package leaves the manifest `handlers` list empty and still exports `handle/4`.

```elixir
def extensions do
  %{inbound_webhooks: [%{id: "receive_events", handler: AcmeEvents.Inbound, version: 1}]}
end
```

Each receiver's capability `id` must be unique across the plugin, and its handler key must be unique across the entire host, including explicit inbound handlers. Bump `version` whenever callback semantics change. Admission validates the complete candidate before publication and requires the optional webhook validator.

## Account pages

For account-mode plugins, use the Plugins page in the account dashboard to approve individual capabilities. A plugin page uses an input-free read and can expose typed write actions. Discovery checks the activation mode and each operation permission. The server checks permissions again on submit and rejects stale generations. The browser UI supports string, integer, and boolean fields, and disables configuration when the host cannot supply safe credential choices.

## API, CLI and MCP

| CLI operation | API route | Required access |
| --- | --- | --- |
| `plugins list` | `GET /api/v1/plugins` | `api:read`, filtered by operation permissions |
| `plugins read` | `GET /api/v1/plugins/:id/reads/:operation` | `api:read` and the operation permission |
| `plugins run` | `POST /api/v1/plugins/:id/actions/:operation` | `api:write` and the operation permission |
| `plugins installed` and `plugins inspect` | `GET /api/v1/plugin-management` and `GET /api/v1/plugin-management/:id` | Human OAuth with `api:read` and `plugins:view` |
| `plugins update` | `PATCH /api/v1/plugin-management/:id` | Human OAuth with `api:write` and `plugins:manage` |

Pass the generation returned by discovery or a read when invoking an action. For management mutations, pass the binding revision from inspection. The update receipt contains only `plugin_id`, `enabled`, `revision`, and `generation`, so read the binding separately to inspect retained configuration. See the [CLI examples](../../clients/cli/help/plugins.txt) for request payloads.

For MCP, register a host tools component with an `access` rule and a `plugin_tool` declaration for each exposed operation. The bridge checks the version and schema at startup, and account activation and permissions govern discovery and invocation. See the [example tools](../../app/apps/goodbase/test/support/mcp_plugin_tools.ex).

## Runtime handoff

Read `GoodBase.Plugins.catalog()` after boot. Use `GoodBase.Plugins.Catalog.fetch/2` and `GoodBase.Plugins.Catalog.fetch_handler/3` to look up descriptors and handlers. The catalog exposes `requires`, `dependents`, and provider-first `order`. Compare each descriptor's `contract_id` separately from its settings version and `GoodBase.Plugins.Schema.ready?(repo, descriptor)`. The descriptor's `extensions` map holds normalized string-keyed data, including empty settings at version 1. Call `GoodBase.Plugins.Catalog.public/1` for authorized inventory. Never persist module names or service closures for dispatch.

Enable `acme.settings` before `acme.loyalty` in each account. A required provider must remain enabled and compatible while any dependent runs. Disable dependents before providers. This example approves only the `defaults` filter for a new binding. Use the current revision for later changes.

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

See [account activation](plugin-activation.md) for permissions and host extensions. The [local delivery gate](hooks-delivery.md) holds the binding lock through local writes. Use a separate gate for external IO.

## PostgreSQL and releases

Use EctoEvolver 0.1.x with immutable, two-digit up and down SQL pairs under `priv/plugin/sql/versions/v01/` through the declared target, from 1 to 99. Include `priv` in the Hex archive. Follow the [migration fixture](../../app/apps/goodbase/test/fixtures/plugins/acme_loyalty/lib/migration.ex). Reserve a dedicated lowercase PostgreSQL schema and the ordinary `schema_version` table comment for EctoEvolver. Use the global Ecto migration ledger; generated wrappers reject a tenant `--prefix` on both up and down runs. Version 0 requires an absent schema. Place one transactional statement per literal `--SPLIT--` chunk and qualify owned objects with `$SCHEMA$`. Both tokens are reserved even inside comments and string literals. Keep cross-package SQL in separately ordered host migrations.

From `app/`, after compiling, run these commands.

```sh
mix goodbase.plugins.gen.migration acme.loyalty --app shop
mix goodbase.plugins.check
```

Review and commit the generated wrapper files. Never edit applied wrappers or old SQL files. In CI, compare historical wrappers against the previous release ref in `PREVIOUS_RELEASE`, and recheck global migration timestamps after merging branches. Run this check from the umbrella root.

```sh
git diff --exit-code --no-renames --diff-filter=MD "$PREVIOUS_RELEASE" HEAD -- 'apps/*/priv/repo/migrations/*_goodbase_plugin_*.exs'
```

A code-only upgrade needs no new migration wrapper. Compare the Mix check fingerprint with the assembled release's final check. For standalone releases, deploy once with `bin/migrate`. SQL plugin deployments acquire a PostgreSQL advisory lock, check applied prefixes before running DDL, and verify exact targets before OAuth and post-migrate tasks. That advisory lock covers those post-migrate tasks too. An overlapping deployment fails immediately, so wait for the first deployment to finish and inspect its outcome before retrying. Gate rollout on the release check.

```sh
bin/goodbase eval 'GoodBase.Release.check_plugins!()'
```

After all nodes run the verified release, synchronize activation with `bin/goodbase eval 'GoodBase.Release.sync_plugins!()'`, and repeat this step after a rollback. Any error stops deployment, so investigate drift before retrying. Earlier committed steps survive later failures. Local `mix ecto.migrate` runs the same guarded wrappers. Enabling or disabling a plugin never runs DDL.

Prefer a forward fix over a rollback. Before rolling back, quiesce affected work, test against a backup, inspect all apps' migrations, and run rollback from the newer release that contains the down SQL. `GoodBase.Release.rollback(GoodBase.Repo, timestamp)` rolls back the named version and every later applied migration. Both release and umbrella rollbacks verify packaged history and the applied prefix under the deploy lock before running the first down step, and both reject ranges that cross configured irreversible versions even if the migration file is missing. Verify the database against the intended older release before starting it.

To retire a plugin, block new enables, remove dependents first, disable active bindings, drain pending work, and remove rule and operation references. Keep the dependency in `mix.exs` and replace its admission entry with a `:retained_migrations` entry under `GoodBase.Plugins` containing `:id`, `:app`, `:owner`, `:migration`, `:prefix`, and the frozen `:target`. That entry reserves the plugin ID and replays SQL history without exposing handlers. Removing the dependency altogether requires a reviewed migration-only replacement or a verified history baseline.

## Rehearsal

From `app/` with dependencies fetched, run `bash apps/goodbase/test/fixtures/plugins/rehearse.sh`. The script builds and unpacks Hex archives, exercises account activation, filters, live invitations, and durable delivery, and uses a disposable umbrella with isolated UTC PostgreSQL databases for release, upgrade, rollback, corruption, and retention checks. It requires local `postgres`/`postgres` credentials and database creation rights.

### Native release rehearsal

From `app/` with local PostgreSQL and fetched dependencies, run `bash apps/goodbase/test/fixtures/plugins/native_host.sh` to verify admission, activation, and retirement of a native Hex package.

## Fresh archive consumer

Run the [synthetic host](../../app/apps/goodbase/test/fixtures/plugins/app_packages/synthetic.sh) from `app/` with dependencies fetched and a private scratch directory.

```bash
export TMPDIR=$(mktemp -d "$HOME/gb-proof.XXXXXXXX")
bash apps/goodbase/test/fixtures/plugins/app_packages/synthetic.sh
```

The script builds a library archive, selects Core, Web, and a consumer, installs the [host configuration](../../app/apps/goodbase/test/fixtures/plugins/app_packages/synthetic/host.exs), repeats with the optional umbrella apps, and rebuilds after removal. Compare the [package entry](../../app/apps/goodbase/test/fixtures/plugins/app_packages/synthetic/lib/proof.ex) with the host allowlist. Keep one startup owner per service. In a deployed host, configure measured shutdown settings and select the intended workloads. For database packages, configure the owning application's `ecto_repos`, retain existing migration versions, and include packaged `priv` files. Run release migrations before routing traffic and run post-deploy steps after readiness. See [workloads](platform.md#package-workload-selection), [providers](domain.md#installation-providers), and [removal](plugin-activation.md#replacement-and-removal).

### Host-specific runtime settings

The [Runtime installation](../../app/apps/goodbase/test/fixtures/plugins/app_packages/runtime/install.exs) uses the host's `config_env()` to choose development, test, or production settings even though Mix compiles dependencies in production mode. An OTP release always runs in production mode. Keep the production API in the native catalog and install observation ingress through the host's `:pre_parser_plugs`. Because the two endpoints share a URL prefix, both cannot claim that prefix in the catalog. Remove ingress, plugin admission, and the optional Issues sink together.
