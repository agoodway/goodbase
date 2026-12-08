# Roles and Permissions Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Replace the `owner | admin | member` enum on account memberships with per-account roles built from a feature-organised permission catalog, with a converted Users page and a new Roles page.

**Architecture:** A new `GoodBase.Authorization` context in `apps/goodbase`, modelled on goodcases' `GC.Authorization` but written fresh. The catalog comes from feature modules listed in config. Roles, grants and assignments live in three tables. `GoodBase.Accounts.Scope` carries the resolved permissions for display checks; writes re-resolve inside a transaction that locks the account row.

**Tech Stack:** Elixir, Ecto, PostgreSQL, Phoenix 1.8 LiveView, Phoenix.PubSub, ExUnit, `Phoenix.LiveViewTest`.

**Spec:** `docs/superpowers/specs/2026-12-07-roles-permissions-design.md`. Read it first. The behaviour reference is goodcases: `/home/tbrewer/Work/goodway/goodcases/app/lib/goodcases/authorization.ex`, `authorization/role.ex`, `priv/repo/migrations/20261006120001_create_roles.exs`, and `lib/goodcases_web/live/role_live/index.ex`. Take behaviour from it, not code that mentions options, `applicable_types`, organization users, bots, impersonation or audit.

## Global Constraints

- All paths are under `app/`. Run commands from `app/`.
- `apps/goodbase` and `apps/goodbase_web` are upstream apps: nothing product-specific, and no dependency on a user app.
- No per-permission options. A permission is held or not.
- Every authorization failure is `{:error, :unauthorized}`. A permission name outside the catalog raises `ArgumentError`.
- Permission names and descriptions are exactly those in the spec's table.
- Seeded role names and descriptions: `"Owner"` / `"Full access to the account"`, `"Admin"` / `"Manages users and roles"`, `"Member"` / `"Standard access"`. Template keys: `"owner"`, `"admin"`, `"member"`.
- Follow `app/AGENTS.md`. Use `<.icon>`, `<.input>`, `<.link>` and the daisyUI theme tokens already used by `AccountUsersLive`.
- The Users page files were added on 2026-12-07 and may still be changing. Re-read each file before modifying it.
- Do not commit. Most of the tree is untracked and the owner commits.
- Finish with `mix precommit` passing.

## Review Focus

- **A member with no roles opens a gated page:** they land on the account dashboard with a flash, with no crash and no redirect loop. Pinned in Task 6.
- **A forged event names a role or member of another account, or a non-UUID id:** `{:error, :not_found}` and a flash, never a raise. Pinned in Tasks 4 and 6.
- **A stored grant names a permission no longer in the catalog** (a user app removed a feature): resolution ignores it, the role form does not show it, and saving the role still works. Pinned in Tasks 3 and 8.
- **Someone edits away their own access** (removes `roles:manage` from the only role they hold): the save succeeds and they are sent to the dashboard, not left on a page that errors. Pinned in Task 8.
- **The last Owner is removed by either route** (role change or member removal), including an owner acting on themselves: refused with `:last_owner`. Pinned in Tasks 4 and 6.

---

### Task 1: Permission catalog

**Files:**
- Create: `apps/goodbase/lib/goodbase/authorization/permission.ex`, `feature.ex`, `catalog.ex`, `features/members.ex`, `features/roles.ex` (all under `apps/goodbase/lib/goodbase/authorization/`)
- Create: `apps/goodbase/test/support/fixtures/authorization_fixtures.ex`
- Modify: `config/config.exs`, `config/test.exs`, `apps/goodbase/lib/goodbase/application.ex`
- Test: `apps/goodbase/test/goodbase/authorization/catalog_test.exs`

**Interfaces:**
- Produces: `%GoodBase.Authorization.Permission{name: String.t(), description: String.t(), default_roles: [:admin | :member]}` (`name` and `description` enforced, `default_roles` defaults to `[]`).
- Produces: behaviour `GoodBase.Authorization.Feature` with callbacks `key() :: String.t()`, `name() :: String.t()`, `permissions() :: [Permission.t()]`.
- Produces: `GoodBase.Authorization.Catalog` with
  - `features() :: [module()]` (from `Application.get_env(:goodbase, GoodBase.Authorization)[:features]`, read on each call, no cache)
  - `grouped() :: [{module(), [Permission.t()]}]` in config order
  - `names() :: MapSet.t(String.t())`
  - `template(:admin | :member) :: [String.t()]`
  - `fetch!(String.t()) :: String.t()` (returns the name; raises `ArgumentError` with message `unknown permission "<name>"`)
  - `validate!() :: :ok` (raises `ArgumentError`)
- Produces: `GoodBase.Authorization.Features.Members` (key `"members"`, name `"Members"`) and `Features.Roles` (key `"roles"`, name `"Roles"`), with the six permissions and defaults from the spec table.
- Produces (test only): `GoodBase.AuthorizationFixtures.BillingFeature` (key `"billing"`, name `"Billing"`) with `billing:view` "See invoices" (`[:admin, :member]`) and `billing:refund` "Refund payments" (`[]`). It stands in for a user app's feature and gives tests a permission Admin does not hold.

- [ ] **Step 1: Write the failing tests**

```elixir
defmodule GoodBase.Authorization.CatalogTest do
  use ExUnit.Case, async: false
  alias GoodBase.Authorization.{Catalog, Permission}
  alias GoodBase.Authorization.Features.{Members, Roles}
  alias GoodBase.AuthorizationFixtures.BillingFeature

  test "grouped/0 lists features in config order" do
    assert [{Members, _}, {Roles, _}, {BillingFeature, _}] = Catalog.grouped()
  end

  test "templates come from default_roles" do
    assert Enum.sort(Catalog.template(:member)) == ["billing:view", "members:view"]
    assert "roles:manage" in Catalog.template(:admin)
    refute "billing:refund" in Catalog.template(:admin)
  end

  test "fetch!/1 raises for a name outside the catalog" do
    assert Catalog.fetch!("roles:view") == "roles:view"
    assert_raise ArgumentError, ~s(unknown permission "roles:veiw"), fn -> Catalog.fetch!("roles:veiw") end
  end

  describe "validate!/0" do
    # with_features/2 swaps the :features config and restores it in on_exit.
    test "accepts the configured catalog", do: assert(Catalog.validate!() == :ok)
    test "rejects a duplicate name"            # two features declaring "x:a" under key "x"
    test "rejects a name without the feature's prefix"   # key "billing", name "refunds:make"
    test "rejects a module that is not a feature"        # String
    test "rejects an unknown default role"               # default_roles: [:owner]
  end
end
```

