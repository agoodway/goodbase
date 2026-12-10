# Getting started

Build your product as one new app beside Goodbase's, and leave Goodbase's apps
unedited. Your code lives in `app/apps/<your_app>` and your config in
`app/config/user_app.exs`, so `git rebase upstream/main` pulls in upstream
fixes without conflicts.

The steps below make an app called `my_app` with one account page, one
permission and one table. Replace `my_app` and `MyApp` with your own name.

## 1. Make your copy

A GitHub fork of a public repository must stay public. For a private product,
make a new repository and keep Goodbase as a second remote:

```bash
git clone https://github.com/agoodway/goodbase my-product && cd my-product
git remote rename origin upstream
git remote add origin git@github.com:you/my-product.git
git push -u origin main
just setup
```

`just setup` needs Elixir and PostgreSQL. `just up` starts the server.

## 2. Add your app

Generate a new umbrella app and `app/config/user_app.exs` in one command from
`app/`:

```bash
cd app && mix goodbase.gen.app my_app --mcp
```

Pass `--with-routines` as well to wire in `goodbase_routines`'s permissions and
MCP tool components. Add individual MCP tools (optionally with a linked `ui://`
MCP Apps view) anytime with:

```bash
mix goodbase.gen.mcp_tool list_widgets --app my_app --permission my_app:view
```

If you prefer to create the app manually with `cd app/apps && mix new my_app --sup`,
add `elixirc_paths` and `aliases` to `apps/my_app/mix.exs` and replace `deps`:

```elixir
      elixirc_paths: elixirc_paths(Mix.env()),
      aliases: aliases(),

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      {:goodbase, in_umbrella: true},
      {:goodbase_web, in_umbrella: true}
    ]
  end

  # Your tests need your tables and Goodbase's in the test database.
  defp aliases do
    [
      setup: ["deps.get", "ecto.migrate"],
      "ecto.migrate": [
        "ecto.migrate --migrations-path ../goodbase/priv/repo/migrations " <>
          "--migrations-path priv/repo/migrations"
      ],
      test: ["ecto.create --quiet", "ecto.migrate --quiet", "test"]
    ]
  end
```

`apps/goodbase_routines` is an optional upstream app built the same way, so
read its `mix.exs` when in doubt. Give your app's `.formatter.exs`
`import_deps: [:ecto, :ecto_sql, :phoenix, :goodbase]` so `mix format` keeps
Goodbase's macros, such as `access`, without parentheses.

## 3. Add your config

Create `app/config/user_app.exs`. Upstream never ships this file;
`config/config.exs` imports it after its own defaults, so your settings win.
Keyword lists merge by key, so you set only what you change.

```elixir
import Config

config :my_app, ecto_repos: [GoodBase.Repo]

config :goodbase_web, :brand, name: "Widgetly", mark: "WD"
config :goodbase_web, :browser_router, MyAppWeb.Router
config :goodbase, GoodBase.Authorization, features: [MyApp.Permissions]

config :goodbase_web, :dashboard_nav,
  account: [
    items: [
      widgets: [
        label: "Widgets",
        icon: "hero-cube",
        path: "/dashboard/accounts/:account_slug/widgets",
        permission: "widgets:view"
      ]
    ]
  ]
```

`dev.exs`, `test.exs` and `prod.exs` load after it and still win for the
settings they make. Secrets read from the environment go in
`config/runtime.exs`, which is upstream's.

## 4. Write the app

A permission, in `lib/my_app/permissions.ex`:

```elixir
defmodule MyApp.Permissions do
  @behaviour GoodBase.Authorization.Feature

  alias GoodBase.Authorization.Permission

  @impl true
  def key, do: "widgets"

  @impl true
  def name, do: "Widgets"

  @impl true
  def permissions do
    [
      %Permission{
        name: "widgets:view",
        description: "See widgets",
        default_roles: [:admin, :member]
      }
    ]
  end
end
```

A router and an account page, in `lib/my_app_web/`. `account_scope` mounts the
page at `/dashboard/accounts/:account_slug/widgets`, inside the dashboard
layout, for members of that account only:

```elixir
defmodule MyAppWeb.Router do
  use GoodBaseWeb.BrowserRouter

  account_scope MyAppWeb do
    live "/widgets", WidgetsLive, :index
  end
end

defmodule MyAppWeb.WidgetsLive do
  use GoodBaseWeb, :live_view

  @impl true
  def mount(_params, _session, socket) do
    {:ok, assign(socket, page_title: "Widgets", active_nav: :widgets)}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <h1>Widgets for {@current_account.name}</h1>
    """
  end
end
```

