# Account users

Members of an account see who else belongs to it and which roles each holds. Users with the right permissions add a user by email, choose their roles, change a member's roles, and remove other members. Which controls show follows the permissions of the signed-in user's roles.

## Sub-features

- `users-list` shows the account's members with role badges and join date.
- `users-add` adds a user by email with a roles checklist, registering the address when it is new, and emails them.
- `users-roles-checklist` disables a role the user does not fully hold, so only an owner can tick Owner.
- `users-edit-roles` changes the roles of one member from the Edit roles modal.
- `users-live-update` refreshes an open page when someone changes the account's roles, without a reload.
- `users-remove` removes another member; never yourself or the last owner.
- `users-member-view` gives a plain member the list with no controls.

## How to get to it (user POV)

- Choose `Users` in the dashboard sidebar. It shows for anyone who may view members.
- Open `/dashboard/accounts/<account slug>/users` directly.
- Open `/dashboard/accounts/<account slug>/users/new` directly (the add form).
- Open `/dashboard/accounts/<account slug>/users/<membership id>/roles` directly (the Edit roles form), or choose `Edit roles` on a row.

## Driving it with scripts/ui

Preconditions:

- Baseline state, signed in as `user@example.com` ([log in](./log-in.md)): owner of `acme-corp`. A second user, created through [register](./register.md) and added to `acme-corp`, is needed for the add, edit, live-update and plain-member recipes. Create a custom role first with [account roles](./account-roles.md) when a recipe needs one.

- **List.** Run `$S/ui goto /dashboard/accounts/acme-corp/users`. `$S/ui text '#account-users-count'` prints `1 user in this account.` and `$S/ui text '#account-users'` shows `user@example.com` and an `Owner` badge. Badges have ids `member-role-<membership id>-<role id>`.
- **Open the form.** Run `$S/ui click '#add-account-user'`. The URL ends in `/users/new`, `#account-user-modal` is present, and `$S/ui count '#account-user-form input[type=checkbox]'` prints `3` (Owner, Admin, Member). Member is ticked.
- **Add.** `$S/ui fill '#account-user-form input[type=email]' newperson@example.com`, tick Admin with `$S/ui click '#account-user-form label:has-text("Admin") input'`, then `$S/ui click '#account-user-form button'`. The URL returns to `/users`, the flash reads `User added to account.`, the count reads `2 users in this account.` and the row for `newperson@example.com` shows `Member` and `Admin` badges.
- **Email.** `$S/ui goto /dev/mailbox` lists `You've been added to Acme Corp`.
- **Duplicate.** Add the same address again. The form stays open and shows, under the email field, `This user is already a member of the account`. `$S/ui press Escape` closes it.
- **Edit roles.** Run `$S/ui click '#edit-roles-<membership id>'`. The URL ends in `/users/<membership id>/roles`, `#account-user-roles-modal` is present and `#account-user-roles-form` holds one checkbox per role, with the member's roles ticked. Untick one, tick another, and `$S/ui click '#account-user-roles-form button'`. The URL returns to `/users`, the flash reads `Roles updated.` and the badges match.
- **Live update.** Needs a second user, `second@example.com`, registered through [register](./register.md) and added to `acme-corp` with the Admin role (steps above). `ui` drives one browser context, so open the second user's page in a separate context with a short Playwright script over the run's `CDP_PORT`, run in the background: `browser.newContext()` then `newPage()`; `goto` `BASE_URL/users/log-in`, fill `#login_form_magic input[name="user[email]"]` with `second@example.com` and click `Log in with email`; `goto` `BASE_URL/dev/mailbox`, read the `href` of the link containing `/users/log-in/`, `goto` it and click `Log me in only this time`; `goto` `BASE_URL/dashboard/accounts/acme-corp/users`; check `#add-account-user` is present, print `ready`, then `page.waitForSelector('#add-account-user', {state: 'detached', timeout: 10000})` without reloading and print `updated`. When it prints `ready`, run the **Edit roles** steps in `ui` as the owner on `second@example.com`: untick Admin, tick Member, save. The script prints `updated`, which shows the open page lost the Add User control without a reload. Screenshot the second page before and after.
- **Owner role.** Signed in as an admin (the second user above), the Owner checkbox is disabled: `$S/ui attr '#account-user-roles-form label:has-text("Full access to the account") input' disabled` prints an empty line when the attribute is present (it fails when the attribute is absent). An admin has no `Edit roles` link on a row that holds Owner.
- **Remove.** The `Remove` link (`#remove-<membership id>`, only on other members' rows) asks for confirmation in a browser dialog, which `ui click` dismisses. Run `$S/ui accept '#remove-<membership id>'`. The count returns to `1 user in this account.` and the flash reads `User removed from account.`
- **Plain member.** Signed in as a user who holds only Member, `$S/ui count '#add-account-user'`, `$S/ui count '[id^=edit-roles-]'` and `$S/ui count '[id^=remove-]'` all print `0`. `$S/ui goto /dashboard/accounts/acme-corp/users/new` ends on `/users` with `$S/ui text 'role=alert'` containing `You are not authorized to do that.` The `Roles` sidebar link is absent, and `/dashboard/accounts/acme-corp/roles` ends on the account dashboard with `You are not authorized to view this page.`
- **Side effect.** Check memberships in the run's database: `select u.email, r.name from account_users au join users u on u.id = au.user_id join account_user_roles aur on aur.account_user_id = au.id join roles r on r.id = aur.role_id join accounts a on a.id = au.account_id where a.slug = 'acme-corp'`.
- **Proof.** Snapshot the list, screenshot the open add form, the Edit roles modal and the list after each change, and save the `text` outputs, into `account-users/`.

## Gotchas

- The sidebar is rendered twice (desktop and mobile), so `role=link[name="Users"]` matches two elements. Go by URL, or narrow the selector.
- The baseline seed makes `user@example.com` owner of both accounts, so no seeded user is a plain member or an admin. Create a second user and give them the role you need.
- A member holds roles, not a single role. A user with no role holds no permissions and cannot open the page.
- The Edit roles link and the Remove link are hidden for members whose roles the signed-in user does not fully hold, and `Remove` is also hidden on the signed-in user's own row.
- A disabled checkbox is not submitted. Saving an edit keeps a ticked role the editor cannot change.