Write each `rejects` test with a module defined in the test file and `assert_raise ArgumentError`.

- [ ] **Step 2: Run to verify they fail**

Run: `mix test apps/goodbase/test/goodbase/authorization/catalog_test.exs`
Expected: FAIL, `GoodBase.Authorization.Catalog` is not available.

- [ ] **Step 3: Implement the modules and config**

`config/config.exs`:

```elixir
# The permission catalog: one module per feature, in display order. A user
# app restates this list with its own features appended (lists in config
# replace, they do not merge).
config :goodbase, GoodBase.Authorization,
  features: [GoodBase.Authorization.Features.Members, GoodBase.Authorization.Features.Roles]
```

`config/test.exs` restates it with `GoodBase.AuthorizationFixtures.BillingFeature` appended. `GoodBase.Application.start/2` calls `GoodBase.Authorization.Catalog.validate!()` before building its children.

- [ ] **Step 4: Run to verify they pass**

Run: `mix test apps/goodbase/test/goodbase/authorization/catalog_test.exs`
Expected: PASS.

---

### Task 2: Tables and schemas

**Files:**
- Create: `apps/goodbase/priv/repo/migrations/20261207220000_create_roles.exs`
- Create: `apps/goodbase/lib/goodbase/authorization/role.ex`, `role_permission.ex`, `account_user_role.ex`
- Modify: `apps/goodbase/lib/goodbase/accounts/account_user.ex` (associations only)
- Test: `apps/goodbase/test/goodbase/authorization/role_test.exs`

**Interfaces:**
- Produces tables `roles`, `role_permissions`, `account_user_roles` as in the spec's Tables section. Copy goodcases' `create_roles` migration, leaving out `role_permissions.options` and the `account_users.owner` column. Keep its index names (`roles_account_id_lower_name_index`, `roles_account_id_template_key_index`), the unique index on `account_users (id, account_id)`, and the composite foreign keys on `account_user_roles`. `account_users.role` is untouched in this task.
- Produces: `GoodBase.Authorization.Role` schema: `name`, `description`, `template_key`, `lock_version` (default 1), virtual `member_count`, `belongs_to :account`, `has_many :role_permissions` (`on_replace: :delete`), `has_many :account_user_roles`.
- Produces: `Role.changeset(role, attrs)`. Casts `name` and `description`. When `attrs` has a `permissions` key (string or atom), a list of names, it replaces the role's whole grant set (`role_permissions` must be loaded). Never casts `template_key` or `account_id`.
- Produces: `Role.owner?(Role.t()) :: boolean()` (true when `template_key == "owner"`), `Role.permission_names(Role.t()) :: [String.t()]`.
- Produces: `GoodBase.Authorization.RolePermission` (`permission`, `belongs_to :role`) and `GoodBase.Authorization.AccountUserRole` (`belongs_to :account`, `:account_user`, `:role`; `inserted_at` only).
- Produces: on `AccountUser`, `has_many :account_user_roles, AccountUserRole` and `many_to_many :roles, Role, join_through: AccountUserRole`.

- [ ] **Step 1: Write the failing tests**

```elixir
defmodule GoodBase.Authorization.RoleTest do
  use GoodBase.DataCase, async: true
  alias GoodBase.Authorization.Role
  import GoodBase.AccountsFixtures

  defp new_role(account), do: %Role{account_id: account.id, role_permissions: []}

  test "stores a trimmed name and its permissions" do
    account = account_fixture()
    changeset = Role.changeset(new_role(account), %{name: " Billing ", permissions: ["billing:view"]})
    assert {:ok, role} = Repo.insert(changeset)
    assert role.name == "Billing"
    assert Role.permission_names(role) == ["billing:view"]
  end

  test "replaces the grant set on update" do
    # insert with ["members:view", "roles:view"], update with ["roles:view", "roles:manage"]
    # assert Enum.sort(Role.permission_names(updated)) == ["roles:manage", "roles:view"]
  end

  test "rejects a permission outside the catalog" do
    changeset = Role.changeset(new_role(account_fixture()), %{name: "X", permissions: ["nope:nope"]})
    refute changeset.valid?
  end

  test "rejects a permissions value that is not a list" do
    assert "is invalid" in errors_on(Role.changeset(new_role(account_fixture()), %{name: "X", permissions: "all"})).role_permissions
  end

  test "requires a name of at most 60 characters without control characters"
  test "limits the description to 500 characters"

  test "names are unique per account, ignoring case" do
    # insert "Billing" then "billing" in the same account
    # assert "has already been taken" in errors_on(changeset).name
    # the same name in another account inserts
  end

  test "the database rejects assigning a role to a membership of another account" do
    # raw Repo.insert of %AccountUserRole{} with mismatched account → assert_raise Ecto.ConstraintError
  end
end
```

- [ ] **Step 2: Run to verify they fail**

Run: `mix test apps/goodbase/test/goodbase/authorization/role_test.exs`
Expected: FAIL, `GoodBase.Authorization.Role` is not available.

- [ ] **Step 3: Write the migration and the three schemas; add the associations to `AccountUser`**

Validation messages follow goodcases' `Role.changeset` (`"can't contain control characters"`, `"has already been taken"`, `"is not a known permission"` on the nested grant).

- [ ] **Step 4: Run to verify they pass**

Run: `mix test apps/goodbase/test/goodbase/authorization/role_test.exs`
Expected: PASS.

---

### Task 3: Seeding, resolving and display checks

