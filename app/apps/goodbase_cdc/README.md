# GoodBase CDC (`goodbase_cdc`)

PostgreSQL logical replication change data capture, account-scoped routing, and authorized PgFlow triggers for Goodbase.

## Installation

CDC is an opt-in umbrella app. It stays out of the build until `app/user_apps.exs` includes it:

```elixir
[include: [:goodbase_cdc]]
```

With `[only: [...]]`, list `:goodbase_cdc` there instead. For a one-off command, set `GOODBASE_APPS=all`.

## Host Configuration

Upstream config registers the CDC migrations on `GoodBase.Repo` when the app is active. Capture stays disabled until you set `enabled: true`. Admit the plugin in `app/config/user_app.exs`:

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

Keep `GoodBase.Authorization.Execution` host-configured when enabling `Triggers.Service`. Run `mix ecto.migrate` to install the CDC tables. Set up reader provisioning and destinations with the [phase guides](docs/cdc/phase-1.md) and [triggers](TRIGGERS.md).
