# Impersonation design (draft)

## Intent

Nobody can see what a specific user sees. An account admin reproducing "I can't find the Roles page" guesses from roles or asks for a screen share; an operator answering a support ticket has no way in at all, because a superadmin can't open an account they don't belong to.

Impersonation lets a person act as another user in the browser, for a short, bounded time, while the system keeps a record of who really acted. It comes in two kinds that share one table, one lifecycle and one top-bar chip:

- **Account impersonation.** A member with `members:impersonate` acts as another member of the same account, inside that account only.
- **Installation impersonation.** A superadmin, from `/admin/users`, acts as any user, across every account that user belongs to.

Goodcases has account impersonation (`openspec/specs/user-impersonation/spec.md`, `GC.Accounts.Impersonation`, `GC.Authorization.check_impersonation/3`, `GCWeb.ImpersonationController`). Bring its generic core into goodbase. Most of goodcases' size comes from PHI audit obligations, organization users and practices, none of which goodbase has; those parts stay behind. Installation impersonation is new.

## Goals

- A new permission, `members:impersonate`, in the Members feature. The Admin template gets it; Owner holds it as it holds the whole catalog.
- Account impersonation starts from the account's Users page; installation impersonation from a new `/admin/users` page. Both ask for confirmation.
- While impersonating, the session sees and does what the target can, and writes are authorized as the target.
- A server-side `impersonations` row decides whether a session impersonates. A copied cookie can't revive an ended one.
- A chip in the top bar names the target, shows time left and offers "Stop impersonating".
- Ends on stop, after 60 minutes, on logout, on login as another user, or when either side loses the right.
- The row is the record: who, whom, which kind, which account, when it started and ended, and why.
- A user app can attribute its own records to the real person (`Scope.real_user/1`, `scope.impersonator`) and observe starts and ends (telemetry).

## Non-goals

- An audit log of its own. The `impersonations` table is the history, and `GoodBase.Audit` (GoodAudit) records starts, ends and every audited change made while impersonating.
- Impersonation through API keys, MCP or the CLI. Bearer requests never impersonate.
- A UI listing past impersonations.
- Notifying the target.
- Superadmin access to accounts without impersonating (browsing an account as yourself while not a member).

## Anti-goals

- Escalation: impersonating someone who holds a right the impersonator doesn't.
- Credentials minted while impersonating that outlive the impersonation: API keys, OAuth/MCP grants, password or email changes.
- A context module that has to know about impersonation to stay correct.
- A stale LiveView that keeps acting as the target after the impersonation ended.

## Constraints

- `apps/goodbase` and `apps/goodbase_web` are upstream apps: generic, with extension points for the user app.
- Every write already goes through `GoodBase.Authorization.permission_transaction/3` or `change_permissions/3`, which re-resolve `scope.account_user` in the transaction. That is the boundary to revalidate at.
- `UserAuth.fetch_current_scope_for_user/2` builds the session's user scope; `GoodBaseWeb.Plugs.LoadAccount` and `UserAuth.on_mount(:load_account_context)` add the account to it.
- `Accounts.sudo_mode?/2` and `:require_sudo_mode` already exist. Admin nav items come from `config :goodbase_web, :admin_nav`.

## Approaches

1. **Port goodcases' model, minus audit, with a second kind (picked).** Same table shape, same escalation rule, same controller and notice, written fresh against goodbase's `Scope` and `Authorization`. Ending is one row update, so the pending-end state, the retry sweep job and the audit-unavailable paths are not needed. The two kinds differ only in who may start, who may be targeted, and where the target identity is applied.
2. **Installation impersonation as account impersonation with the membership check skipped.** The superadmin picks an account and a member. Smaller, but a support ticket is about a user, not an account, and the operator would miss what the user sees elsewhere (account switcher, their other accounts, `/dashboard`). Rejected.
3. **Session keys only.** Put the target id and expiry in the signed cookie. Nothing on the server can end it: a copied cookie works until expiry, and losing a role or the superadmin flag doesn't stop it. Rejected; goodcases rejected it for the same reason.

## Design

### Who can impersonate whom

`GoodBase.Authorization.authorize_impersonation(scope, target_user_id)` (account kind) and `GoodBase.Accounts.authorize_installation_impersonation(user, target_user_id)` (installation kind) return `{:ok, target}` or `{:error, :not_found | :forbidden}`, checked against persisted rows. For both, the caller must not already be impersonating and the target must be another user.