**Files:**
- Create: `apps/goodbase/lib/goodbase/authorization.ex`
- Modify: `apps/goodbase/lib/goodbase/accounts.ex` (`create_account/1`, new `create_account_with_owner/2`), `apps/goodbase/lib/goodbase/accounts/scope.ex`, `apps/goodbase/test/support/fixtures/accounts_fixtures.ex`, `apps/goodbase/test/support/fixtures/authorization_fixtures.ex`
- Test: `apps/goodbase/test/goodbase/authorization_test.exs`, `apps/goodbase/test/goodbase/accounts_test.exs`

**Interfaces:**
- Consumes: `Catalog.template/1`, `Catalog.names/0`, `Catalog.fetch!/1`, `Role.changeset/2`, `Role.owner?/1`.
- Produces: `%Scope{user, account: Account.t() | nil, account_user: AccountUser.t() | nil, permissions: MapSet.t(String.t()), owner?: boolean()}` (defaults `nil`, `nil`, `MapSet.new()`, `false`). `Scope.for_user/1` and `superadmin?/1` are unchanged.
- Produces in `GoodBase.Authorization`:
  - `@type resolved :: %{account_user: AccountUser.t(), owner?: boolean(), permissions: MapSet.t(String.t())}`
  - `seed_roles(Account.t()) :: {:ok, [Role.t()]} | {:error, Ecto.Changeset.t()}`: Owner (no grants), Admin, Member, in that order
  - `template_role(account_id :: Ecto.UUID.t(), key :: String.t()) :: Role.t() | nil`
  - `assign_initial_roles(AccountUser.t(), [Role.t()]) :: :ok`: unguarded insert for seeds, fixtures and account creation
  - `resolve(User.t(), Account.t()) :: {:ok, resolved()} | {:error, :unauthorized}`: holding Owner gives `owner?: true` and `permissions: Catalog.names()`; otherwise the union of the roles' grants intersected with `Catalog.names()`
  - `load_scope(Scope.t(), Account.t()) :: {:ok, Scope.t()} | {:error, :unauthorized}`
  - `can?(Scope.t() | nil, String.t()) :: boolean()`: reads the scope only; calls `Catalog.fetch!/1` first
  - `authorize(Scope.t() | nil, String.t()) :: {:ok, resolved()} | {:error, :unauthorized}`: re-resolves from the database
  - `covers_role?(resolved() | Scope.t(), Role.t()) :: boolean()`: for Owner, true only when `owner?`; otherwise every grant of the role is held (`role_permissions` loaded)
- Produces in `GoodBase.Accounts`: `create_account/1` now inserts the account and seeds its roles in one transaction (same return shape). `create_account_with_owner(attrs :: map(), User.t()) :: {:ok, Account.t()} | {:error, Ecto.Changeset.t()}` also adds the user as a member holding Owner.
- Produces fixtures: `account_user_fixture(user, account, role \\ :member)` keeps its signature; it still passes the enum value (removed in Task 7) and now also assigns the template role with that key. In `GoodBase.AuthorizationFixtures`: `role_fixture(account, attrs \\ %{}) :: Role.t()` (default name unique, `permissions: []`), `account_scope_fixture(user, account) :: Scope.t()` (a loaded scope), `assign_role(account_user, role) :: :ok`.

- [ ] **Step 1: Write the failing tests**

```elixir
defmodule GoodBase.AuthorizationTest do
  use GoodBase.DataCase, async: true
  alias GoodBase.Authorization
  alias GoodBase.Authorization.Role
  import GoodBase.{AccountsFixtures, AuthorizationFixtures}

  describe "seeding" do
    test "a new account has Owner, Admin and Member from the templates" do
      account = account_fixture()
      owner = Authorization.template_role(account.id, "owner") |> Repo.preload(:role_permissions)
      admin = Authorization.template_role(account.id, "admin") |> Repo.preload(:role_permissions)
      member = Authorization.template_role(account.id, "member") |> Repo.preload(:role_permissions)
      assert {owner.name, owner.description} == {"Owner", "Full access to the account"}
      assert Role.permission_names(owner) == []
      assert Enum.sort(Role.permission_names(admin)) == Enum.sort(GoodBase.Authorization.Catalog.template(:admin))
      assert Enum.sort(Role.permission_names(member)) == ["billing:view", "members:view"]
    end

    test "create_account_with_owner/2 makes the user an owner" do
      user = user_fixture()
      assert {:ok, account} = GoodBase.Accounts.create_account_with_owner(%{name: "Acme"}, user)
      assert {:ok, %{owner?: true}} = Authorization.resolve(user, account)
    end
  end

  describe "resolve/2" do
    test "an owner holds the whole catalog, including what no template grants"
      # assert "billing:refund" in resolved.permissions
    test "permissions are the union of the member's roles"
      # member + role_fixture(permissions: ["billing:refund"]) → both sets present, owner?: false
    test "a member with no roles resolves to no permissions"
    test "a grant outside the catalog is ignored"
      # Repo.insert!(%RolePermission{role_id: role.id, permission: "gone:gone"}); refute "gone:gone" in permissions
    test "a user who is not a member is unauthorized"
  end

  describe "can?/2 and authorize/2" do
    test "can? reads the scope and is false for nil and for a scope without an account"
    test "can? raises for an unknown permission" do
      assert_raise ArgumentError, fn -> Authorization.can?(nil, "roles:veiw") end
    end
    test "authorize re-resolves: a scope built before a role was removed no longer authorizes"
      # build scope as admin, delete the AccountUserRole row, assert can?(scope, "roles:manage")
      # and assert {:error, :unauthorized} = Authorization.authorize(scope, "roles:manage")
  end

  describe "covers_role?/2" do
    test "an admin covers Member and Admin but not Owner or a role granting billing:refund"
    test "an owner covers every role"
  end
end
```

In `accounts_test.exs`, add: `create_account/1` with invalid attrs returns the changeset and creates no roles.

- [ ] **Step 2: Run to verify they fail**

Run: `mix test apps/goodbase/test/goodbase/authorization_test.exs`
Expected: FAIL, `GoodBase.Authorization` is not available.

- [ ] **Step 3: Implement the functions, the scope fields and the fixtures**

