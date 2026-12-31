# Getting started

Build your product as a new umbrella app beside Goodbase's apps, and leave Goodbase's apps unmodified. Keep your code in `app/apps/<your_app>` and your configuration in `app/config/user_app.exs`, so `git rebase upstream/main` pulls in upstream fixes without merge conflicts.

The steps below create an app named `my_app` with one account page, one permission, and one table. Replace `my_app` and `MyApp` with your own names.

## 1. Make your copy

A GitHub fork of a public repository must remain public. For a private product, create a new repository and keep Goodbase as a second remote:

```bash
git clone https://github.com/agoodway/goodbase my-product && cd my-product
git remote rename origin upstream
git remote add origin git@github.com:you/my-product.git
git push -u origin main
```

For guided setup, ask your coding agent to run `gb-setup` in your product repository before running `just setup`. The skill checks PostgreSQL extension availability before setup and verifies PGMQ and PgFlow afterward. `pg_cron` is optional. Without it, PgFlow runs recurring jobs from your worker nodes.

The skill checks Git remotes, creates or reuses your app, and configures optional apps and branding. It writes an app-specific `AGENTS.md`, review rules in `REVIEW.md`, and an upstream update guide. You can also opt into a GitHub Actions check that flags edits to upstream Goodbase files.

Ask for `gb-setup review only` to add only the review rules. If guided setup already generated your app, skip the generator in step 2.

For manual setup, install the versions CI tests:

| Requirement | Version |
| --- | --- |
| Elixir | 1.19.4 |
| Erlang/OTP | 27.3.4 |
| PostgreSQL | 17 (15 is the oldest supported) |
| [`just`](https://just.systems) | 1.40 or newer |

[mise](https://mise.jdx.dev/getting-started.html) installs everything except PostgreSQL from the repository's `mise.toml`. Run this from the repository root. The first line activates mise in the current shell; add it to `~/.zshrc` to keep it, or use `bash` and `~/.bashrc`:

```bash
eval "$(mise activate zsh)"
mise trust && mise install
```

On a Mac, use mise for Elixir. Homebrew installs Elixir 1.20, and `just check` does not pass on it yet.

PostgreSQL must listen on `localhost:5432` and have a `postgres` superuser with the password `postgres`. On a Mac, Homebrew creates a superuser with your own name instead, so add `postgres` once:

```bash
brew install postgresql@17 && brew services start postgresql@17
"$(brew --prefix postgresql@17)/bin/psql" -d postgres -c "CREATE ROLE postgres WITH LOGIN SUPERUSER PASSWORD 'postgres'"
```

Then set up and start Goodbase from the repository root:

```bash
just setup
just up
```

Open [localhost:4000](http://localhost:4000) and log in with the seeded superadmin, `user@example.com` and `password1234password1234`, then go to `/dashboard`. This user owns two sample accounts. A user you register yourself has no account until someone adds them to one, so the dashboard sends them back to the home page.

Goodbase Runtime, the optional tool for inspecting a running development server, works only on Linux. Everything else in this guide works on both.

Choose a [standalone client template](clients/templates.md) if your product needs a separate frontend. For iOS, follow the [SwiftUI quick start](https://github.com/agoodway/goodbase-ios) on a Mac. After adding product API routes, run `just export-client-contract <dir>` here and `just spec-app <dir>` in your web or iOS checkout using the same absolute path.

## 2. Add your app

Generate a new umbrella app and its two config files, `app/config/user_app.exs` and `app/config/user_app.runtime.exs`, in one command from `app/`:

```bash
cd app && mix goodbase.gen.app my_app --mcp
```

The app starts with a home page, a `my_app:view` permission and an MCP server with one tool. Run the rest of the `mix` commands in this guide from `app/` too, starting with the app's first migration. It gives the permission to the accounts you already have:

```bash
mix ecto.migrate
```

If you have the Routines plugin installed and registered as an app generator, pass `--with-routines` to add its permissions and MCP tools. You can add individual MCP tools at any time, with or without a linked `ui://` MCP Apps view:

```bash
mix goodbase.gen.mcp_tool list_widgets --app my_app --permission my_app:view
```

Add the line it prints to `app/config/user_app.exs`. Until you do, the tool's own test passes but the MCP server does not offer the tool.

To generate a standalone browser view, follow the [MCP Apps quickstart](mcp/apps/README.md). Generated tools also work in text clients. [ChatGPT extensions](https://github.com/agoodway/goodbase-plugin-chatgpt/blob/main/docs/chatgpt/README.md) are optional.

If you prefer to create the app manually with `cd app/apps && mix new my_app --sup`, add `elixirc_paths`, `compilers`, `listeners`, and `aliases` to `apps/my_app/mix.exs` and replace `deps`:

```elixir
      elixirc_paths: elixirc_paths(Mix.env()),
      compilers: [:phoenix_live_view] ++ Mix.compilers(),
      listeners: [Phoenix.CodeReloader],
      aliases: aliases(),

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      {:goodbase, in_umbrella: true},
      {:goodbase_web, in_umbrella: true}
    ]
  end

  # Your tests need both Goodbase's tables and yours in the test database.
  defp aliases do
    [
      setup: ["deps.get", "ecto.migrate"],
      "ecto.migrate": ["goodbase.migrate"],
      test: ["ecto.create --quiet", "ecto.migrate --quiet", "test"]
    ]
  end
```

Then create `app/config/user_app.exs`:

```elixir
import Config

config :my_app, ecto_repos: [GoodBase.Repo]
```

And replace `test/test_helper.exs`:

```elixir
{:ok, _} = Application.ensure_all_started(:goodbase_web)
ExUnit.start()
GoodBase.FeatureTags.configure_exclusions()
Ecto.Adapters.SQL.Sandbox.mode(GoodBase.Repo, :manual)
```

The rest of this guide assumes the generated files. See `apps/goodbase_webhooks/mix.exs` for a complete umbrella app example. Add `import_deps: [:ecto, :ecto_sql, :phoenix, :goodbase]` to your app's `.formatter.exs` so `mix format` keeps Goodbase's macros such as `access` without parentheses.

## 3. Configure your app

The generator wrote two config files. Upstream never ships either one, so edit them freely:

- `app/config/user_app.exs` holds settings needed at build time, such as your router, permission modules and MCP server. `config/config.exs` imports it after the upstream defaults. Changing it can recompile the upstream apps.
- `app/config/user_app.runtime.exs` holds settings read when the app starts, such as your brand and menu. It loads last, so it wins over `user_app.exs`.

To rename the product, change the brand in `user_app.runtime.exs`:

```elixir
config :goodbase_web, :brand, name: "Widgetly", mark: "WD"
```

Emails keep the sender name "GoodBase" until you change it in the same file:

```elixir
config :goodbase, GoodBase.Mailer, from_name: "Widgetly"
```

Keyword lists deep-merge by key, so set only the keys you want to change.

Stop and restart `just up` after you change either file. A running server keeps the old settings.

`dev.exs`, `test.exs`, and `prod.exs` load after `user_app.exs`. For per-environment overrides that must win over upstream environment files, create `app/config/user_app.dev.exs`, `app/config/user_app.test.exs`, or `app/config/user_app.prod.exs`. `config/config.exs` imports each file right after the matching environment file. Read environment variables and production secrets in `app/config/user_app.runtime.exs`. `config/runtime.exs` evaluates it at the end, and both `mix release goodbase` and `app/Dockerfile` bundle it automatically.

## 4. Write the app

Generate your first feature from `app/`. This command adds a `requests` table owned by the account, a dashboard page to list, create, edit and delete requests, `requests:view` and `requests:manage` permissions, and tests, including one showing that another account cannot see a request:

```bash
mix goodbase.gen.resource Request title:string body:text due_on:date --app my_app --api --mcp
```

`--api` adds `/api/v1/requests` with its OpenAPI schemas, and `--mcp` adds `list_requests`, `get_request`, `create_request`, `update_request` and `delete_request` tools. Field types are `string`, `text`, `integer`, `float`, `decimal`, `boolean`, `date` and `utc_datetime`, and every field is required. Pass `--plural` when English rules get the plural wrong, such as `Person --plural people`.

The generator only creates files. Merge the routes and config it prints into your app. Put navigation, permissions and the API router in `config/user_app.runtime.exs`. Put the post-deploy migration and any MCP tools in `config/user_app.exs` so the build can find them. Then run `mix ecto.migrate` and `mix test apps/my_app/test`.

The schema migration grants the new permissions to existing Admin and Member roles. The coordinated deploy repeats the grant once after the old servers stop, covering accounts created during rollout. API and MCP lists return up to 50 records. Pass `next_cursor` as `cursor` to read the next page. Each create, update and delete records an [audit entry](core/platform-services.md#audit-log).

The rest of this section builds a second page by hand. Its paths are inside `app/apps/my_app`.

Define its permission in a new file, `lib/my_app/widgets_permissions.ex`. Leave the generated `permissions.ex` as it is: the home page and MCP tool need it, and each module's permission names must start with its own `key`:

```elixir
defmodule MyApp.WidgetsPermissions do
  @moduledoc "Permissions for widgets."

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

Add the module to the `features:` list in `app/config/user_app.exs`:

```elixir
config :goodbase, GoodBase.Authorization, features: [MyApp.Permissions, MyApp.WidgetsPermissions]
```

Create the page in `lib/my_app_web/live/widgets_live.ex`. The `on_mount` line keeps out members without the permission:

```elixir
defmodule MyAppWeb.WidgetsLive do
  @moduledoc "Lists an account's widgets."

  use GoodBaseWeb, :live_view

  on_mount {GoodBaseWeb.UserAuth, {:require_permission, "widgets:view"}}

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

Add its route to the `account_scope` block in `lib/my_app_web/router.ex`, beside the routes already there. `account_scope` mounts the page at `/dashboard/accounts/:account_slug/widgets` inside the dashboard layout, for members of that account only:

```elixir
live "/widgets", WidgetsLive, :index
```

Add the menu item to the `items:` list in `app/config/user_app.runtime.exs`, beside `my_app:`:

```elixir
widgets: [
  label: "Widgets",
  icon: "hero-cube",
  path: "/dashboard/accounts/:account_slug/widgets",
  permission: "widgets:view"
]
```

Create a migration. Without `--migrations-path`, the file lands in Goodbase's own app:

```bash
mix ecto.gen.migration create_widgets --migrations-path apps/my_app/priv/repo/migrations
```

Replace its `change` function with the two below. Goodbase uses UUID primary keys, so use `:binary_id` for your keys and foreign keys. `default_roles` covers only accounts created later, so the migration also [grants the permission to existing roles](auth/authentication.md#giving-a-new-permission-to-existing-roles):

```elixir
def up do
  create table(:widgets, primary_key: false) do
    add :id, :binary_id, primary_key: true
    add :account_id, references(:accounts, type: :binary_id, on_delete: :delete_all), null: false
    add :name, :string, null: false
    timestamps(type: :utc_datetime)
  end

  for role <- [:admin, :member] do
    :ok = GoodBase.Authorization.grant_to_template_roles(role, ["widgets:view"])
  end
end

def down do
  drop table(:widgets)
end
```

Run `mix format` to indent the pasted code, then `mix ecto.migrate`, both from `app/`. The root alias runs `goodbase.migrate`, which executes every active app's migrations in timestamp order.

## 5. Test it

Your tests use Goodbase's test cases and fixtures. The generated `test/test_helper.exs` already starts what they need. Add a test for the page in `test/my_app_web/live/widgets_live_test.exs`:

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

Run `mix format` from `app/` once more. Then run tests from the repository root with `just test`, and run the full quality gate with `just check`. Running one upstream app's tests from inside its own directory fails at boot once your configuration references your product modules, because that upstream app does not compile your app.

## 6. Everything else plugs in through config

| You want | Where to look |
| --- | --- |
| Admin pages | `admin_scope` in your router and `:admin_nav` in `app/AGENTS.md`, section "Admin section" |
| Your own account home page | `:dashboard_home` in `app/AGENTS.md`, section "Account-scoped routes" |
| Account menu and top bar items | `:user_menu` and `:dashboard_top_bar` in `app/AGENTS.md`, section "Brand and a user app's hooks" |
| JSON API routes | [Adding routes in your app](clients/json-api.md#adding-routes-in-your-app), then `just cli spec-app` and a command in `clients/cli/src/commands/app.rs` for superadmin routes |
| MCP tools | [Adding tools in your app](mcp/overview.md#adding-tools-in-your-app) |
| Background jobs and flows | `config :goodbase, GoodBase.PgFlow, jobs: [...], flows: [...]` and `GoodBase.PgFlow.start_worker/2` in [Background jobs (`GoodBase.PgFlow`) and seeds (`GoodBase.Seeds`)](core/umbrella.md#background-jobs-goodbasepgflow-and-seeds-goodbaseseeds) |
| Product seeds and post-migrate hooks | `apps/<my_app>/priv/repo/seeds.exs`, `config :goodbase, GoodBase.Seeds`, and `config :goodbase, GoodBase.Release, post_migrate: [...]` in [Background jobs (`GoodBase.PgFlow`) and seeds (`GoodBase.Seeds`)](core/umbrella.md#background-jobs-goodbasepgflow-and-seeds-goodbaseseeds) and [Deploying](mcp/overview.md#deploying) |
| Notifications and email templates | [Adding notifications in your app](features/notifications.md#adding-notifications-in-your-app) and [Adding templates in your app](core/platform-services.md#adding-templates-in-your-app) |
| Pluggable login methods for SSO, OAuth, or passkeys | [Authentication and login methods](auth/authentication.md#authentication-and-login-methods) |
| JavaScript hooks and CSS | `apps/goodbase_web/assets/js/user_app.js` and `apps/goodbase_web/assets/css/user_app.css`, which upstream ships with empty placeholders and never edits |
| Change data capture | [Select the opt-in `goodbase_cdc` app and configure capture](features/cdc/README.md) |
| Stripe payments and billing | [Select the opt-in `goodbase_payments` app and configure Stripe](features/payments.md) |
| Scope optional apps | `app/user_apps.exs`, documented in [Scoping optional apps](core/umbrella.md#scoping-optional-apps) |

Keep Goodbase's upstream module names, `GoodBase` and `GoodBaseWeb`. Your product's display name comes from `:brand`, so renaming upstream modules would create merge conflicts on every rebase.

If your product needs upstream behavior that no configuration key, `@behaviour`, or hook reaches, propose an upstream extension point instead of editing upstream apps.

## 7. Stay current and deploy

```bash
git fetch upstream
git rebase upstream/main
just check
```

Run `workie begin feat/my-change` for each feature branch so each worktree gets its own databases and dev server port. See [Worktrees and their databases](core/umbrella.md#worktrees-and-their-databases).

### Configure a coding agent

Run `just mcp --help` to configure Codex, Amp, Grok, Claude Code, or Antigravity CLI. Follow the [Runtime guide](runtime/README.md) for searchable logs and telemetry. For Tidewave, preview changes with `just mcp --codex --tidewave --dry-run` and remove `--dry-run` to write the config. Tidewave can execute Elixir and SQL with the development app's privileges, so use a disposable development database and review tool approvals.

Workie and Amp orb setup skip MCP configuration unless you set `GOODBASE_TIDEWAVE_CLIENTS`, for example `codex,amp`. See the [local MCP setup guide](runtime/mcp-setup.md) for port changes and existing settings.

### Test with cloud agents before deploying

Cloud agents cannot reach `localhost`. In an Amp orb, `.amp/services.yaml` starts Phoenix behind an HTTPS portal with `PHX_HOST` set to the public host:

```bash
amp orb services ensure
```

Open the printed portal URL, log in, and copy your account's MCP URL from `/dashboard/accounts/<slug>/mcp` to test Claude, Cursor, or Grok against your running dev server. To test ChatGPT, [allow its OAuth callbacks](https://github.com/agoodway/goodbase-plugin-chatgpt/blob/main/docs/chatgpt/oauth.md) before connecting.

### Deploy to Fly.io or Docker

The umbrella ships a `goodbase` release in `app/mix.exs`, `app/Dockerfile`, release overlay scripts in `app/rel/overlays/bin/{server,migrate,postdeploy,data-migrations,create-superadmin}`, and a starter `app/fly.toml`:

1. Replace `your-app-name` and `PHX_HOST` in `app/fly.toml`.
2. Create the app and database on Fly with `fly apps create`, then attach Postgres.
3. Set `SECRET_KEY_BASE`, plus `GA_API_KEY_SECRET` if you keep `goodbase_analytics`, and `GOODBASE_VAULT_KEY` if you enable a required Vault namespace such as webhooks:

   ```bash
   fly secrets set \
     SECRET_KEY_BASE="$(cd app && mix phx.gen.secret)" \
     GA_API_KEY_SECRET="$(cd app && mix phx.gen.secret)" \
     GOODBASE_VAULT_KEY="$(openssl rand -base64 32)"
   ```

   `app/fly.toml` starts with `MAILER_ADAPTER = "disabled"` so you can boot an HTTPS MCP app before configuring an email provider. Switch it to `postmark`, `resend`, or `smtp` when ready. Until then, visitors cannot sign up or log in with an email link, or reset a password.
4. For a direct Fly deploy, run `fly deploy` from `app/`. Fly runs `/app/bin/migrate` through `[deploy].release_command` before starting `/app/bin/server`. For signed rollouts that you can resume and roll back, use [coordinated deployment](operations/deployment.md) instead:

   - Create `app/user_deploy.exs` containing `[production: [provider: :fly]]` and commit it with your `app/fly.toml` changes.
   - Run `just deploy-init production` once, then run the `fly secrets set` command it prints.
   - Set `FLY_API_TOKEN`, run `fly auth docker`, then run `just deploy production`.
5. Create the first superadmin, then open the one-time link it prints. This works before you configure email:

   ```bash
   fly ssh console --app your-app-name -C "/app/bin/create-superadmin you@example.com"
   ```
