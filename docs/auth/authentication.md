# Authentication, roles, and permissions

## Authentication and login methods

`GoodBase.Auth` controls which login and registration flows are active. `GoodBase.Settings` backs each option through `GoodBase.Settings.Sources.Auth`, and superadmins can edit them at `/admin/settings` under Authentication:

| Setting key | Default | Env override | Purpose |
|---|---|---|---|
| `auth:magic_link_enabled` | `true` | `AUTH_MAGIC_LINK_ENABLED` | Email magic-link login and email-only registration. |
| `auth:password_enabled` | `true` | `AUTH_PASSWORD_ENABLED` | Password login, password settings, and forgot/reset password. |
| `auth:registration_enabled` | `true` | `AUTH_REGISTRATION_ENABLED` | Self-service `/users/register`, available only while magic link or password login is enabled. |
| `auth:require_email_confirmation` | `true` | `AUTH_REQUIRE_EMAIL_CONFIRMATION` | Require email confirmation before password login when registering in password-only mode. |

Cross-setting lockout protection in `GoodBase.Settings.Sources.Auth.validate/2` prevents disabling the last ready login method. It also prevents a passwordless superadmin from disabling email links when password login would become the only remaining method. `/admin/settings` saves a source's settings atomically through `GoodBase.Settings.put_many/2`, so operators can swap methods in one save, such as disabling email links while enabling password or SSO.

When running in password-only mode (`auth:magic_link_enabled` is `false` and `auth:password_enabled` is `true`):

* `/users/register` collects an email address, a password, and password confirmation. When `auth:require_email_confirmation` is `true`, new users receive a non-login confirmation link at `/users/confirm/:token` and can request a fresh link at `/users/confirm`. When `false`, Goodbase signs new users in right away and still sends an optional confirmation link.
* `/users/reset-password` and `/users/reset-password/:token` handle forgot-password and reset-password flows. The Password login panel links to them whenever password login is enabled.
* Account invitations through `Accounts.deliver_account_user_added_notification/4` include a 7-day password-setup link for newly invited passwordless users.

### Adding pluggable login methods in your app

A user app can add SSO, OAuth, or custom login methods such as Google, GitHub, OIDC, or passkeys by implementing `GoodBase.Auth.LoginMethod`:

```elixir
defmodule MyApp.Auth.Google do
  use GoodBase.Auth.LoginMethod

  @impl true
  def key, do: "google"

  @impl true
  def label, do: "Google"

  @impl true
  def login_path, do: "/auth/google"

  @impl true
  def icon, do: "hero-globe-alt"

  @impl true
  def ready? do
    not is_nil(Application.get_env(:my_app, :google_client_id))
  end
end
```

Register the module in `app/config/user_app.exs`:

```elixir
config :goodbase, GoodBase.Auth,
  methods: [MyApp.Auth.Google]
```

Each registered method gets a boolean setting (`auth:method_<key>_enabled`, defaulting to `default_enabled?/0`, which is `true`) in `/admin/settings`. It renders on `/users/log-in` when enabled and `ready?/0` returns `true`. For interactive methods that need custom markup, such as passkeys or email-domain SSO, return `{MyAppWeb.PasskeyComponent, :login_button}` from `component/0` instead of implementing `login_path/0`. The function component receives `current_scope`, `reauthenticating?`, and `email` assigns. Override `supports_sudo?/0` (default `true`) to return `false` if the method cannot refresh `authenticated_at` during sudo reauthentication. Optional upstream apps register methods under `config :goodbase, :extra_auth_methods`, keyed by app and removable with `key: false`.


## Roles and permissions

Each account has roles, and each role grants permissions. A user's permissions in an account are the union of the roles they hold there. Permissions are plain names such as `members:invite`. A user either holds a permission or does not, with no extra options.

Every account starts with three roles:

* **Owner.** Holds every permission in the catalog, including permissions you add later. Owner is locked, so nobody can edit or delete it, and only an owner can grant or revoke it. An account always keeps at least one owner.
* **Admin.** Manages users and roles.
* **Member.** Holds standard access.

Admins and owners create custom roles on the Roles page (`/dashboard/accounts/<slug>/roles`) and assign them from the Users page (`/dashboard/accounts/<slug>/users`). A person cannot create, edit, grant, or revoke a role that includes a permission they do not hold. Role changes take effect in open pages without a reload.