A migration, in `priv/repo/migrations/`. Goodbase's keys are UUIDs, so use
`:binary_id` for your keys and for references to its tables:

```elixir
create table(:widgets, primary_key: false) do
  add :id, :binary_id, primary_key: true
  add :account_id, references(:accounts, type: :binary_id, on_delete: :delete_all), null: false
  add :name, :string, null: false
  timestamps(type: :utc_datetime)
end
```

Run `mix ecto.migrate` from `app/`; it runs every app's migrations.

## 5. Test it

Your tests use Goodbase's test cases and fixtures. Start `goodbase_web` in
`test/test_helper.exs`:

```elixir
{:ok, _} = Application.ensure_all_started(:goodbase_web)
ExUnit.start()
Ecto.Adapters.SQL.Sandbox.mode(GoodBase.Repo, :manual)
```

```elixir
defmodule MyAppWeb.WidgetsLiveTest do
  use GoodBaseWeb.ConnCase, async: true

  import GoodBase.AccountsFixtures
  import Phoenix.LiveViewTest

  test "a member sees the widgets page", %{conn: conn} do
    account = account_fixture()
    user = user_fixture()
    account_user_fixture(user, account, :member)

    {:ok, _view, html} =
      conn |> log_in_user(user) |> live("/dashboard/accounts/#{account.slug}/widgets")

    assert html =~ "Widgets for #{account.name}"
  end
end
```

Run tests from the repository root with `just test`, and the full gate with
`just check`. Running one upstream app's tests from inside its own directory
fails at boot once your config names your modules, because that app does not
compile yours.

## 6. Everything else plugs in through config

| You want | Read |
|---|---|
| Admin pages | `admin_scope` in your router, and `:admin_nav` (`app/AGENTS.md`, "Admin section") |
| Your own account home page | `:dashboard_home` (`app/AGENTS.md`, "Account-scoped routes") |
| Account menu and top bar items | `:user_menu`, `:dashboard_top_bar` (`app/AGENTS.md`, "Brand and a user app's hooks") |
| JSON API routes | `app/README.md`, "Adding routes in your app"; then `just cli spec` and a command in `clients/cli/src/commands/app.rs` |
| MCP tools | `app/README.md`, "Adding tools in your app" |
| Notifications and email templates | `app/README.md`, "Adding notifications in your app" and "Adding email templates in your app" |
| JavaScript hooks and CSS | `apps/goodbase_web/assets/js/user_app.js` and `assets/css/user_app.css`, which upstream ships empty and never edits |
| Exclude optional apps | `app/user_apps.exs` (`app/README.md`, "Scoping optional apps") |

Keep Goodbase's module names (`GoodBase`, `GoodBaseWeb`). Your product's name
comes from `:brand`, so renaming the modules would only make every upstream
change conflict.

If you need upstream behaviour that no config, behaviour or hook reaches, ask
for an extension point upstream instead of editing its apps.

## 7. Stay current and deploy

```bash
git fetch upstream
git rebase upstream/main
just check
```

Use `workie begin feat/my-change` for each branch: it gets its own databases
and dev server port (`app/README.md`, "Worktrees and their databases").

### Test with cloud agents before deploying

Cloud agents cannot reach `localhost`. In an Amp orb, `.amp/services.yaml`
starts Phoenix behind an HTTPS portal with `PHX_HOST` set to the public host:

```bash
amp orb services ensure
```

Open the printed portal URL, log in, and copy your account's MCP URL from
`/dashboard/accounts/<slug>/mcp` to test Claude, ChatGPT, Cursor, or Grok
against your running dev server.

### Deploy to Fly.io or Docker

The umbrella ships a `goodbase` release (`app/mix.exs`), `app/Dockerfile`,
release scripts (`app/rel/overlays/bin/{server,migrate}`), and a starter
`app/fly.toml`:

1. Replace `your-app-name` and `PHX_HOST` in `app/fly.toml`.
2. Create the app and database on Fly (`fly apps create`, then attach Postgres).
3. Set `SECRET_KEY_BASE` (and `GA_API_KEY_SECRET` if you keep `goodbase_analytics`):
   `fly secrets set SECRET_KEY_BASE="$(cd app && mix phx.gen.secret)" GA_API_KEY_SECRET="$(cd app && mix phx.gen.secret)"`.
   `app/fly.toml` starts with `MAILER_ADAPTER = "disabled"` so you can boot an
   HTTPS MCP app before configuring an email provider; switch it to `postmark`,
   `resend`, or `smtp` when ready.
4. Run `just deploy` (runs `fly deploy` from `app/`, which executes
   `/app/bin/migrate` before starting `/app/bin/server`).

