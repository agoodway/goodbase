# GoodBase CDC (`goodbase_cdc`)

PostgreSQL logical replication change data capture, account-scoped routing, and authorized PgFlow triggers for Goodbase.

## Installation

CDC ships in Goodbase. If you previously installed the standalone package, remove its Git dependency and preserve the existing migration history and stream configuration. Use a single copy of CDC.

To add CDC to the default apps, put this in `app/user_apps.exs`:

```elixir
[include: [:goodbase_cdc]]
```

With `:only`, add `:goodbase_cdc` to the list. With `:exclude`, switch to `:only` and list all apps you want to keep, including both core apps and your product apps. The [selection rules](../../README.md#scoping-optional-apps) also cover environment overrides.

Run `mix deps.get` and `mix ecto.migrate` from `app/` with the same selection used to build the release.

## Host Configuration

Upstream config registers the CDC migrations on `GoodBase.Repo` when the app is active. Capture stays disabled until you set `enabled: true`. Register the bundled runtime alongside any existing entries in `app/config/user_app.exs`:

```elixir
config :goodbase, :extra_plugins,
  cdc: %{
    id: "goodbase.cdc",
    app: :goodbase_cdc,
    entry: GoodBase.CDC.Plugin,
    activation: :installation,
    grants: [],
    allowed_kinds: [:workload_source, :pgflow_group, :runtime]
  }
```

1. Provision a dedicated publication and permanent logical slot. Check [replica identity](docs/cdc/phase-1.md#publication-and-replica-identity) and set a finite WAL retention budget.
2. Configure the stream, publication, slot, tables and destinations under `config :goodbase_cdc, GoodBase.CDC`. See the [webhook example](docs/cdc/phase-1.md#example-contract) and [Realtime setup](../goodbase_realtime/README.md). Supply `:connection` in `app/config/user_app.runtime.exs` with a dedicated non-superuser replication login, peer-verified TLS and access to `pg_control_system()` on the same database as `GoodBase.Repo`.
3. Set `enabled: true` when ready. If you restrict `GOODBASE_WORKLOADS`, include `goodbase_cdc` on capture nodes. Run one reader per slot and set `reader: false` on additional polling nodes. Monitor slot progress and retained WAL even while capture is stopped.

For [triggers](TRIGGERS.md), select `goodbase:pgflow` on workers. The CDC registration supplies the action job. Configure `GoodBase.Authorization.Execution` in the host for `Triggers.Service`.

## Disabling CDC

Stop readers and drain outstanding work before removing admission and CDC routes. Keep the app selected while its migrations are needed. Preserve stream state and monitor retained WAL during the outage. Confirm slot continuity before resuming capture. See [operations and recovery](docs/cdc/phase-1.md#operations-and-recovery).

## Verification

From `app/`, run `GOODBASE_APPS=all mix test apps/goodbase_cdc/test` for the standard suite. This override selects every app for that command. The suite registers its own CDC entry. Use a [disposable logical replication database](docs/cdc/wave3-integration.md) for tests tagged `:logical`.