On the Users page, `members:lock` lets someone lock or unlock another user's access to the account if they could grant all of that user's roles. Only Owner holds this permission by default. You cannot lock yourself or an owner, and you cannot lock or unlock anyone while impersonating.

A locked user keeps their roles and can still sign in and use their other accounts. Their OAuth tokens for the JSON API cannot enter the locked account until an authorized member unlocks them. Locking ends the user's account impersonations and revokes their MCP OAuth credentials, so their MCP clients must reconnect after unlock. Service accounts keep working because they do not belong to a person.

### Adding permissions in your app

A feature module lists the permissions of one area of your product and implements `GoodBase.Authorization.Feature`. Every permission name starts with the feature's `key()` followed by a colon. `default_roles` is a list of `:admin` and `:member`. Goodbase grants the permission to those roles when creating a new account, and Owner always holds it.

```elixir
defmodule MyApp.Billing.Permissions do
  @behaviour GoodBase.Authorization.Feature

  alias GoodBase.Authorization.Permission

  @impl true
  def key, do: "billing"

  @impl true
  def name, do: "Billing"

  @impl true
  def permissions do
    [
      %Permission{
        name: "billing:view",
        description: "See invoices",
        default_roles: [:admin, :member]
      },
      %Permission{
        name: "billing:refund",
        description: "Refund payments",
        default_roles: []
      }
    ]
  end
end
```

List the module under `features:` in your config. This list holds only your own features. The upstream features (`Members`, `Roles`, `Mcp`, `Views`, `Account`, `ServiceAccounts`, `Plugins`, `Plugin`, `Hooks`, and `Files`) are always present, come first, and must not appear in `features:`, because listing any of them raises `ArgumentError`.

```elixir
config :goodbase, GoodBase.Authorization,
  features: [MyApp.Billing.Permissions]
```

An optional upstream app registers its features under `config :goodbase, :extra_permission_features` instead. Because that option is a keyword list keyed by app (analytics adds `analytics:`), your `features:` list never replaces optional-app features, and setting `key: false` removes one.

The Roles page renders each feature as a group of checkboxes, showing upstream features first, then optional-app features, and then your configured features in list order. When the `:goodbase` app starts, it validates the catalog and raises `ArgumentError` for a duplicate name, a name missing its feature's prefix, or an unknown default role. After startup, `can?/2` and the other authorization checks raise `ArgumentError` for any permission name outside the catalog.

### Gating a page and its controls

Guard a LiveView with the `{:require_permission, name}` mount hook. Run it after `:load_account_context`, which the account-scoped `live_session` already uses. Without the permission, Goodbase redirects the user to the account dashboard with an error flash.

```elixir
defmodule MyAppWeb.InvoicesLive do
  use MyAppWeb, :live_view

  alias GoodBase.Authorization

  on_mount {GoodBaseWeb.UserAuth, {:require_permission, "billing:view"}}

  # ...

  def render(assigns) do
    ~H"""
    <.button :if={Authorization.can?(@current_scope, "billing:refund")} phx-click="refund">
      Refund
    </.button>
    """
  end
end
```

`Authorization.can?(scope, name)` reads the permissions loaded into `current_scope`, so use it to decide what controls to render. It returns `false` for `nil` and for a scope without an account. If a role change removes the page's required permission while the page is open, Goodbase redirects the user back to the account dashboard.

To reload page data when roles change, export an optional `permissions_changed(socket)` callback from the LiveView. Goodbase calls it with the socket after reloading `current_scope` and expects the updated socket back.

### Guarding a write

A hidden button does not stop a forged event, and `current_scope` can go stale. Run protected writes through `Authorization.permission_transaction/3`. It locks the account row, checks the permission again from the database, and runs your function only if the user still holds it.

```elixir
def handle_event("refund", %{"id" => id}, socket) do
  result =
    Authorization.permission_transaction(
      socket.assigns.current_scope,
      "billing:refund",
      fn resolved ->
        MyApp.Billing.refund(resolved.account_user.account_id, id)
      end
    )

  case result do
    {:ok, _refund} -> {:noreply, put_flash(socket, :info, "Refunded.")}
    {:error, :unauthorized} -> {:noreply, put_flash(socket, :error, "You are not authorized to do that.")}
    {:error, _reason} -> {:noreply, put_flash(socket, :error, "Could not refund.")}
  end
end
```

