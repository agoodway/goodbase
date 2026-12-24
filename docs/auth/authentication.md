# Authentication, roles, and permissions

## Authentication and login methods

`GoodBase.Auth` controls which login and registration flows are active. Each
option is backed by `GoodBase.Settings` (`GoodBase.Settings.Sources.Auth`,
editable by superadmins at `/admin/settings` under **Authentication**):

| Setting key | Default | Env override | Purpose |
|---|---|---|---|
| `auth:magic_link_enabled` | `true` | `AUTH_MAGIC_LINK_ENABLED` | Email magic-link login and email-only registration. |
| `auth:password_enabled` | `true` | `AUTH_PASSWORD_ENABLED` | Password login, password settings, and forgot/reset password. |
| `auth:registration_enabled` | `true` | `AUTH_REGISTRATION_ENABLED` | Self-service `/users/register` (only available while magic link or password is enabled). |
| `auth:require_email_confirmation` | `true` | `AUTH_REQUIRE_EMAIL_CONFIRMATION` | Require email confirmation before password login when registering in password-only mode. |

Cross-setting lockout protection in `GoodBase.Settings.Sources.Auth.validate/2`
prevents disabling the last ready login method and prevents a passwordless
superadmin from disabling email links when password would become the only
remaining login method. `/admin/settings` saves a source's settings atomically
via `GoodBase.Settings.put_many/2`, so operators can swap methods in one save
(for example, disabling email links while enabling password or SSO).

When running in password-only mode (`auth:magic_link_enabled` is `false` and
`auth:password_enabled` is `true`):

* `/users/register` collects email, password, and password confirmation. When
  `auth:require_email_confirmation` is `true`, new users receive a non-login
  confirmation link (`/users/confirm/:token`) and can request a fresh link at
  `/users/confirm`. When `false`, new users are signed in immediately and still
  receive an optional confirmation link.
* `/users/reset-password` and `/users/reset-password/:token` handle forgot and
  reset password flows (linked from the Password login panel whenever password
  login is enabled).
* Account invitations (`Accounts.deliver_account_user_added_notification/4`)
  automatically include a 7-day password-setup link for newly invited
  passwordless users.

### Adding pluggable login methods in your app

A user app can add SSO, OAuth, or custom login methods (such as Google, GitHub,
OIDC, or passkeys) by implementing `GoodBase.Auth.LoginMethod`:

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

Register the module in `config/user_app.exs`:

```elixir
config :goodbase, GoodBase.Auth,
  methods: [MyApp.Auth.Google]
```

Each registered method automatically gets a boolean setting
(`auth:method_<key>_enabled`, defaulting to `default_enabled?/0` which is
`true`) in `/admin/settings` and renders on `/users/log-in` when enabled and
`ready?/0` returns `true`. For interactive methods that need custom markup
(such as passkeys or email-domain SSO), return
`{MyAppWeb.PasskeyComponent, :login_button}` from `component/0` instead of a
`login_path/0`; the function component receives `current_scope`,
`reauthenticating?`, and `email` assigns. Override `supports_sudo?/0` (default
`true`) to return `false` if the method cannot refresh `authenticated_at`
during sudo reauthentication. Optional upstream apps register methods under
`config :goodbase, :extra_auth_methods` (keyed by app, removable with
`key: false`).


## Roles and permissions

Each account has roles, and a role grants permissions. A user's permissions in
an account are the union of the roles they hold there. Permissions are plain
names such as `members:invite`; a permission is held or not and has no options.

Every account starts with three roles:

* **Owner** holds every permission in the catalog, including permissions you
  add later. It is locked: it cannot be edited or deleted, and only an owner
  can give it to someone or take it away. An account always keeps at least one
  owner.
* **Admin** manages users and roles.
* **Member** has standard access.

Admins and owners create more roles on the Roles page
(`/dashboard/accounts/<slug>/roles`) and assign them from the Users page
(`/dashboard/accounts/<slug>/users`). A person may not create, edit, give or
take away a role that grants a permission they do not hold. Role changes show
up in open pages without a reload.

On the Users page, `members:lock` lets someone lock or unlock another user's
access to the account if they could give out all of that user's roles. Only
Owner has this permission by default. You cannot lock yourself or an owner,
and you cannot lock or unlock anyone while impersonating.

A locked user keeps their roles and can still sign in and use their other
accounts. Their OAuth tokens for the JSON API cannot enter this account until
unlock. Locking ends their account impersonations and revokes their MCP OAuth
credentials, so their MCP clients must reconnect after unlock. Service accounts
keep working, because they do not belong to a person.

### Adding permissions in your app

A feature module lists the permissions of one area of your product. It
implements `GoodBase.Authorization.Feature`. Every permission name starts with
the feature's `key()` and a colon. `default_roles` is a list of `:admin` and
`:member`; the permission is given to those roles when an account is created.
Owner always holds it.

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

List the module under `features:` in your config. The list holds only your
own features: the upstream Members and Roles features are always present, come
first, and must not be listed (doing so raises `ArgumentError`).

    config :goodbase, GoodBase.Authorization,
      features: [MyApp.Billing.Permissions]

An optional upstream app registers its features under
`config :goodbase, :extra_permission_features` instead, a keyword list keyed
by app (analytics adds `analytics:`), so your `features:` list never replaces
them; `key: false` removes one.