Resolve in two queries at most (membership, then role keys and grants), not one per role.

- [ ] **Step 4: Run to verify they pass, and that nothing else broke**

Run: `mix test apps/goodbase`
Expected: PASS.

---

### Task 4: Guarded writes: transactions, role management, role assignment

**Files:**
- Modify: `apps/goodbase/lib/goodbase/authorization.ex`
- Test: `apps/goodbase/test/goodbase/authorization_writes_test.exs`

**Interfaces:**
- Consumes: Task 3's `resolve/2`, `covers_role?/2`, `template_role/2`.
- Produces in `GoodBase.Authorization`:
  - `permission_transaction(Scope.t() | nil, String.t(), (resolved() -> {:ok, term()} | {:error, term()})) :: {:ok, term()} | {:error, term()}`: locks the account row `FOR SHARE`, re-resolves, checks the permission, runs the function
  - `change_permissions(scope, permission, fun)`: same shape, but locks the account row `FOR NO KEY UPDATE` first and, after commit, broadcasts `{:permissions_changed, account_id}`
  - `permissions_topic(account_id) :: String.t()` (`"account:<id>:permissions"`), `subscribe(account_id) :: :ok` (on `GoodBase.PubSub`)
  - `list_roles(Scope.t()) :: [Role.t()]`: the scope's account's roles with `role_permissions` loaded and `member_count` set, ordered Owner, Admin, Member, then the rest by name. Unguarded read; callers gate with `can?`.
  - `get_role(Scope.t(), id :: String.t()) :: {:ok, Role.t()} | {:error, :not_found}`
  - `change_role(Role.t(), attrs \\ %{}) :: Ecto.Changeset.t()`
  - `create_role(Scope.t(), attrs) :: {:ok, Role.t()} | {:error, Ecto.Changeset.t() | :unauthorized}`
  - `update_role(Scope.t(), id, attrs, opts \\ []) :: {:ok, Role.t()} | {:error, Ecto.Changeset.t() | :unauthorized | :not_found | :locked | :stale}`: `opts[:lock_version]` is the version the editor opened; a mismatch is `:stale`. Each update increments `lock_version`.
  - `delete_role(Scope.t(), id) :: {:ok, Role.t()} | {:error, :unauthorized | :not_found | :locked | :in_use}`
  - `set_member_roles(Scope.t(), account_user_id :: String.t(), role_ids :: [String.t()]) :: {:ok, AccountUser.t()} | {:error, :unauthorized | :not_found | :last_owner}`: returns the member with `:user` and `:roles` loaded
  - `guard_member_change(resolved(), target :: AccountUser.t()) :: :ok | {:error, :unauthorized}`: the caller covers every role the target holds (used again in Task 6)
  - `guard_last_owner(account_id, leaving_account_user_id) :: :ok | {:error, :last_owner}`: refused when that member is the only Owner holder (used again in Task 6)
  - `grant_to_template_roles(template_key :: String.t(), [String.t()]) :: :ok`: adds the grants to every account's role with that key, skipping ones already held; raises for a name outside the catalog or for `"owner"`

