---
paths:
  - "app/apps/goodbase_web/lib/goodbase_web/live/account_roles_live.ex"
  - "app/apps/goodbase_web/lib/goodbase_web/live/account_role_form_component.ex"
  - "app/apps/goodbase/lib/goodbase/authorization.ex"
  - "app/apps/goodbase/lib/goodbase/authorization/**"
---

# Account roles

Members with the right permissions see the roles of an account and what each grants. Users who manage roles create, edit and delete custom roles by ticking permissions. The Owner role is locked and cannot be changed.

## Sub-features

- `roles-list` shows each role with description, user count and permission count; Owner shows `All` and a lock.
- `roles-create` creates a role from a name, a description and a permissions checklist grouped by feature.
- `roles-edit` changes a role's name, description and permissions.
- `roles-delete` deletes a role no one holds.
- `roles-owner-locked` offers no Edit or Delete on Owner.
- `roles-escalation` disables a permission the editor does not hold, and hides Edit and Delete on a role the editor does not fully cover.
- `roles-view-only` gives a user who may view roles but not manage them the list with no controls.

## How to get to it (user POV)

- Choose `Roles` in the dashboard sidebar. It shows for anyone who holds `roles:view`.
- Open `/dashboard/accounts/<account slug>/roles` directly.
- Open `/dashboard/accounts/<account slug>/roles/new` directly (the new role form).
- Open `/dashboard/accounts/<account slug>/roles/<role id>/edit` directly (the edit form).

## Driving it with scripts/ui

Preconditions:

- Baseline state on a fresh `launch`: `$S/sql "select count(*) from roles r join accounts a on a.id = r.account_id where a.slug = 'acme-corp'"` prints `3` (Owner, Admin and Member, no custom roles).
- Signed in as the owner of `acme-corp`: `$S/sign-in user@example.com` prints `sign-in: signed in as user@example.com`.