The permission check proves only that the caller may run the action in this account. Your function must still scope database lookups to that account, as `refund/2` does with the account ID it receives, because a client-supplied ID alone could name a row in another account.

The callback receives the resolved map (`%{account_user: ..., owner?: ..., permissions: ...}`) and must return `{:ok, value}` or `{:error, reason}`. Returning `{:ok, value}` commits the transaction and returns `{:ok, value}`. Returning `{:error, reason}` rolls back the transaction and returns `{:error, reason}`. Every authorization failure returns `{:error, :unauthorized}`. Do not update the account row inside the callback. For a database check without a write, `Authorization.authorize/2` returns `{:ok, resolved}` or `{:error, :unauthorized}`.

### Giving a new permission to existing roles

A new permission reaches Owner right away because Owner holds the entire catalog. `default_roles` applies only to accounts created after the permission exists, so existing Admin and Member roles do not gain it. To add the permission to those existing roles, call `Authorization.grant_to_template_roles/2` from a data migration in your app. It takes the template key (`"admin"` or `"member"`) and the list of permission names, adds them to every account's role seeded from that template, and skips grants already held. You can run it more than once safely. It raises `ArgumentError` for `"owner"` and for any name outside the catalog, so the feature module must already be in your config.

```elixir
defmodule MyApp.Repo.Migrations.GrantBillingView do
  use Ecto.Migration

  def up do
    GoodBase.Authorization.grant_to_template_roles("member", ["billing:view"])
  end

  def down, do: :ok
end
```

Goodbase leaves custom roles that users created themselves unchanged.


## Impersonation

Impersonation lets a person act as another user in the browser to see and do what that user can. Goodbase supports two kinds:

* **In an account.** A member who holds `members:impersonate` (Admin and Owner by default) starts impersonation with "Impersonate" on the account's Users page. They can act only as members whose roles they could grant themselves, so only an Owner can act as an Owner. The impersonation applies only inside that account. Everywhere else, including their own settings, they remain themselves.
* **Across the installation.** A superadmin starts impersonation from `/admin/users` and acts as the target user everywhere, including their dashboard, every account they belong to, and their account switcher. Nobody can impersonate a superadmin.

Either kind requires a login within the last 10 minutes to start and lasts at most 60 minutes. It ends when the impersonator clicks the close button on the "Acting as" chip in the top bar, logs out, logs in as someone else, changes their password, or loses the right to impersonate that user. Only browser sessions can impersonate. OAuth clients and the CLI act as the person who signed in, and a service account's credentials act as the service account.

While impersonating, actions run as the target user, whose permissions govern every write and who owns everything created. Goodbase refuses actions that would outlive the impersonation as the target: managing service accounts and their credentials, changing the email or password, OAuth authorization and consent, starting another impersonation, and accessing `/admin`.

Goodbase stores each impersonation as a row in `impersonations`, linked to the session through its login token. Each row records who acted as whom, the kind, the account, the start and end times, and the end reason (`stopped`, `expired`, `revoked`, or `logged_out`).

### Recording what an impersonator did

`scope.user` holds the target user during impersonation, so your contexts act as the target with no code changes. When a record must identify the person at the keyboard, read `GoodBase.Accounts.Scope.real_user/1`, or inspect `scope.impersonator` for the full metadata:

```elixir
actor_id = GoodBase.Accounts.Scope.real_user(scope).id
```

Use `Scope.impersonating?/1` to refuse any action that would mint a credential or reach outside the impersonation.

Starting and ending an impersonation emit `[:goodbase, :impersonation, :start]` and `[:goodbase, :impersonation, :stop]` telemetry events with `impersonation_id`, `kind`, `account_id`, `impersonator_user_id`, `target_user_id`, and, on `:stop`, `reason`. When the audit log is enabled, Goodbase also records starts and ends there (see [Audit log](../core/platform-services.md#audit-log)). To handle these events yourself, attach a telemetry handler, or capture them in the debug log from your application's `start/2`:

```elixir
GoodBase.DebugLog.register(
  capture: [[:goodbase, :impersonation, :start], [:goodbase, :impersonation, :stop]]
)
```