Account kind:

1. The caller is a member of the account and holds `members:impersonate` (an Owner always does).
2. The target has a membership in the account, else `:not_found`.
3. Only an Owner impersonates an Owner.
4. Otherwise the caller `covers_role?/2` every role the target holds, the same rule as assigning roles.

Installation kind:

1. The caller's persisted `superadmin` flag is set.
2. The target exists, else `:not_found`.
3. The target is not a superadmin. Impersonating one would hand `/admin` to the session under someone else's name; a superadmin who needs another superadmin's view can ask them.

Each check also has a batched variant for the start buttons (`impersonatable_user_ids/2`), so the button, the start and the per-request re-check can't drift.

### The row

`impersonations`:

- `id`, `kind` (`account | installation`), `account_id` (set exactly when `kind = 'account'`, deleted with the account)
- `impersonator_user_id`, `target_user_id` (plain ids without foreign keys, as in goodcases, so the history survives deleting either user; a deleted target fails the per-request check and ends the row as `revoked`)
- `impersonator_account_user_id`, `target_account_user_id` (account kind only, nilified on delete)
- `session_token_id` (references `users_tokens`, nilified on delete)
- `started_at`, `expires_at` (start + 60 min), `ended_at`, `end_reason` (`stopped | expired | revoked | logged_out`)

Check constraints: not self, `expires_at > started_at`, `ended_at` and `end_reason` set together, `account_id` present exactly for the account kind. A unique partial index allows one open row per session token, of either kind.

`GoodBase.Accounts.Impersonation` owns starting, checking, rebinding and ending rows. Ending is a single `UPDATE ... WHERE ended_at IS NULL`, so it's idempotent. A nulled `session_token_id` never authorizes. Every path that deletes session tokens (logout, password change) ends their open rows as `logged_out` first, so no row stays open without a session.

The session cookie holds nothing new. Every request finds the session's impersonation by its token: the open row whose `session_token_id` is the token's record. So a copied cookie, a second tab or a reconnecting LiveView always sees the row's current state, and there is no session key to fall out of step with it.

### Scope

`Scope` gains `impersonator: %{kind, user, account_user, impersonation_id, expires_at} | nil`. While impersonating, `user` (and for the account kind `account_user`) are the target's, so every context acts as the target with no change. `Scope.impersonating?/1` and `Scope.real_user/1` are the helpers. Nothing upstream reads `impersonator` except the guards, the chip, the profile menu and `Scope.superadmin?/1`, which is false while impersonating.

### Where the target identity applies

- **Installation kind, everywhere.** `fetch_current_scope_for_user/2` looks up the session token's open row (one indexed read on every browser request). For an installation row it re-runs the check and expiry, then builds `Scope.for_user(target)` with the impersonator set. Every later step (`/dashboard`, the account switcher, `LoadAccount`, account-less pages) sees the target.
- **Account kind, inside its account.** The same lookup finds the row and assigns it as `:impersonation`, but only `LoadAccount` (and `:load_account_context`) applies it, when the path's account matches: it re-runs the check, then loads the scope for the target. Other accounts and account-less pages act as the real user, with no chip.
- On a failed check either place ends the row (`revoked` or `expired`) and continues as the real user with a flash.
- **LiveView.** The same applies on mount, and impersonated pages get `handle_event` and `handle_info` hooks that revalidate before the page handles anything, plus a timer that leaves at `expires_at`. Failure redirects over HTTP. Pages that aren't impersonating get no hooks and pay nothing.
- **Writes.** `guarded_transaction` locks the scope's impersonation row `FOR SHARE` after the account row and refuses if it's ended or expired, which closes the race between a stop and a write already past the event hook. It covers every permission-guarded write, upstream or user app. Writes outside it (notification read state, preferences, digest schedule) rely on the request and event checks, as they act only on the target's own settings. A refused write is never replayed as the real user.

### Starting and stopping