The Roles page shows each feature as a group of checkboxes: the upstream
features first, then yours in the order of this list. When the `:goodbase` app
starts, the catalog is checked, and a duplicate name, a name without its feature's prefix or an unknown default role
raises `ArgumentError`. After that, `can?/2` and the other checks raise
`ArgumentError` for a name that is not in the catalog.

### Gating a page and its controls

Put the permission on the LiveView with the `{:require_permission, name}`
hook. It runs after `:load_account_context`, which the account-scoped
`live_session` already uses. A user without the permission is sent to the
account dashboard with an error flash.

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

`Authorization.can?(scope, name)` reads the permissions loaded into
`current_scope`, so use it to decide what to show. It is false for `nil` and
for a scope without an account. If a role change removes the page's required
permission while it is open, the page redirects back to the account dashboard.

To reload data when roles change, export `permissions_changed(socket)` from the
LiveView. It receives the socket after `current_scope` was reloaded and
returns the socket. It is optional.

### Guarding a write

A hidden button does not stop a forged event, and `current_scope` can be out of
date. Run the write through `Authorization.permission_transaction/3`. It locks
the account row, checks the permission again from the database, and runs your
function only if the user still holds it.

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

The permission check says the caller may do the action in this account; the
function must still look the row up within that account, as `refund/2` does
with the account id it is given. A client-supplied id alone could name another
account's row.

The function receives the resolved result (`%{account_user: ..., owner?: ...,
permissions: ...}`) and must return `{:ok, value}` or `{:error, reason}`. On
`{:ok, value}` the transaction commits and returns `{:ok, value}`; on
`{:error, reason}` it rolls back and returns `{:error, reason}`. Every
authorization failure is `{:error, :unauthorized}`. Do not update the account
row inside the function. For a check with no write, `Authorization.authorize/2`
returns `{:ok, resolved}` or `{:error, :unauthorized}`.

### Giving a new permission to existing roles

A new permission reaches Owner at once, because Owner holds the whole catalog.
`default_roles` only applies to accounts created after the permission exists,
so existing Admin and Member roles do not get it. To grant it to them, call
`Authorization.grant_to_template_roles/2` from a data migration in your app.
It takes the template key (`"admin"` or `"member"`) and the permission names,
adds them to every account's role seeded from that template, and skips grants
already held. Run it again safely. It raises `ArgumentError` for `"owner"` and
for a name that is not in the catalog, so the feature module must already be
in the config.

    defmodule MyApp.Repo.Migrations.GrantBillingView do
      use Ecto.Migration

      def up do
        GoodBase.Authorization.grant_to_template_roles("member", ["billing:view"])
      end

      def down, do: :ok
    end

Roles that users created themselves are left alone.


## Impersonation

Impersonation lets a person act as another user in the browser, to see and
do exactly what that user can. It comes in two kinds:

* **In an account.** A member who holds `members:impersonate` (Admin and
  Owner by default) starts it with "Impersonate" on the account's Users page.
  They can act only as members whose every role they could give out
  themselves, so only an Owner acts as an Owner, and they act as the target
  only inside that account. Elsewhere, including their own settings, they
  are themselves.
* **Across the installation.** A superadmin starts it from `/admin/users`
  and acts as the user everywhere: their dashboard, every account they
  belong to and their account switcher. Superadmins can't be impersonated.

Either kind needs a login within the last 10 minutes to start, lasts at most
60 minutes, and ends when the person stops it with the ✕ on the "acting as"
chip in the top bar, logs out, logs in as someone else, changes their password, or loses the
right to impersonate that user. Only browser sessions impersonate. OAuth
clients and the CLI act as the person who signed in, and a service account's
credentials act as the service account.

While impersonating, everything the target does is done as the target: their
permissions decide every write, and what they create is theirs. A few things
are refused, because they would outlive the impersonation as the target:
managing service accounts and their credentials, changing the email or password, OAuth consent for an MCP
client, starting another impersonation, and `/admin`.

Each impersonation is a row in `impersonations`, which the session finds
through its login token: who acted as whom, the kind, the account, when it
started and ended, and why (`stopped`, `expired`, `revoked` or `logged_out`).

### Recording what an impersonator did

`scope.user` is the target while impersonating, so your contexts act as the
target with no change. Where a record must name the person at the keyboard,
read `GoodBase.Accounts.Scope.real_user/1`, or `scope.impersonator` for the
whole picture:

    actor_id = GoodBase.Accounts.Scope.real_user(scope).id

Refuse an action that would mint a credential or reach outside the
impersonation with `Scope.impersonating?/1`.

Starting and ending emit `[:goodbase, :impersonation, :start]` and
`[:goodbase, :impersonation, :stop]` telemetry, with `impersonation_id`,
`kind`, `account_id`, `impersonator_user_id`, `target_user_id` and, on
`:stop`, the `reason`. With the audit log on, starts and ends are also
recorded there (see "Audit log"). To act on them yourself, attach a handler,
or store them in the debug log from your application's `start/2`:

    GoodBase.DebugLog.register(
      capture: [[:goodbase, :impersonation, :start], [:goodbase, :impersonation, :stop]]
    )

