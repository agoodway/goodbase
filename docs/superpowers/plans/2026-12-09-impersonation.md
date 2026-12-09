# Impersonation Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Let a member with `members:impersonate` act as another member inside their account, and let a superadmin act as any non-superadmin user across the installation, for at most 60 minutes, with a server-side row that decides and records every impersonation.

**Architecture:** One `impersonations` table and one `GoodBase.Accounts.Impersonation` module own both kinds. The session cookie holds nothing new: every browser request finds the open row bound to its session token record. `GoodBase.Accounts.Scope` gains `impersonator`; while it is set, `user` (and for the account kind `account_user`) name the target, so contexts act as the target unchanged. `UserAuth.fetch_current_scope_for_user/2` applies the installation kind; `LoadAccount` and `:load_account_context` apply the account kind. `Authorization.guarded_transaction/4` locks the row so a stop can't race a write.

**Tech Stack:** Elixir, Ecto, PostgreSQL, Phoenix 1.8 LiveView, `:telemetry`, ExUnit, `Phoenix.LiveViewTest`.

**Spec:** `docs/superpowers/specs/2026-12-09-impersonation-design.md`. Read it first, including its Decisions. The behaviour reference is goodcases (`../repos/goodcases`): `openspec/specs/user-impersonation/spec.md`, `app/lib/goodcases/accounts/impersonation.ex`, `app/lib/goodcases/authorization.ex` (`check_impersonation/3`, `impersonatable_user_ids/2`), `app/lib/goodcases_web/controllers/impersonation_controller.ex` and `impersonation_banner/1` in `app/lib/goodcases_web/components/layouts.ex`. Take behaviour from it, not code that mentions audit, pending ends, the sweep job, organization users or practices.

## Global Constraints

