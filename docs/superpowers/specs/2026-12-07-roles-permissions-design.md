# Roles and permissions design

## Intent

Goodbase memberships carry an `owner | admin | member` enum (`account_users.role`). The Users page checks it with `AccountUser.owner?/1` and `admin?/1`; nothing else does. Products built on goodbase need finer control: their own permissions, and roles an account can tune.

Goodcases already has this in `GC.Authorization` (`/home/tbrewer/Work/goodway/goodcases/app/lib/goodcases/authorization.ex` and `authorization/`). Bring the generic core of it into goodbase: a permission catalog, per-account roles, permission checks, and the screens to manage them. Owner, Admin and Member become real roles created with every account.

## Goals

- A permission catalog assembled from feature modules. A user app adds features without editing an upstream app.
- Every account has Owner, Admin and Member roles, created with the account.
- A member holds several roles; their permissions are the union.
- Owner is locked: it holds the whole catalog, cannot be edited or deleted, and every account keeps at least one holder.
- Check functions for display (`can?`) and for writes (re-resolved inside the transaction).
- The existing Users page is converted from the enum to roles and permissions.
- A new Roles page: list, create, edit and delete roles, with permissions grouped by feature.
- The enum column is removed, with existing memberships converted.

## Non-goals

- Per-permission options (goodcases' `PermissionOptions`). A permission is held or not.
- Organization users, participants, assistants, impersonation, API keys, audit logging.
- Invitation flow changes beyond role selection (the form still adds a user by email).
- Account permissions for superadmins. A superadmin who is not a member of an account still cannot open it.
- A shared library used by both goodcases and goodbase.

## Anti-goals

- An account that can lock itself out of role management.
- A user app having to edit `apps/goodbase` or `apps/goodbase_web` to add a permission or gate a page.
- A mistyped permission name that silently denies.
- Goodcases domain concepts (`applicable_types`, practices, bots) left in the code as unused seams.

## Constraints

- `apps/goodbase` and `apps/goodbase_web` are upstream apps: generic, extended through config, behaviours and hooks, never depending on a user app.
- The catalog must be readable where the user app's application is not started (migrations, release tasks, seeds).
- The Users page (`GoodBaseWeb.AccountUsersLive`, `AccountUserFormComponent`, the member functions in `GoodBase.Accounts`) was added on 2026-12-07 and uses the enum. This design builds on it as it stands that day.
- Follow `app/AGENTS.md` and the existing dashboard layout and components.

## Approaches

1. **Write a small engine in goodbase, modelled on goodcases (picked).** New `GoodBase.Authorization` with goodcases' table shapes and function names. The generic parts (role changeset rules, account-row locking order, escalation check, change broadcast) are lifted nearly verbatim; the domain parts are never brought in. A few hundred lines, nothing dead, recognisable to a goodcases developer. Tests are written here.
2. **Copy the goodcases modules and delete the domain.** Starts from running code, but the domain is threaded through nearly every function (scope shape, `applicable_types`, options merging, `ScopedQuery`), so most of the work is deletion with a real risk of half-removed seams in an upstream app. Rejected.
3. **Extract a shared library both apps depend on.** Requires refactoring goodcases first; a different, larger project. Rejected.

## Design

### Catalog

- `GoodBase.Authorization.Feature` is a behaviour: `key/0` (e.g. `"members"`), `name/0` (shown as the group heading), `permissions/0`.
- A permission has a `name`, a `description` and `default_roles`, a subset of `[:admin, :member]`. Its name must start with `"<feature key>:"`.
- The catalog is the upstream features in code (Members, then Roles) followed by the additional features listed in config, in order:

  ```elixir
  config :goodbase, GoodBase.Authorization, features: [MyApp.Billing.Permissions]
  ```

  The configured list holds only a user app's own features and defaults to `[]`; listing an upstream feature raises `ArgumentError` at validation. (Changed after the final review: restating the list would drop features added upstream later.)
- The catalog is validated when `:goodbase` starts and raises on a duplicate name, a name without its feature's prefix, a module that is not a feature, or an unknown default role.
- `can?`, `authorize` and the other checks raise `ArgumentError` for a name outside the catalog. Goodcases checks names at compile time with a macro; that cannot work here because upstream apps compile before the user app's features exist. A typo fails loudly in any test or request that reaches it. (My call.)

Upstream features and their defaults:

| Feature | Permission | Admin | Member |
|---|---|---|---|
| Members | `members:view` See the account's users and their roles | yes | yes |
| Members | `members:invite` Add users to the account | yes | |
| Members | `members:remove` Remove users from the account | yes | |
| Members | `members:assign_roles` Change which roles a user holds | yes | |
| Roles | `roles:view` See the account's roles | yes | |
| Roles | `roles:manage` Create, edit and delete roles | yes | |

These match today's behaviour: every member sees the list; owners and admins add and remove.

### Tables

Shapes follow goodcases' `create_roles` migration, minus options and `applicable_types`.

- `roles`: `account_id`, `name`, `description`, `template_key` (`"owner"`, `"admin"`, `"member"` or null), `lock_version`. Unique on `(account_id, lower(name))` and on `(account_id, template_key)` where not null.
- `role_permissions`: `role_id`, `permission`. Unique on `(role_id, permission)`.
- `account_user_roles`: `account_id`, `account_user_id`, `role_id`, with composite foreign keys so a membership and a role from different accounts are rejected by the database. Unique on `(account_user_id, role_id)`.
- `account_users.role` is dropped.

### Roles

- Creating an account seeds the three roles in the same transaction. Admin and Member get the permissions whose `default_roles` name them. Owner gets no `role_permissions` rows.
- **Owner** is the role with `template_key: "owner"`. Holding it resolves to the whole current catalog, so new permissions reach owners with no backfill. It cannot be edited, renamed or deleted. Only a holder of Owner may give or take Owner. An account always has at least one holder; removing the last one (by role change or by removing the member) is refused.
- **Admin and Member** are ordinary roles after seeding: editable, renamable, deletable. `template_key` survives renames.
- A role cannot be deleted while a member holds it. (My call: simpler and safer than cascading.)
- A member may hold no roles. They can open the account dashboard and nothing gated.
- A permission added to the catalog later does not reach existing Admin or Member roles on its own. `GoodBase.Authorization.grant_to_template_roles(template_key, permission_names)` does it, for a user app to call from a data migration. (My call.)
- Stored grants whose permission is no longer in the catalog are ignored when resolving.

### Resolving and checking

- `GoodBase.Accounts.Scope` gains `account`, `account_user`, `permissions` (a set of names) and `owner?`. `LoadAccount` and the `:load_account_context` hook resolve them and put the fuller scope in `current_scope`. `current_account` stays assigned for existing templates.
- `Authorization.can?(scope, permission)` reads the scope only. For navigation, controls and mount guards.
- `Authorization.authorize(scope, permission)` re-reads the caller's membership and roles from the database.
- `Authorization.permission_transaction(scope, permission, fun)` runs a write: it locks the account row `FOR SHARE`, re-resolves the caller, then runs `fun`. Every upstream function that changes account data uses it or `change_permissions`.
- `Authorization.change_permissions(scope, permission, fun)` is for changes to roles, role assignments and memberships. It locks the account row `FOR NO KEY UPDATE` first, so these changes run one at a time per account and wait for writes already authorized. After commit it broadcasts `{:permissions_changed, account_id}` on `"account:<id>:permissions"`.
- **Escalation rule:** a caller can create, edit, delete, assign or unassign a role only when they hold every permission it grants. Owner is covered only by Owner.
- **How the rule applies to each member action** (following goodcases; all my calls):
  - *Remove a member:* needs `members:remove` and the caller must cover every role the target holds. So only an owner can remove an Owner holder. This is narrower than today, where an admin can remove an owner while another remains.
  - *Add a user with roles:* choosing roles needs `members:assign_roles` as well as `members:invite`, and the caller must cover each chosen role. A caller with `members:invite` alone sees no checklist and adds the user with no roles.
  - *Edit roles of an Owner holder:* only an owner may change any of that member's roles.
  - *Yourself:* you cannot remove yourself (as today). You can edit your own roles under the same rules as anyone else's, so an owner can drop their own Owner only while another holder exists.
- **Web:** `on_mount {GoodBaseWeb.UserAuth, {:require_permission, "roles:view"}}` guards a LiveView; a caller without it is sent to the account dashboard with a flash. The account `live_session` subscribes to the permissions topic and re-resolves `current_scope` on a change, re-running the guard. User apps use the same hook and `can?`.

### Existing code that changes

- `GoodBase.Accounts`: `create_account/1` seeds roles. `invite_user_to_account`, `delete_account_member` take a scope and run through `change_permissions`; invite takes role ids. `count_account_owners`, `parse_member_role`, `authorize_role_assignment` and `AccountUser.owner?/admin?` go away, replaced by `Authorization`. `list_user_accounts/1` returns accounts without a role (the switcher ignores it today).
- `seeds.exs`, fixtures and tests move to roles.
- Migration: a new migration creates the tables, creates the three roles for every existing account, gives each membership the role matching its enum value, then drops the column. It uses literal SQL and the six permission names above, not the live catalog, so it stays correct as the catalog grows.
- Accounts without an owner exist today (nothing required one; the seeds make one). The migration promotes one member of each such account to Owner as well as their converted role: the oldest admin, else the oldest member. An account with no members stays without an owner, since there is nobody to lock out. The last-owner rule refuses going from one holder to none; it does not require an empty account to have one. (My call.)
- `create_account/1` stays and seeds roles without adding a member. A second function creates an account and makes a given user its Owner in one transaction. The seeds give every seeded account an owner.

### Users page (`/dashboard/accounts/:slug/users`)

Requires `members:view`. The Role column shows a badge per role. Add User needs `members:invite`, Remove needs `members:remove`, Edit roles needs `members:assign_roles`.

```
Users                                              [+ Add User]
3 users in this account.

Email               Roles             Joined
ada@acme.test       [Owner]           2026-12-01
bo@acme.test        [Admin][Billing]  2026-12-03   Edit roles  Remove
cy@acme.test        [Member]          2026-12-05   Edit roles  Remove
```

Add User and Edit roles show a checklist of the account's roles (Member ticked by default when adding). Roles the caller does not cover are shown disabled. The server applies the escalation rule again on submit.

### Roles page (`/dashboard/accounts/:slug/roles`)

Requires `roles:view`. Create, edit and delete need `roles:manage`. A "Roles" sidebar item appears for those who can view; "Users" likewise follows `members:view`.

```
Roles                                              [+ New Role]

Name      Description              Users  Permissions
Owner 🔒  Full access              1      All
Admin     Manages users and roles  1      6            Edit  Delete
Member    Standard access          1      1            Edit  Delete
```

The role form has name, description and permissions as checkboxes grouped under each feature's name, each with its description:

```
Members
  [x] See the account's users and their roles
  [ ] Add users to the account
  ...
Roles
  [ ] See the account's roles
  [ ] Create, edit and delete roles
```

Permissions the editor does not hold are disabled. Saving a role that changed since the form opened is refused with a message (`lock_version`), as in goodcases.

## Left to the builder

- Module layout under `GoodBase.Authorization`, and how the catalog is cached.
- The name and shape of the account-with-first-owner creation function. No code path may produce an account without its three roles.
- Query shape for resolving, and for listing members with their roles without N+1 queries.
- Exact markup, following the existing Users page and dashboard components. `GoodBaseWeb.RoleLive.Index` and `MemberLive.Index` in goodcases are references for behaviour, not markup.
- Tests: catalog validation, seeding, resolution, each check function, the escalation rule, the last-owner rule, locking order, the migration's conversion, and LiveView tests for both pages including the live refresh. Update `.claude/skills/verify-goodbase/features/account-users.md` and add a roles feature file.
- A short section in the upstream docs showing a user app adding a feature and gating a page.