- `POST /dashboard/accounts/:account_slug/impersonation` starts the account kind; `POST /admin/users/:id/impersonation` starts the installation kind. Each runs behind its own pipeline (account access, `:require_superadmin`).
- `DELETE /impersonation` stops either kind. It acts on the real session (`Scope.real_user/1` and the session token), outside `/admin` and outside any account, so it works after the target lost access and while `superadmin?` reads false.
- Start requires `sudo_mode?(user, -10)`, else log in again and return to the page that started it.
- Start and stop broadcast `"disconnect"` on `live_socket_id`, so open tabs reconnect and remount against the row's new state. Installation start redirects to `/dashboard` and stop to `/admin/users`; account start and stop redirect to the account home.
- Logout and password change end the row as `logged_out` before deleting the token. Issuing a new token for the same user (the 7-day reissue, or logging in again) rebinds the row to the new token record with its original expiry; logging in as another user ends it as `logged_out`.
- `LoadAccount` doesn't write `:last_account_id` during an installation impersonation, so the target's visits don't move the operator's default account.
- Both emit `[:goodbase, :impersonation, :start | :stop]` telemetry with the kind and ids, the user app's hook for its own audit trail.

### Denied while impersonating

Checked in the context functions or controllers, not only the UI, for both kinds:

- Creating API keys: a key would outlive the impersonation as the target. `Accounts.create_api_key/2` takes a membership, not a scope, and `ApiKeysLive` is its only caller, so the refusal sits in the page's save event, with the button hidden.
- Starting another impersonation.
- `/admin` (already closed: `superadmin?` is false while impersonating).

For the installation kind, account-less pages act as the target, so these are refused too:

- `/users/settings` and its email-confirmation link, and `POST /users/update-password`.
- `/oauth/authorize` and `/oauth/consent`: an MCP client grant would outlive the impersonation.

These redirect to `/dashboard` with "Unavailable while impersonating." Everything else the target could do is allowed, as the target. Notifications marked read while impersonating are the target's (accepted, as in goodcases).

### UI

- `/admin/users`, a new admin page in `Layouts.admin`, added to `:admin_nav`: search by email, a table of email, accounts count, confirmed and superadmin, and an "Impersonate" row action (hidden on superadmins and yourself) behind a confirm dialog.
- `Layouts.impersonation_chip/1`, in the dashboard top bar and the site-wide top bar when `@current_scope.impersonator` is set: a warning-tinted chip with an eye icon, "jordan@example.com · 42 minutes left" and a ✕ button named "Stop impersonating". Below `sm` it keeps the icon and ✕, and its accessible name says who. Countdown hook is display-only.
- Profile menu shows the target's email (the chip marks the impersonation) and hides Settings.
- The account Users page gets an "Impersonate" row action with an `aria-label` naming the member, behind a confirm dialog.
- Read DESIGN.md before building these.

## Decisions

1. **Superadmins can't be impersonated.** Impersonating one would hand `/admin` to the session under someone else's name.
2. **The permission is `members:impersonate`**, in the existing Members feature.
3. **Admin gets it by default.** New accounts get it from the catalog; a migration grants it to existing accounts' Admin roles with `Authorization.grant_to_template_roles/2`, as `GrantApiKeysManage` did.
4. **The `impersonations` table, the audit log and telemetry are the record.** `GoodBase.Audit` names the person impersonating as the actor and marks the entry with the impersonation; it also records `impersonation.started` and `impersonation.ended`, in the same transaction as the row change. Other records (notifications) name the target; a user app that needs more reads `scope.impersonator`.
5. **Fixed durations**: 60 minutes, and a login within the last 10 minutes to start, for both kinds. Module attributes, not config.

## Testing

- Authorization: each rule above for both kinds, with parity tests between each check and its batched variant.
- Lifecycle: start, stop, expiry, revocation (role loss for the account kind, superadmin flag cleared for the installation kind), logout, one open row under concurrent starts of either kind, a replayed cookie after stop.
- Scope: an account impersonation doesn't reach another account or account-less pages; an installation impersonation reaches all of the target's accounts and the account switcher lists theirs.
- Writes: a `permission_transaction` from a scope whose impersonation ended is refused and changes nothing.
- LiveView: a second tab leaves impersonation after a stop; an event on a page past expiry is not handled.
- Denied actions: API key creation for both kinds; settings, password, email confirmation and OAuth consent for the installation kind; `/admin` while impersonating.
- Verify in the running app with the `verify-goodbase` skill: both start paths, the chip, the target's navigation, stop.