- **List.** Run `$S/ui goto /dashboard/accounts/acme-corp/roles`. `$S/ui text '#account-roles'` contains `Full access to the account`, `Manages users and roles` and `Standard access`. Run `OWNER=$($S/sql "select r.id from roles r join accounts a on a.id = r.account_id where a.slug = 'acme-corp' and r.name = 'Owner'")`. `$S/ui text "#roles-$OWNER"` contains `All`, and `$S/ui count '[id^=role-locked-]'` and `$S/ui count "#role-locked-$OWNER"` each print `1`.
- **Owner is locked.** `$S/ui count "#edit-role-$OWNER"` and `$S/ui count "#delete-role-$OWNER"` each print `0`, while `$S/ui count '[id^=edit-role-]'` and `$S/ui count '[id^=delete-role-]'` each print `2` (Admin and Member). Run `$S/ui goto "/dashboard/accounts/acme-corp/roles/$OWNER/edit"`. It prints a URL ending in `/roles`, and `$S/ui text '#flash-error'` prints `The Owner role cannot be changed.`
- **Open the form.** Run `$S/ui click '#new-account-role'`, which prints a URL ending in `/roles/new`. `$S/ui count '#account-role-modal'`, `$S/ui count '#permissions-members'`, `$S/ui count '#permissions-roles'`, `$S/ui count '#permissions-mcp'` and `$S/ui count '#permission-mcp-connect'` each print `1`.
- **Create.** Run `$S/ui fill '#account-role-form input[name="role[name]"]' Support`, `$S/ui fill '#account-role-form textarea' 'Answers tickets'`, `$S/ui check '#permission-members-view'` and `$S/ui click '#account-role-form button'`, which prints a URL ending in `/roles`. `$S/ui text '#flash-info'` prints `Role created.` Run `SUPPORT=$($S/sql "select r.id from roles r join accounts a on a.id = r.account_id where a.slug = 'acme-corp' and r.name = 'Support'")`. `$S/sql "select count(*) from role_permissions where role_id = '$SUPPORT'"` prints `1`, and `$S/ui text "#roles-$SUPPORT"` contains `Answers tickets`.
- **Edit.** Run `$S/ui click "#edit-role-$SUPPORT"`, which prints a URL ending in `/roles/$SUPPORT/edit`. `$S/ui attr '#account-role-form input[name="role[name]"]' value` prints `Support` and `$S/ui count '#account-role-form input[type=checkbox]:checked'` prints `1`. Run `$S/ui check '#permission-members-invite'` and `$S/ui click '#account-role-form button'`. `$S/ui text '#flash-info'` prints `Role updated.` and `$S/sql "select string_agg(permission, ',' order by permission) from role_permissions where role_id = '$SUPPORT'"` prints `members:invite,members:view`.
- **Validation.** Run `$S/ui click "#edit-role-$SUPPORT"`, `$S/ui fill '#account-role-form input[name="role[name]"]' ''` and `$S/ui click '#account-role-form button'`. `$S/ui count '#account-role-modal'` prints `1`, `$S/ui text '#account-role-form'` contains `can't be blank`, and `$S/sql "select name from roles where id = '$SUPPORT'"` prints `Support`. Run `$S/ui press Escape`.
- **Delete.** Run `$S/ui click "#delete-role-$SUPPORT"`. `$S/ui text '#confirm-delete-role'` contains `Delete Support?`. Run `$S/ui click 'role=button[name="Delete role"]'`. `$S/ui text '#flash-info'` prints `Role deleted.`, `$S/ui count "#roles-$SUPPORT"` prints `0` and `$S/sql "select count(*) from roles where id = '$SUPPORT'"` prints `0`.
- **Roles for the next steps.** Make a `Viewer` role: run `$S/ui click '#new-account-role'`, `$S/ui fill '#account-role-form input[name="role[name]"]' Viewer`, `$S/ui check '#permission-members-view'`, `$S/ui check '#permission-roles-view'` and `$S/ui click '#account-role-form button'`. Make a `Lockers` role, which grants a permission Admin lacks: run `$S/ui click '#new-account-role'`, `$S/ui fill '#account-role-form input[name="role[name]"]' Lockers`, `$S/ui check '#permission-members-lock'` and `$S/ui click '#account-role-form button'`. After each, `$S/ui text '#flash-info'` prints `Role created.` Run `VIEWER=$($S/sql "select r.id from roles r join accounts a on a.id = r.account_id where a.slug = 'acme-corp' and r.name = 'Viewer'")` and `LOCKERS=$($S/sql "select r.id from roles r join accounts a on a.id = r.account_id where a.slug = 'acme-corp' and r.name = 'Lockers'")`.
- **Role in use.** Run `eval "$($S/add-member viewer@example.com acme-corp Viewer)"`, then `$S/sign-in user@example.com` and `$S/ui goto /dashboard/accounts/acme-corp/roles`. Run `$S/ui click "#delete-role-$VIEWER"` and `$S/ui click 'role=button[name="Delete role"]'`. `$S/ui text '#flash-error'` prints `This role is still assigned to users.`, `$S/ui count '#flash-info'` prints `0` and `$S/ui count "#roles-$VIEWER"` prints `1`.
- **View only.** Run `$S/sign-in viewer@example.com` and `$S/ui goto /dashboard/accounts/acme-corp/roles`, which prints a URL ending in `/roles`. `$S/ui count '#new-account-role'`, `$S/ui count '[id^=edit-role-]'` and `$S/ui count '[id^=delete-role-]'` each print `0`. Run `$S/ui goto /dashboard/accounts/acme-corp/roles/new`. It prints a URL ending in `/roles`, and `$S/ui text '#flash-error'` prints `You are not authorized to do that.`
- **Escalation.** Run `eval "$($S/add-member admin@example.com acme-corp Admin)"`, `$S/sign-in admin@example.com` and `$S/ui goto /dashboard/accounts/acme-corp/roles`. `$S/ui count "#edit-role-$LOCKERS"` and `$S/ui count "#delete-role-$LOCKERS"` each print `0`, while `$S/ui count "#edit-role-$VIEWER"` prints `1`. Run `$S/ui click '#new-account-role'`. `$S/ui count '#permission-members-lock:disabled'` prints `1` and `$S/ui count '#permission-members-view:disabled'` prints `0`.
- **Side effect.** `$S/sql "select r.name, count(rp.id) from roles r left join role_permissions rp on rp.role_id = r.id join accounts a on a.id = r.account_id where a.slug = 'acme-corp' group by r.name order by r.name"` prints `Admin|19`, `Lockers|1`, `Member|8`, `Owner|0` and `Viewer|2`, one per line.
- **Proof.** After **List**, run `$S/ui snapshot account-roles/01-list.aria.txt`. With the form open in **Open the form**, run `$S/ui screenshot account-roles/02-form.png`. After **Create**, run `$S/ui screenshot account-roles/03-created.png`; after **Delete**, `$S/ui screenshot account-roles/04-deleted.png`. Save the **Side effect** output by running its command again with ` > "$RUN_DIR/account-roles/05-roles.txt"` appended.

## Gotchas

- The sidebar is rendered twice (desktop and mobile), so `role=link[name="Roles"]` matches two elements. Go by URL, or narrow the selector.
- The baseline seed makes `user@example.com` owner, who holds every permission. An admin or a view-only person comes from `add-member`, with a role that exists in the account.
- Delete opens an in-page `Delete role` dialog, not a browser confirm dialog, so `ui click` its `Delete role` button; `ui accept` fails there.
- The Owner role stores no permissions; it holds them all, so `role_permissions` has no rows for it.
- An admin holds `roles:manage` by default, so edit controls show for a role the admin fully covers. A role that grants a permission the admin lacks, for example one added by a user app, shows no Edit or Delete link for them.
- A role edit carries a version. If the role changed while the form was open, saving shows `This role changed while you were editing. Reopen it and try again.`
- Role names are unique per account, ignoring case.