- All paths are under `app/`. Run commands from `app/`.
- `apps/goodbase` and `apps/goodbase_web` are upstream apps: nothing product-specific, and no dependency on a user app.
- Durations are module attributes in `GoodBase.Accounts.Impersonation`: `@duration_minutes 60`, `@recent_login_minutes 10`.
- Refusals are `{:error, :not_found}` (target isn't eligible, revealing nothing about other accounts) or `{:error, :forbidden}` (caller lacks the right, or the escalation guard). An unauthorized caller is `:forbidden` for every target id, member or not: check the caller before resolving the target.
- Flash copy, exactly: start `"You're now acting as <email>."`; stop `"You're acting as yourself again."`; expiry `"Your impersonation expired. You're acting as yourself again."`; revocation `"Impersonation ended because you can no longer act as that user."`; denied actions `"Unavailable while impersonating."`; refused start `"You can't impersonate that user."`; stale login `"Log in again to impersonate a user."`.
- Follow `app/AGENTS.md` and `DESIGN.md`. Use `<.button>`, `<.icon>`, `<.menu>` and the theme tokens already used by the dashboard and admin layouts.
- Re-read each file before modifying it; other work may have landed since this plan.
- Do not commit. The owner commits.
- Finish with `mix precommit` passing.

## Review Focus

- **A copied cookie after stop:** a request carrying the pre-stop cookie acts as the real user. There is no session key to replay; the row is ended. Pinned in Task 4.
- **Escalation:** a non-owner with `members:impersonate` can't impersonate an Owner or a member holding a role with a permission they lack; a superadmin can't impersonate a superadmin. Pinned in Task 3, with parity tests for the batched variants.
- **Write after stop:** a `permission_transaction/3` from a scope whose row was ended after the scope was built is refused and changes nothing. Pinned in Task 5.
- **Account kind stays in its account:** while impersonating in account A, the impersonator opens account B and `/users/settings` as themselves, with no banner, and the row stays open. Pinned in Task 7.
- **Credentials can't outlive the impersonation:** API key creation (both kinds), settings, password change, email confirmation and OAuth authorize/consent (installation kind) are refused. Pinned in Task 9.
- **Logout and password change end the row** before the token is deleted; logging in again as the same user, and the 7-day reissue, keep it with its original expiry. Pinned in Task 6.
- **An open LiveView after stop or expiry** handles no event or message as the target. Pinned in Task 8.

---

### Task 1: Permission

**Files:**
- Modify: `apps/goodbase/lib/goodbase/authorization/features/members.ex`
- Create: `apps/goodbase/priv/repo/migrations/20261209120000_grant_members_impersonate.exs`
- Test: `apps/goodbase/test/goodbase/authorization/catalog_test.exs` (extend)

**Interfaces:**
- Produces: `%Permission{name: "members:impersonate", description: "Act as another user of the account", default_roles: [:admin]}`, last in the Members list.

The migration follows `20261208110000_grant_api_keys_manage.exs`: `grant_to_template_roles("admin", ["members:impersonate"])`, `down` is `:ok`.

- [ ] **Step 1:** Extend the catalog test: `"members:impersonate" in Catalog.template(:admin)` and not in `template(:member)`. Run it; it fails.
- [ ] **Step 2:** Add the permission and the migration. Run `mix ecto.migrate` and the test; both pass. Run the whole `apps/goodbase` suite: any test that lists the Members permissions exactly needs the new name added, nothing else.

---

### Task 2: Table, schema and scope

**Files:**
- Create: `apps/goodbase/priv/repo/migrations/20261209120100_create_impersonations.exs`
- Create: `apps/goodbase/lib/goodbase/accounts/impersonation.ex` (schema and changeset only here)
- Modify: `apps/goodbase/lib/goodbase/accounts/scope.ex`
- Test: `apps/goodbase/test/goodbase/accounts/impersonation_test.exs` (new), `apps/goodbase/test/goodbase/accounts/scope_test.exs` (new or extend)

**Interfaces:**
- Table `impersonations` (binary ids), exactly as the spec's "The row": `kind` text, `account_id` (FK `accounts`, `on_delete: :delete_all`, nullable), `impersonator_user_id` and `target_user_id` (plain `:binary_id`, no FK, not null), `impersonator_account_user_id` and `target_account_user_id` (FK `account_users`, `:nilify_all`), `session_token_id` (FK `users_tokens`, `:nilify_all`), `started_at`, `expires_at`, `ended_at` (`:utc_datetime_usec`), `end_reason` text, timestamps.
- Check constraints: `impersonations_kind_check` (`kind IN ('account','installation')`), `impersonations_account_check` (`(kind = 'account') = (account_id IS NOT NULL)`), `impersonations_self_check`, `impersonations_expiry_check`, `impersonations_end_check` (`(ended_at IS NULL) = (end_reason IS NULL)` and reason in `stopped, expired, revoked, logged_out`).
- Indexes: unique partial `impersonations_open_session_token_index` on `session_token_id WHERE ended_at IS NULL`; plain indexes on `session_token_id`, `account_id`, `impersonator_account_user_id`, `target_account_user_id` (for the nilify deletes).
- Schema `GoodBase.Accounts.Impersonation` with `kind` and `end_reason` as `Ecto.Enum`, and `changeset/2` declaring every constraint above so a violation is a changeset error, not a raise.
- `Scope` gains `impersonator: nil` with the type `%{kind: :account | :installation, user: User.t(), account_user: AccountUser.t() | nil, impersonation_id: Ecto.UUID.t(), expires_at: DateTime.t()} | nil`.
- `Scope.impersonating?/1`, `Scope.real_user/1` (the impersonator's user, else `scope.user`, `nil` for `nil`), `Scope.impersonate(scope, target_user, impersonator) :: Scope.t()`.
- `Scope.superadmin?/1` returns false whenever `impersonator` is set, before looking at the user.

- [ ] **Step 1:** Write the failing tests: one open row per session token (a second insert is a changeset error on the unique index); self, an account row without `account_id`, an installation row with one, and an end reason without `ended_at` are changeset errors; deleting the session token nilifies the column and keeps the row. Scope: `real_user/1` and `superadmin?/1` while impersonating a non-superadmin with a superadmin impersonator (false).
- [ ] **Step 2:** Write the migration, schema and scope changes. Run `mix ecto.migrate`, then the tests; they pass. Run `mix ecto.rollback && mix ecto.migrate` once.

---

### Task 3: Who may impersonate whom

**Files:**
- Modify: `apps/goodbase/lib/goodbase/authorization.ex` (account kind)
- Modify: `apps/goodbase/lib/goodbase/accounts.ex` (installation kind)
- Test: `apps/goodbase/test/goodbase/authorization/impersonation_test.exs` (new), `apps/goodbase/test/goodbase/accounts_superadmin_test.exs` (extend)

**Interfaces:**
- `Authorization.authorize_impersonation(Scope.t(), term()) :: {:ok, %{impersonator: AccountUser.t(), target_user: User.t(), target: AccountUser.t()}} | {:error, :not_found | :forbidden}`. The scope must carry an account and must not be impersonating. Rules in the spec's order: caller resolves (`resolve/2`) and holds `members:impersonate`, else `:forbidden`; target id casts to a UUID, is not the caller and has a membership in the account, else `:not_found`; an Owner target needs an owner caller; otherwise `covers_role?/2` every role of the target, else `:forbidden`.
- `Authorization.impersonatable_user_ids(Scope.t(), [term()]) :: MapSet.t(Ecto.UUID.t())`: the same decision for many ids in a fixed number of queries (the caller once, the candidates' memberships with roles and grants in one query). Empty when the caller can't impersonate.
- `Accounts.authorize_installation_impersonation(User.t(), term()) :: {:ok, User.t()} | {:error, :not_found | :forbidden}`: reloads the caller and requires persisted `superadmin`, else `:forbidden`; target exists and isn't the caller, else `:not_found`; target isn't a superadmin, else `:forbidden`.
- `Accounts.impersonatable_user_ids(User.t(), [term()]) :: MapSet.t(Ecto.UUID.t())`: the batched variant, one query for the candidates.

- [ ] **Step 1:** Write the failing tests. Account kind: an Admin impersonates a Member; a Member (no permission) is `:forbidden` for a member, an unknown id, a garbage string and a user of another account alike; an Admin targeting an Owner is `:forbidden`; an Owner targeting another Owner succeeds; an Admin targeting a member who holds a custom role with `billing:refund` (the test-only `BillingFeature`, which Admin lacks) is `:forbidden`; self and another account's user are `:not_found` for an authorized caller. Installation kind: superadmin to a plain user succeeds, to a superadmin is `:forbidden`, a non-superadmin is `:forbidden` for anyone, unknown is `:not_found`. Parity: for a fixed set of six users, each batched variant returns exactly the ids its single check accepts.
- [ ] **Step 2:** Implement. Run the tests; they pass.

---

### Task 4: Lifecycle

**Files:**
- Modify: `apps/goodbase/lib/goodbase/accounts/impersonation.ex`
- Modify: `apps/goodbase/lib/goodbase/accounts.ex` (`session_token_id/1`)
- Test: `apps/goodbase/test/goodbase/accounts/impersonation_test.exs` (extend)

**Interfaces:**
- `Accounts.session_token_id(binary() | nil) :: Ecto.UUID.t() | nil`, the `users_tokens` id of a session token.
- `Impersonation.start(Scope.t(), target_user_id, session_token_id: id) :: {:ok, t()} | {:error, :not_found | :forbidden | :impersonating | :stale_login}`. The kind comes from the scope: an account in the scope starts the account kind, none starts the installation kind. In one transaction: lock the token's `users_tokens` row `FOR UPDATE` (gone or another user's: `:forbidden`); refuse `:impersonating` when the scope impersonates or the token already has an open row (end an expired one first as `expired`); require `Accounts.sudo_mode?(real_user, -10)`, else `:stale_login`; run the matching check from Task 3; insert with `expires_at = started_at + 60 min`. A unique-index error is `:forbidden`. On success emit `[:goodbase, :impersonation, :start]` with metadata `%{impersonation_id, kind, account_id, impersonator_user_id, target_user_id}`.
- `Impersonation.open_for_token(session_token_id) :: t() | nil`, one indexed read.
- `Impersonation.check(t(), User.t()) :: {:ok, Scope.impersonator(), target :: %{user: User.t(), account_user: AccountUser.t() | nil}} | {:error, :expired | :revoked}`. Ends the row with that reason before returning an error. Expired: `expires_at <= now`. Revoked: the Task 3 check, re-run from the real user's own scope in the row's account (account kind) or from the real user (installation kind), refuses, or names a different target membership.
- `Impersonation.stop(user, session_token_id, reason) :: :ok`, ending every open row of the token owned by `user` (others' rows: no-op). Emits `[:goodbase, :impersonation, :stop]` with the reason when it ended a row.
- `Impersonation.end_for_tokens([session_token_id], reason) :: :ok`, used before tokens are deleted.
- `Impersonation.rebind(old_token_id, new_token_id) :: :ok`, moving the open row, keeping `expires_at`.
- Ending is `UPDATE impersonations SET ended_at = now, end_reason = ? WHERE id IN ... AND ended_at IS NULL`; repeating it changes nothing.

- [ ] **Step 1:** Write the failing tests: start then `open_for_token/1` finds it; a second start on the token is `:impersonating`; two starts racing in separate tasks give one row (`Ecto.Adapters.SQL.Sandbox` in shared mode); stale login is `:stale_login` and inserts nothing; `check/2` past expiry ends as `expired`; `check/2` after the impersonator's Admin role loses `members:impersonate` ends as `revoked`, and after the target is removed from the account, and after the superadmin flag is cleared for the installation kind; `stop/3` by another user's token is a no-op; stop twice records one `ended_at`; `rebind/2` keeps the expiry; telemetry events fire once per start and per actual stop (`:telemetry_test.attach_event_handlers/2`).
- [ ] **Step 2:** Implement. Run the tests; they pass.

---

### Task 5: Writes refuse an ended impersonation

**Files:**
- Modify: `apps/goodbase/lib/goodbase/authorization.ex` (`guarded_transaction/4`)
- Test: `apps/goodbase/test/goodbase/authorization_writes_test.exs` (extend)

After `lock_account/2` succeeds and before `authorize/2`, when `scope.impersonator` is set, select the row by `impersonation_id` `FOR SHARE` and require `ended_at IS NULL` and `expires_at > now()`, else `{:error, :unauthorized}`. This keeps the account-first lock order from the moduledoc; add one sentence there saying the impersonation row is locked after the account row. Non-impersonated scopes run no extra query.

- [ ] **Step 1:** Write the failing test: build an impersonated scope, end its row with `Impersonation.stop/3`, then `permission_transaction/3` with a function that inserts a role returns `{:error, :unauthorized}` and no role exists. A second test: the same scope with an open row writes as the target (the new role's creator checks pass as the target, not the impersonator).
- [ ] **Step 2:** Implement. Run the test and `authorization_locking_test.exs`; both pass.

---

### Task 6: Session plumbing in `UserAuth`

**Files:**
- Modify: `apps/goodbase_web/lib/goodbase_web/user_auth.ex`
- Modify: `apps/goodbase/lib/goodbase/accounts.ex` (`update_user_password/2`, `update_user_and_delete_all_tokens/1`)
- Test: `apps/goodbase_web/test/goodbase_web/user_auth_impersonation_test.exs` (new), `apps/goodbase/test/goodbase/accounts_test.exs` (extend)

**Interfaces:**
- `fetch_current_scope_for_user/2`, after loading the user: `Impersonation.open_for_token(Accounts.session_token_id(token))`. No row: unchanged. A row: assign it as `conn.assigns.impersonation`. For the installation kind run `check/2`; on success the scope is `Scope.impersonate(Scope.for_user(user), target.user, impersonator)`; on `{:error, reason}` keep the real user and put the reason's flash (Global Constraints). The account kind is left to `LoadAccount` (Task 7).
- `mount_current_scope/2` (LiveView) does the same from `session["user_token"]` and assigns `:impersonation` on the socket.
- `log_out_user/1`: `Impersonation.end_for_tokens([token_id], :logged_out)` before `delete_user_session_token/1`.
- `create_or_extend_session/3`: before issuing the new token, when the session already holds a token of the same user, `Impersonation.rebind(old_id, new_id)` after the insert; of another user, `end_for_tokens([old_id], :logged_out)`. This covers login again, login as another user and the 7-day reissue.
- `update_user_and_delete_all_tokens/1`: `end_for_tokens(ids, :logged_out)` inside the transaction, before the delete.

- [ ] **Step 1:** Write the failing tests: an installation row makes `current_scope.user` the target and `real_user` the superadmin on any route; past expiry the request acts as the real user with the expiry flash and the row ends `expired`; a cookie copied before a stop acts as the real user after it; logout ends the row `logged_out`; logging in again as the same user keeps the row open with the same `expires_at`, bound to the new token; logging in as another user ends it; the 7-day reissue rebinds (set the token's `inserted_at` back eight days); a password change ends it.
- [ ] **Step 2:** Implement. Run the tests and the existing `user_auth_test.exs`; both pass.

---

### Task 7: Account kind in `LoadAccount` and `:load_account_context`

**Files:**
- Modify: `apps/goodbase_web/lib/goodbase_web/plugs/load_account.ex`
- Modify: `apps/goodbase_web/lib/goodbase_web/user_auth.ex` (`on_mount(:load_account_context)`, `handle_permissions_info/2`)
- Test: `apps/goodbase_web/test/goodbase_web/plugs/load_account_test.exs` (extend or new), `apps/goodbase_web/test/goodbase_web/user_auth_impersonation_test.exs` (extend)

**Interfaces:**
- One shared helper, `GoodBaseWeb.Impersonating.apply_account(scope, impersonation, account) :: {:ok, Scope.t()} | {:ended, reason} | :not_applied`. For an account-kind row whose `account_id` is this account: `check/2`, then `Authorization.load_scope/2` for the target user, with `impersonator` set. A row for another account, or the installation kind, is `:not_applied`.
- Account resolution uses the real user (`Scope.real_user/1`) for the account kind, so the impersonator reaches only their own accounts; for the installation kind `scope.user` is already the target.
- `LoadAccount` skips `put_session(:last_account_id, ...)` while `scope.impersonator.kind == :installation`.
- `handle_permissions_info/2` reloads through the same helper, so a role change that revokes the impersonation ends it and redirects.

- [ ] **Step 1:** Write the failing tests: an Admin impersonating a Member in account A sees `current_scope.user` as the Member on A's pages and the Member's permissions (a page gated by `roles:view` redirects); the same session opening account B (where the Admin is also a member) acts as the Admin and the row stays open; `/users/settings` acts as the Admin; a superadmin impersonating a user lands on that user's account and `:last_account_id` is unchanged; a role change removing `members:impersonate` from the Admin, broadcast to an open page, ends the row `revoked` and redirects.
- [ ] **Step 2:** Implement. Run the tests and the existing `load_account`, `user_auth_permissions_test.exs` and `account_users_live_test.exs`; all pass.

---

### Task 8: Open pages

**Files:**
- Modify: `apps/goodbase_web/lib/goodbase_web/user_auth.ex`
- Test: `apps/goodbase_web/test/goodbase_web/user_auth_impersonation_test.exs` (extend)

**Interfaces:**
- When the mounted scope is impersonating (either kind, in whichever on_mount applied it), attach `handle_event` and `handle_info` hooks named `:impersonation_guard`. Each reloads the row by id and runs `check/2`; on `{:error, reason}` (or a row ended meanwhile) it halts with the reason's flash and `Phoenix.LiveView.redirect/2` to the current path, so the next HTTP request rebuilds the scope.
- Schedule `Process.send_after(self(), :impersonation_expired, ms_until_expiry)` on a connected mount; the `handle_info` hook treats it like any message (revalidates and leaves).
- Non-impersonated sockets get no hooks.

- [ ] **Step 1:** Write the failing tests with `Phoenix.LiveViewTest`: open the account Users page while impersonating, stop the row in another process, then `render_click` an event: the view redirects and the event's effect did not happen; send an arbitrary message after the stop: the view redirects; with `expires_at` 50 ms away, the page redirects without an event.
- [ ] **Step 2:** Implement. Run the tests; they pass.

---

### Task 9: Starting, stopping and denied actions

**Files:**
- Create: `apps/goodbase_web/lib/goodbase_web/controllers/impersonation_controller.ex`
- Modify: `apps/goodbase_web/lib/goodbase_web/router.ex`
- Modify: `apps/goodbase_web/lib/goodbase_web/live/api_keys_live.ex`
- Modify: `apps/goodbase_web/lib/goodbase_web/user_auth.ex` (a `:refuse_while_impersonating` plug and on_mount)
- Test: `apps/goodbase_web/test/goodbase_web/controllers/impersonation_controller_test.exs` (new), `apps/goodbase_web/test/goodbase_web/live/api_keys_live_test.exs` (extend), `apps/goodbase_web/test/goodbase_web/user_auth_impersonation_test.exs` (extend)

**Interfaces:**
- Routes: `post "/dashboard/accounts/:account_slug/impersonation", ImpersonationController, :create` behind `[:browser, :require_authenticated_user, :load_account]`; `post "/admin/users/:id/impersonation", ImpersonationController, :create_installation` behind the admin pipeline; `delete "/impersonation", ImpersonationController, :delete` behind `[:browser, :require_authenticated_user]`.
- `create` and `create_installation` call `Impersonation.start/3` with the session token's id and `params["user_id"]` / `params["id"]`. Success: broadcast `"disconnect"` on `live_socket_id`, the start flash, redirect to the account home (account kind) or `/dashboard` (installation kind). `:stale_login`: store `user_return_to` (the Users page or `/admin/users`), the stale-login flash, redirect to `/users/log-in`. Any other error: the refused flash, back to the starting page.
- `delete` calls `Impersonation.stop(Scope.real_user(scope), token_id, :stopped)`, broadcasts `"disconnect"`, flashes, and redirects to `/admin/users` when the ended row was the installation kind and the user is still a superadmin, else to the account home of an account kind row, else `/dashboard`.
- `:refuse_while_impersonating` (plug and on_mount): when `current_scope.impersonator` is set, the denied flash and redirect to `/dashboard`. Add it to the `/users/settings` live_session, `POST /users/update-password`, `GET /oauth/authorize` and `/oauth/consent`. These are only reached as the target in the installation kind, but the guard keys on the scope, so it holds for both.
- `ApiKeysLive`: hide the create button while impersonating, and refuse `"save"` with the denied flash, creating nothing.

- [ ] **Step 1:** Write the failing tests: an Admin with a fresh login starts on a Member and is redirected with the flash; with a two-hour-old login is sent to log in and no row exists; a Member is refused with the refused flash; a start while impersonating is refused and the current row is unchanged; a superadmin starts from `/admin/users/:id/impersonation`; a non-superadmin posting there gets a 404; `DELETE /impersonation` ends the row from a session whose target was removed from the account; `DELETE` from another session of the same user leaves the row open; while impersonating, `/admin/debug-log` is a 404, the settings page, `POST /users/update-password` and `/oauth/authorize` redirect with the denied flash and change nothing, and the API keys save event creates no key.
- [ ] **Step 2:** Implement. Run the tests; they pass.

---

### Task 10: Banner and profile menu

**Files:**
- Modify: `apps/goodbase_web/lib/goodbase_web/components/layouts.ex`
- Modify: `apps/goodbase_web/lib/goodbase_web/components/layouts/dashboard.html.heex`, `root.html.heex`
- Modify: `apps/goodbase_web/lib/goodbase_web/components/account_switcher.ex` (it reads `current_scope.user`, which is the target during an account impersonation)
- Test: `apps/goodbase_web/test/goodbase_web/components/layouts_test.exs` (extend)

**Interfaces:**
- `Layouts.impersonation_banner/1`, `attr :current_scope`. Renders nothing unless `impersonator` is set. Otherwise a `role="region" aria-label="Impersonation"` bar with id `impersonation-banner`: an eye icon, "Acting as <span id="impersonation-target">email</span> · <span id="impersonation-time-left">N minutes left</span>", and a `Stop impersonating` button (id `stop-impersonating`, `href={~p"/impersonation"}`, `method="delete"`). The countdown is a colocated hook, display only, as in goodcases.
- Rendered at the top of the dashboard layout's content column, and in the root layout for pages outside the dashboard (the installation kind reaches them).
- Profile menu while impersonating: the trigger and first item read "Acting as <target email>"; the Settings item is hidden.
- Account switcher lists `Scope.real_user/1`'s accounts for the account kind and the target's for the installation kind.

- [ ] **Step 1:** Read `DESIGN.md`. Write the failing component tests: no banner without an impersonator; the banner names the target and shows "60 minutes left" for a fresh row; the menu has no Settings link while impersonating.
- [ ] **Step 2:** Implement. Run the tests and `apps/goodbase_web/test/goodbase_web/design/`; both pass.

---

### Task 11: Impersonate on the account Users page

**Files:**
- Modify: `apps/goodbase_web/lib/goodbase_web/live/account_users_live.ex`
- Test: `apps/goodbase_web/test/goodbase_web/live/account_users_live_test.exs` (extend)

**Interfaces:**
- On load, assign `impersonatable_user_ids` from `Authorization.impersonatable_user_ids/2`; empty while impersonating. Recompute in `permissions_changed/1`.
- Each row the viewer may impersonate gets an "Impersonate" action (id `impersonate-<account_user_id>`, `aria-label="Impersonate <email>"`) that opens a confirm dialog ("Act as <email> for up to 60 minutes?") whose confirm button posts to `/dashboard/accounts/:slug/impersonation` with `user_id` and the CSRF token, following the page's existing remove-confirmation pattern.

- [ ] **Step 1:** Write the failing tests: an Admin sees the action on a Member and not on themselves or an Owner; a Member sees none; the action's label names the member; the confirm form posts to the right path with the user id.
- [ ] **Step 2:** Implement. Run the tests; they pass.

---

### Task 12: `/admin/users`

**Files:**
- Create: `apps/goodbase_web/lib/goodbase_web/live/admin/users_live/index.ex`
- Modify: `apps/goodbase/lib/goodbase/accounts.ex` (`search_users/2`)
- Modify: `apps/goodbase_web/lib/goodbase_web/router.ex`, `config/config.exs` (`:admin_nav` gains `users: [label: "Users", path: "/admin/users"]`)
- Test: `apps/goodbase_web/test/goodbase_web/live/admin/users_live_test.exs` (new), `apps/goodbase/test/goodbase/accounts_superadmin_test.exs` (extend)

**Interfaces:**
- `Accounts.search_users(query :: String.t(), opts) :: [%{user: User.t(), account_count: non_neg_integer()}]`, case-insensitive substring on email (escape `%` and `_`), ordered by email, `limit: 50` by default, one query with a counted left join on `account_users`.
- `live "/users", UsersLive.Index, :index` in the `:admin` live_session. `Layouts.admin` with `title="Users"` and `active={:users}`. A search input (`phx-change`, debounced, reflected in `?q=` via `push_patch`), a table of email, accounts, confirmed and superadmin, and the same confirm-dialog "Impersonate" action as Task 11, posting to `/admin/users/:id/impersonation`, shown for ids in `Accounts.impersonatable_user_ids/2`.

- [ ] **Step 1:** Write the failing tests: `search_users/2` matches case-insensitively, treats `%` literally and counts accounts; the page lists users, filters by `?q=`, hides the action on superadmins and the viewer, and answers 404 to a non-superadmin.
- [ ] **Step 2:** Implement. Run the tests and the existing admin layout tests (the nav gains an item); all pass.

---

### Task 13: Docs and verification skill

**Files:**
- Modify: `app/README.md` (an "Impersonation" section after "Notifications")
- Modify: `app/AGENTS.md` (a short "Impersonation" section)
- Create: `.claude/skills/verify-goodbase/features/impersonation.md`
- Modify: `.claude/skills/verify-goodbase/features/README.md` (list it)

The README section explains the two kinds, the permission, the 60-minute limit, what is refused, and the telemetry events with a user-app handler that writes its own audit row. The `AGENTS.md` section states the rules for a user app: read `Scope.real_user/1` (never `scope.user`) for anything that must name the person at the keyboard; refuse with `Scope.impersonating?/1` any action that mints a credential or reaches outside the account; never store anything about the impersonation in the session.

The feature file follows `account-users.md`. Its sub-features are `account-start`, `account-scoped` (another account and settings act as the impersonator), `account-escalation` (no action on an Owner), `installation-start`, `installation-denied` (settings, OAuth consent, `/admin`), `banner-stop`, `second-tab` (stop in one tab, the other leaves) and `stale-login`. Write each with its preconditions and `$S/ui` steps, and drive every step once against the running app before saving the file.

- [ ] **Step 1:** Write the three docs.
- [ ] **Step 2:** Drive the feature file end to end with the verify-goodbase skill, and fix the file or the code where they disagree. Save screenshots of the banner, the Users page action and `/admin/users`.

---

### Task 14: Final gate

- [ ] Run `mix precommit` from `app/`. Expected: PASS, including `apps/goodbase_web/test/goodbase_web/design/`.
- [ ] Run `mix ecto.rollback -n 2 && mix ecto.migrate` once more on the dev database.
- [ ] `rg -n 'current_scope\.user|scope\.user' apps/goodbase apps/goodbase_web/lib` and check each hit acts correctly as the target; list any that should read `Scope.real_user/1` in the handoff.
- [ ] Re-read the Review Focus list and confirm that each pinned test exists and passes.