Rules (from the spec's "Resolving and checking" and "Roles"):
- `create_role`, `update_role` and `delete_role` need `roles:manage` and run in `change_permissions`. The caller must cover the role as it is and, for create and update, as it would become. Owner is `:locked` for update and delete. A role any member holds is `:in_use` for delete.
- `set_member_roles` needs `members:assign_roles`. The caller must cover every role added or removed. If the target holds Owner, the caller must be an owner. Removing Owner from the only holder is `:last_owner`. A role id of another account, or one that is not a UUID, is `:not_found`.

- [ ] **Step 1: Write the failing tests**

```elixir
defmodule GoodBase.AuthorizationWritesTest do
  use GoodBase.DataCase, async: true
  alias GoodBase.Authorization
  import GoodBase.{AccountsFixtures, AuthorizationFixtures}

  # setup: account; owner, admin, member users with matching template roles;
  # owner_scope, admin_scope, member_scope via account_scope_fixture/2.

  describe "permission_transaction/3" do
    test "runs the function with a fresh resolution when the permission is held"
    test "is unauthorized for a stale scope and does not run the function"
    test "rolls back when the function returns an error"
  end

  describe "change_permissions/3" do
    test "broadcasts {:permissions_changed, account_id} after a successful change" do
      # Authorization.subscribe(account.id); create_role(admin_scope, %{name: "X"})
      # assert_receive {:permissions_changed, ^account_id}
    end
    test "does not broadcast when the change fails"   # refute_receive
  end

  describe "roles" do
    test "list_roles/1 orders Owner, Admin, Member, then custom roles by name, with member counts"
    test "an admin creates a role with permissions they hold"
    test "an admin cannot create a role granting billing:refund" # {:error, :unauthorized}
    test "a member cannot create a role"
    test "an admin cannot edit a role that grants more than they hold"
      # owner creates a role with billing:refund; admin update_role → :unauthorized
    test "update_role increments lock_version and refuses a stale lock_version with :stale"
    test "Owner cannot be updated or deleted, even by an owner"       # {:error, :locked}
    test "Admin and Member can be renamed and keep their template_key"
    test "a role held by a member cannot be deleted"                   # {:error, :in_use}
    test "an unheld role is deleted"
    test "get_role/2 is :not_found for another account's role and for a non-UUID id"
  end

  describe "set_member_roles/3" do
    test "replaces the member's roles and returns them loaded"
    test "an admin cannot give or take Owner"
    test "an admin cannot change any role of a member who holds Owner"
    test "an admin cannot assign a role granting billing:refund"
    test "an owner can make another owner, then drop their own Owner"
    test "the only owner cannot drop their own Owner" # {:error, :last_owner}
    test "a role id from another account, or a non-UUID id, is :not_found"
    test "a member without members:assign_roles is unauthorized"
    test "a member may be left with no roles"
  end

  describe "guard_last_owner/2" do
    test "refuses the only Owner holder and allows one of two" # {:error, :last_owner} / :ok
  end

  describe "grant_to_template_roles/2" do
    test "adds the grant to every account's Member role once"
      # two accounts; call twice; each Member role holds billing:refund exactly once
    test "raises for an unknown permission and for the owner template"
  end
end
```

- [ ] **Step 2: Run to verify they fail**

Run: `mix test apps/goodbase/test/goodbase/authorization_writes_test.exs`
Expected: FAIL, `permission_transaction/3` is undefined.

- [ ] **Step 3: Implement**

Lock order is the account row first, in its own statement, then everything else (goodcases' moduledoc "Locking" section explains why). Broadcast only after the transaction has committed.

- [ ] **Step 4: Run to verify they pass**

Run: `mix test apps/goodbase/test/goodbase/authorization_writes_test.exs`
Expected: PASS.

---

### Task 5: Web: scope loading, page guard, live refresh

**Files:**
- Modify: `apps/goodbase_web/lib/goodbase_web/plugs/load_account.ex`, `apps/goodbase_web/lib/goodbase_web/user_auth.ex`
- Test: `apps/goodbase_web/test/goodbase_web/user_auth_permissions_test.exs`. No page uses `:require_permission` until Task 6, so this task tests what the dashboard can show; the guard and the `permissions_changed/1` callback are implemented here and pinned by Task 6's Users page tests.

**Interfaces:**
- Consumes: `Authorization.load_scope/2`, `can?/2`, `subscribe/1`.
- Produces: `LoadAccount` and `on_mount(:load_account_context, ...)` assign `current_scope` as the loaded scope (with `account`, `account_user`, `permissions`, `owner?`) and keep assigning `current_account`.
- Produces: `on_mount({:require_permission, name}, ...)`. A LiveView declares `on_mount {GoodBaseWeb.UserAuth, {:require_permission, "roles:view"}}`. Without the permission: flash error `"You are not authorized to view this page."` and redirect to `~p"/dashboard/accounts/#{slug}"`. It records the name in `socket.private[:required_permission]`.
- Produces: live refresh. When connected, `:load_account_context` subscribes to the account's permissions topic and attaches a `:handle_info` hook for `{:permissions_changed, account_id}` that:
  1. reloads the scope; if the user is no longer a member, flashes `"Unable to access this account."` and redirects to `~p"/dashboard"`;
  2. if a required permission is recorded and no longer held, redirects as `:require_permission` does;
  3. otherwise assigns the new `current_scope`, then, if the LiveView module exports `permissions_changed/1`, calls it with the socket and uses the socket it returns;
  4. halts, so LiveViews need no `handle_info` clause for the message.
- Produces: optional LiveView callback `permissions_changed(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()`, for pages that must reload data when roles change. Document it in the `UserAuth` moduledoc beside the other hooks.

- [ ] **Step 1: Write the failing tests**

```elixir
describe "account pages" do
  test "the dashboard gets a loaded scope"
    # GET the account dashboard as an admin: conn.assigns.current_scope.account.id == account.id,
    # "roles:manage" in conn.assigns.current_scope.permissions, conn.assigns.current_account.id == account.id
  test "a member with no roles can open the dashboard"   # live/2 succeeds; permissions empty
  test "a user outside the account is still sent to /dashboard"
end

describe "live refresh on the dashboard" do
  test "a role change leaves the page up" do
    # open DashboardLive as an admin; as the owner, Authorization.update_role(Admin, permissions: ["members:view"]);
    # render(view) still succeeds (the hook halts the message; DashboardLive has no handle_info)
  end
  test "losing the membership redirects to /dashboard" do
    # as the owner, Accounts... is not converted yet: delete the AccountUser row with Repo, then
    # Phoenix.PubSub.broadcast(GoodBase.PubSub, Authorization.permissions_topic(account.id), {:permissions_changed, account.id})
    # assert_redirect(view, ~p"/dashboard")
  end
end
```

- [ ] **Step 2: Run to verify they fail**

Run: `mix test apps/goodbase_web/test/goodbase_web/user_auth_permissions_test.exs`
Expected: FAIL, the scope has no account and the view crashes on the broadcast.

- [ ] **Step 3: Implement**

- [ ] **Step 4: Run to verify they pass, and the web suite still does**

Run: `mix test apps/goodbase_web`
Expected: PASS. The Users page still reads the enum; it is converted next.

---

### Task 6: Member functions and the Users page

**Files:**
- Modify: `apps/goodbase/lib/goodbase/accounts.ex`, `apps/goodbase/lib/goodbase/account_context.ex`, `apps/goodbase_web/lib/goodbase_web/live/account_users_live.ex`, `account_user_form_component.ex`, `shared/member_display_helpers.ex`, `apps/goodbase_web/lib/goodbase_web/components/account_switcher.ex`, `apps/goodbase_web/lib/goodbase_web/components/layouts.ex` (sidebar), `apps/goodbase_web/lib/goodbase_web/router.ex`
- Create: `apps/goodbase_web/lib/goodbase_web/live/account_user_roles_component.ex`
- Test: `apps/goodbase/test/goodbase/account_members_test.exs`, `apps/goodbase_web/test/goodbase_web/live/account_users_live_test.exs` (rewrite both for roles)

**Interfaces:**
- Consumes: Task 4's `change_permissions/3`, `set_member_roles/3`, `guard_member_change/2`, `guard_last_owner/2`, `list_roles/1`, `covers_role?/2`; Task 5's `{:require_permission, _}` and `permissions_changed/1`.
- Produces in `GoodBase.Accounts`:
  - `list_account_members(account_id)` now also preloads `:roles`, in two queries, each member's roles ordered as `list_roles/1` orders them
  - `invite_user_to_account(Scope.t(), email :: String.t(), role_ids :: [String.t()]) :: {:ok, AccountUser.t()} | {:error, Ecto.Changeset.t() | :unauthorized | :not_found}`: needs `members:invite`; a non-empty `role_ids` also needs `members:assign_roles` and each role covered by the caller
  - `delete_account_member(Scope.t(), account_user_id :: String.t()) :: :ok | {:error, :not_found | :self | :unauthorized | :last_owner}`: needs `members:remove`, the caller must cover the target's roles, and the last Owner holder cannot be removed
  - `list_user_accounts(User.t()) :: [Account.t()]` (no role in the result); `AccountContext.list_user_accounts/1` and `first_account/1` follow
  - Removed: `count_account_owners/1`, `parse_member_role/1`, `authorize_role_assignment/2`, `AccountUser.owner?/1`, `AccountUser.admin?/1`, `MemberDisplayHelpers.format_role/1`
- Produces routes in the `:account_scoped` live session: `live "/users/:id/roles", AccountUsersLive, :edit_roles`.
- Produces DOM ids (existing ones kept: `account-users-page`, `add-account-user`, `account-users`, `account-user-modal`, `account-user-form`): role badges `member-role-<role.id>` inside the row; `edit-roles-<member.id>`; `remove-<member.id>`; `account-user-roles-modal`; `account-user-roles-form` with checkboxes named `role_ids[]` and ids `role-<role.id>`; in the add form the same checkbox names inside `#account-user-form`; sidebar item `sidebar-account-users`.

Page rules (spec, "Users page"):
- `on_mount {GoodBaseWeb.UserAuth, {:require_permission, "members:view"}}`. The sidebar "Users" item shows only with `members:view`.
- Add User shows with `members:invite`; Remove with `members:remove` on rows other than your own whose roles you cover; Edit roles with `members:assign_roles` on rows you may change (a non-owner sees none on an Owner holder's row).
- Checklists list `list_roles/1`. A role the caller does not cover is rendered `disabled`. When adding, Member is ticked by default. Without `members:assign_roles` the add form has no checklist and submits no roles.
- `permissions_changed/1` reloads the member list.
- Flash copy: `"User added to account."`, `"User removed from account."`, `"Roles updated."`, `"You cannot remove yourself."`, `"An account must keep at least one owner."` (for `:last_owner`), `"You are not authorized to do that."` (for `:unauthorized`), `"User not found."` (for `:not_found`).

- [ ] **Step 1: Rewrite `account_members_test.exs` (failing)**

Each test builds scopes with `account_scope_fixture/2`.

```elixir
describe "list_account_members/1" do
  test "returns members with their users and roles loaded"
end

describe "invite_user_to_account/3" do
  test "an admin adds an existing user with the Member role"
  test "registers an unknown email"
  test "an admin cannot add someone as Owner"                      # {:error, :unauthorized}, no membership created
  test "an owner can add another owner"
  test "with members:invite but not members:assign_roles, adds a user with no roles and rejects role ids"
    # custom role with only members:view + members:invite
  test "a member cannot invite"
  test "an already-member email returns the membership changeset"   # :user_id error, constraint: :unique
  test "an invalid email returns the user changeset and stores nothing"
  test "a role id of another account is :not_found"
end

describe "delete_account_member/2" do
  test "an admin removes a member"
  test "an admin cannot remove an owner, even when another owner remains"   # :unauthorized
  test "an owner removes another owner"
  test "nobody removes themselves"                                          # :self
  test "the only owner cannot be removed by anyone"                         # by an admin → :unauthorized; by themselves → :self
  test "an id of another account's member, or a non-UUID, is :not_found"
  test "broadcasts permissions_changed"
end

describe "list_user_accounts/1" do
  test "returns the user's active accounts by name"
end
```

- [ ] **Step 2: Run to verify they fail**

Run: `mix test apps/goodbase/test/goodbase/account_members_test.exs`
Expected: FAIL (arity and return shapes).

- [ ] **Step 3: Implement the `Accounts` and `AccountContext` changes; update `AccountSwitcher` for the new `list_user_accounts/1` shape**

- [ ] **Step 4: Run to verify they pass**

Run: `mix test apps/goodbase/test/goodbase`
Expected: PASS.

- [ ] **Step 5: Rewrite `account_users_live_test.exs` (failing)**

Keep the existing describes and cases, restated in roles, and add:

```elixir
describe "as a member" do
  test "lists users with role badges and no controls"      # has_element?("#account-users", "Owner"); refute #add-account-user, [id^=edit-roles-], [id^=remove-]
  test "cannot open the add form or the roles form by URL" # redirected to the list with the unauthorized flash
  test "a forged delete or save_roles event changes nothing"
end

describe "as a user with no roles" do
  test "is sent to the dashboard with the unauthorized flash, and the dashboard renders"
  test "the sidebar has no Users item"                     # refute #sidebar-account-users on the dashboard
end

test "losing members:view while the page is open redirects to the dashboard"
  # member on the page; owner removes members:view from Member with Authorization.update_role
  # assert_redirect(view, ~p"/dashboard/accounts/#{slug}")

describe "as an admin" do
  test "adds a user with Member ticked by default"
  test "sees Owner disabled in the checklist and cannot forge it"   # #account-user-form input#role-<owner.id>[disabled]
  test "edits a member's roles" do
    # click #edit-roles-<id>; submit #account-user-roles-form with role_ids: [admin.id, custom.id]
    # assert has_element?(view, "#member-role-#{custom.id}"); flash "Roles updated."
  end
  test "has no Edit roles or Remove control on an owner's row"
  test "removes a member"
end

describe "as an owner" do
  test "makes another owner"
  test "the only owner cannot untick Owner on themselves"  # flash "An account must keep at least one owner."
end

test "the list updates when another session changes a member's roles"
  # two users; owner changes roles through Authorization.set_member_roles; the admin's open view shows the new badge
```

- [ ] **Step 6: Run to verify they fail**

Run: `mix test apps/goodbase_web/test/goodbase_web/live/account_users_live_test.exs`
Expected: FAIL.

- [ ] **Step 7: Convert the page, the add form and the sidebar; add `AccountUserRolesComponent`**

The page reads `@current_scope` for every check; drop the `current_account_user` assign and the per-event membership re-read (the context functions re-resolve).

- [ ] **Step 8: Run to verify they pass**

Run: `mix test apps/goodbase apps/goodbase_web`
Expected: PASS.

---

### Task 7: Convert existing data and drop the enum

**Files:**
- Create: `apps/goodbase/priv/repo/migrations/20261207220100_convert_account_user_roles.exs`
- Modify: `apps/goodbase/lib/goodbase/accounts/account_user.ex` (remove `role`, the `role` type and its doc), `apps/goodbase/test/support/fixtures/accounts_fixtures.ex`, `apps/goodbase/priv/repo/seeds.exs`
- Test: `apps/goodbase/test/goodbase/repo/convert_account_user_roles_test.exs`

**Interfaces:**
- Produces: migration module `GoodBase.Repo.Migrations.ConvertAccountUserRoles` with a public `conversion_sql() :: [String.t()]`. `up` executes each statement, then removes `account_users.role`. `down` adds `role` back (`:string`, not null, default `"member"`) and sets it from the highest template role held (owner, then admin, then member).
- Produces: `account_user_fixture(user, account, role \\ :member)` no longer passes an enum value; `role` is the template key to assign, or `nil` for a member with no roles.
- Produces seeds: the seeded user is created with `create_account_with_owner/2` for both Acme Corp and Globex Industries; the printed summary says owner of both.

The conversion statements, in order. They use literal names, not the live catalog:

```sql
-- 1. The three roles, for accounts that lack them.
INSERT INTO roles (id, account_id, name, description, template_key, lock_version, inserted_at, updated_at)
SELECT gen_random_uuid(), a.id, t.name, t.description, t.key, 1, now(), now()
FROM accounts a
CROSS JOIN (VALUES ('owner', 'Owner', 'Full access to the account'),
                   ('admin', 'Admin', 'Manages users and roles'),
                   ('member', 'Member', 'Standard access')) AS t(key, name, description)
WHERE NOT EXISTS (SELECT 1 FROM roles r WHERE r.account_id = a.id AND r.template_key = t.key);

-- 2. Grants for Admin and Member roles that have none.
INSERT INTO role_permissions (id, role_id, permission, inserted_at, updated_at)
SELECT gen_random_uuid(), r.id, p.name, now(), now()
FROM roles r
JOIN (VALUES ('admin', 'members:view'), ('admin', 'members:invite'), ('admin', 'members:remove'),
             ('admin', 'members:assign_roles'), ('admin', 'roles:view'), ('admin', 'roles:manage'),
             ('member', 'members:view')) AS p(key, name) ON p.key = r.template_key
WHERE NOT EXISTS (SELECT 1 FROM role_permissions rp WHERE rp.role_id = r.id);

-- 3. Each membership without roles gets the role matching its enum value.
INSERT INTO account_user_roles (id, account_id, account_user_id, role_id, inserted_at)
SELECT gen_random_uuid(), au.account_id, au.id, r.id, now()
FROM account_users au
JOIN roles r ON r.account_id = au.account_id AND r.template_key = au.role
WHERE NOT EXISTS (SELECT 1 FROM account_user_roles x WHERE x.account_user_id = au.id);

-- 4. Accounts with members but no owner: promote the oldest admin, else the oldest member.
INSERT INTO account_user_roles (id, account_id, account_user_id, role_id, inserted_at)
SELECT gen_random_uuid(), pick.account_id, pick.id, o.id, now()
FROM (SELECT DISTINCT ON (au.account_id) au.id, au.account_id
      FROM account_users au
      ORDER BY au.account_id, (au.role = 'admin') DESC, au.inserted_at, au.id) pick
JOIN roles o ON o.account_id = pick.account_id AND o.template_key = 'owner'
WHERE NOT EXISTS (SELECT 1 FROM account_user_roles x WHERE x.role_id = o.id);
```

- [ ] **Step 1: Write the failing test**

The test database has no `role` column once this migration has run, so the test adds it back inside its own transaction (PostgreSQL DDL rolls back with the sandbox). It must be `async: false`.

```elixir
defmodule GoodBase.Repo.ConvertAccountUserRolesTest do
  use GoodBase.DataCase, async: false
  import GoodBase.AccountsFixtures

  setup do
    [{migration, _}] = Code.require_file("20261207220100_convert_account_user_roles.exs", Application.app_dir(:goodbase, "priv/repo/migrations"))
    Repo.query!("ALTER TABLE account_users ADD COLUMN role varchar NOT NULL DEFAULT 'member'")
    %{migration: migration}
  end

  # legacy_account/1 inserts an account with Repo.insert_all (no roles) and
  # memberships with a given enum value and inserted_at, no account_user_roles.
  # convert/1 runs each of migration.conversion_sql() with Repo.query!.

  test "creates the three roles with the six admin grants and one member grant"
  test "gives each membership the role matching its enum value"
  test "promotes the oldest admin of an account with no owner, keeping their Admin role"
  test "promotes the oldest member when there is no admin"
  test "leaves an account with no members without an owner"
  test "leaves an account that already has roles and assignments unchanged"  # account_fixture + account_user_fixture, then convert; row counts equal
  test "running it twice changes nothing more"
end
```

- [ ] **Step 2: Run to verify it fails**

Run: `mix test apps/goodbase/test/goodbase/repo/convert_account_user_roles_test.exs`
Expected: FAIL, the migration file does not exist.

- [ ] **Step 3: Write the migration; remove `role` from `AccountUser` and the fixture; update the seeds**

- [ ] **Step 4: Migrate and run everything**

Run: `mix ecto.migrate && MIX_ENV=test mix ecto.migrate && mix test`
Expected: PASS, and `grep -rn "au.role\|role: :owner\|AccountUser.role" apps` finds nothing.

- [ ] **Step 5: Check the conversion on a seeded development database**

Run: `mix ecto.rollback --step 1 && mix ecto.migrate && mix run priv/repo/seeds.exs`
Expected: the rollback and migrate both succeed, and the seeded user still opens both accounts as an owner.

---

### Task 8: Roles page

**Files:**
- Create: `apps/goodbase_web/lib/goodbase_web/live/account_roles_live.ex`, `account_role_form_component.ex`
- Modify: `apps/goodbase_web/lib/goodbase_web/router.ex`, `apps/goodbase_web/lib/goodbase_web/components/layouts.ex` (sidebar)
- Test: `apps/goodbase_web/test/goodbase_web/live/account_roles_live_test.exs`

**Interfaces:**
- Consumes: `Authorization.list_roles/1`, `get_role/2`, `change_role/2`, `create_role/2`, `update_role/4`, `delete_role/2`, `covers_role?/2`, `can?/2`; `Catalog.grouped/0`; `Role.owner?/1`.
- Produces routes in `:account_scoped`: `live "/roles", AccountRolesLive, :index`, `live "/roles/new", AccountRolesLive, :new`, `live "/roles/:id/edit", AccountRolesLive, :edit`.
- Produces DOM ids: `account-roles-page`, `new-account-role`, `account-roles` (table), rows `roles-<role.id>`, `edit-role-<role.id>`, `delete-role-<role.id>`, `role-locked-<role.id>` (the lock marker on Owner), `account-role-modal`, `account-role-form` (fields `role[name]`, `role[description]`, `role[permissions][]`, hidden `role[lock_version]`), feature groups `permissions-<feature key>`, checkboxes `permission-<name with ":" replaced by "-">`, sidebar item `sidebar-account-roles` (`active_nav: :account_roles`, icon `hero-shield-check`, in the same group as Users).

Page rules (spec, "Roles page"):
- `on_mount {GoodBaseWeb.UserAuth, {:require_permission, "roles:view"}}`. New, Edit and Delete need `roles:manage`; opening `/roles/new` or `/roles/:id/edit` without it patches back to the list with `"You are not authorized to do that."`.
- Columns: Name, Description, Users (`member_count`), Permissions (the count of grants in the catalog; `"All"` for Owner). Owner has the lock marker and no Edit or Delete. Edit and Delete show only for roles the viewer covers.
- The form groups checkboxes by `Catalog.grouped/0`, heading each group with the feature's `name/0` and labelling each box with the permission's description. A permission the editor does not hold is `disabled`. A stored grant outside the catalog is not shown and is dropped on save.
- Flash copy: `"Role created."`, `"Role updated."`, `"Role deleted."`, `"This role changed while you were editing. Reopen it and try again."` (`:stale`), `"This role is still assigned to users."` (`:in_use`), `"The Owner role cannot be changed."` (`:locked`), `"Role not found."`, `"You are not authorized to do that."`.
- `permissions_changed/1` reloads the list.

- [ ] **Step 1: Write the failing tests**

```elixir
describe "as an admin" do
  test "lists Owner locked with All, then Admin and Member with counts" do
    # has_element?(view, "#role-locked-#{owner.id}"); refute has_element?(view, "#edit-role-#{owner.id}")
    # has_element?(view, "#roles-#{owner.id}", "All")
  end
  test "the form groups permissions under Members, Roles and Billing"
    # has_element?(view, "#permissions-members", "Add users to the account")
  test "billing:refund is disabled because the admin does not hold it"   # input#permission-billing-refund[disabled]
  test "creates a role"                    # submit name "Billing", permissions ["billing:view"]; flash; row shows 1
  test "shows validation errors for a blank and a duplicate name"
  test "edits Member, and the change is stored"
  test "a forged save granting billing:refund is refused"                 # unauthorized flash; role unchanged
  test "a stale form is refused" do
    # open edit; update the role elsewhere with Authorization.update_role; submit; assert the :stale flash
  end
  test "cannot delete a role that is assigned"                            # :in_use flash
  test "deletes an unassigned role"
  test "a forged edit or delete of Owner is refused"                      # :locked flash
  test "an edit URL for another account's role shows Role not found"
  test "a role with a grant outside the catalog opens and saves, dropping the grant"
  test "removing roles:manage from their own only role sends them to the dashboard"
    # admin removes roles:view and roles:manage from Admin; assert_redirect(view, ~p"/dashboard/accounts/#{slug}")
end

describe "as a member" do
  test "is sent to the dashboard"
  test "the sidebar has no Roles item"
end

describe "as an owner" do
  test "can tick every permission, including billing:refund"
end

test "the list updates when another session creates a role"
```

- [ ] **Step 2: Run to verify they fail**

Run: `mix test apps/goodbase_web/test/goodbase_web/live/account_roles_live_test.exs`
Expected: FAIL, no route.

- [ ] **Step 3: Implement the page, the form component, the routes and the sidebar item**

Follow `AccountUsersLive` for layout, the modal and the table. For behaviour, compare with goodcases' `RoleLive.Index`.

- [ ] **Step 4: Run to verify they pass**

Run: `mix test apps/goodbase_web`
Expected: PASS.

---

### Task 9: Docs, verification notes and final checks

**Files:**
- Modify: `README.md` (in `app/`): add a `## Roles and permissions` section before `## Learn more`
- Modify: `../.claude/skills/verify-goodbase/features/account-users.md`, `../.claude/skills/verify-goodbase/features/README.md`
- Create: `../.claude/skills/verify-goodbase/features/account-roles.md`

- [ ] **Step 1: Write the README section**

It covers, for a user-app developer, in this order: what Owner, Admin and Member are and that Owner is locked; a feature module example (`MyApp.Billing.Permissions`) and the config line that lists it; gating a LiveView with `{:require_permission, "billing:view"}` and a control with `Authorization.can?/2`; guarding a write with `Authorization.permission_transaction/3`; `grant_to_template_roles/2` in a data migration, with the note that new permissions reach Owner automatically but not existing Admin and Member roles.

- [ ] **Step 2: Update the verify-goodbase feature notes**

Rewrite `account-users.md` for role badges, the roles checklist and Edit roles. Write `account-roles.md` in the same format, covering list, create, edit, delete and the locked Owner row. Add it to `features/README.md`.

- [ ] **Step 3: Run the full checks**

Run: `mix precommit`
Expected: PASS with no warnings.

- [ ] **Step 4: Verify in the running app**

Use the `verify-goodbase` skill to drive both pages as the seeded owner: create a role, assign it to a second user, confirm the second user's page changes without a reload, and confirm Owner cannot be edited. Save the evidence where the skill says.
