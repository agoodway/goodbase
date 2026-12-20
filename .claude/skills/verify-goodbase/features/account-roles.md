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

- Baseline state, signed in as `user@example.com` ([log in](./log-in.md)): owner of `acme-corp`, which has the seeded roles Owner, Admin and Member and no custom roles.

- **List.** Run `$S/ui goto /dashboard/accounts/acme-corp/roles`. `$S/ui text '#account-roles'` shows `Owner`, `Admin` and `Member` with descriptions `Full access to the account`, `Manages users and roles` and `Standard access`. The Owner row shows `All` under Permissions. `[id^=role-locked-]` matches one element, on the Owner row.
- **Owner is locked.** On the Owner row there is no `[id^=edit-role-]` or `[id^=delete-role-]` link: `$S/ui count '[id^=edit-role-]'` prints `2` (Admin and Member) and `$S/ui count '[id^=delete-role-]'` prints `2`. Opening `/dashboard/accounts/acme-corp/roles/<owner role id>/edit` directly ends on `/roles` with a flash reading `The Owner role cannot be changed.`
- **Open the form.** Run `$S/ui click '#new-account-role'`. The URL ends in `/roles/new` and `#account-role-modal` is present. `#account-role-form` has a name field, a description field and checkboxes with ids such as `#permission-members-view` and `#permission-roles-manage`, in three groups: `#permissions-members`, `#permissions-roles` and `#permissions-mcp`, which holds `#permission-mcp-connect`.
- **Create.** `$S/ui fill '#account-role-form input[name="role[name]"]' Support`, `$S/ui fill '#account-role-form textarea' 'Answers tickets'`, `$S/ui click '#permission-members-view'`, then `$S/ui click '#account-role-form button'`. The URL returns to `/roles`, the flash reads `Role created.` and a `Support` row shows `0` users and `1` permission.
- **Edit.** Run `$S/ui click '#edit-role-<role id>'` on the new row. The URL ends in `/roles/<role id>/edit`, the name is filled in and the ticked boxes match. Tick `#permission-members-invite`, save, and the flash reads `Role updated.` and the row shows `2` permissions.
- **Validation.** Clear the name and save. The modal stays open with a name error and nothing is stored.
- **Delete.** Run `$S/ui click '#delete-role-<role id>'` on `Support`. The link asks for confirmation in a browser dialog, which `ui click` dismisses, so the row stays. Run `$S/ui accept '#delete-role-<role id>'`. The flash reads `Role deleted.` and the row is gone.
- **Role in use.** Give a role to a member on the [users](./account-users.md) page, then delete it with `$S/ui accept`. The flash reads `This role is still assigned to users.` and the row stays.
- **Escalation.** Signed in as an admin who lacks a permission, that permission's checkbox in `#account-role-form` is disabled, and a role that grants it has no Edit or Delete link for them.
- **View only.** Signed in as a user whose roles grant `roles:view` but not `roles:manage`, the list shows with `$S/ui count '#new-account-role'` printing `0` and no Edit or Delete links. `/roles/new` ends on `/roles` with `You are not authorized to do that.`
- **Side effect.** Check stored roles in the run's database: `select r.name, r.template_key, count(rp.id) from roles r left join role_permissions rp on rp.role_id = r.id join accounts a on a.id = r.account_id where a.slug = 'acme-corp' group by r.id`.
- **Proof.** Snapshot the list, screenshot the open form, the list after create and the list after delete, and save the `text` outputs, into `account-roles/`.

## Gotchas

- The sidebar is rendered twice (desktop and mobile), so `role=link[name="Roles"]` matches two elements. Go by URL, or narrow the selector.
- The baseline seed makes `user@example.com` owner, who holds every permission. Admin- or view-only recipes need a second user with a custom role, created through [register](./register.md) and the [users](./account-users.md) page.
- An admin holds `roles:manage` by default, so edit controls show for a role the admin fully covers. A role that grants a permission the admin lacks, for example one added by a user app, shows no Edit or Delete link for them.
- A role edit carries a version. If the role changed while the form was open, saving shows `This role changed while you were editing. Reopen it and try again.`
- Role names are unique per account, ignoring case.
