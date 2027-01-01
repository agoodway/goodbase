---
paths:
  - "app/apps/goodbase_web/lib/goodbase_web/live/account_users_live.ex"
  - "app/apps/goodbase_web/lib/goodbase_web/live/account_user_form_component.ex"
  - "app/apps/goodbase_web/lib/goodbase_web/live/account_user_roles_component.ex"
  - "app/apps/goodbase/lib/goodbase/accounts.ex"
  - "app/apps/goodbase/lib/goodbase/accounts/**"
---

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

- Baseline state on a fresh `launch`: `$S/sql "select count(*) from users"` prints `1`. Load `BASE_URL`, `DB` and `RUN_DIR` as the [README](./README.md#baseline-preconditions) says.
- Signed in as the owner of `acme-corp`: `$S/sign-in user@example.com` prints `sign-in: signed in as user@example.com`.

This recipe drives the Add user, Edit roles and Remove forms itself, because it proves them. Only the admin in **Owner role** and **Live update** comes from `add-member`.

- **List.** Run `$S/ui goto /dashboard/accounts/acme-corp/users`. `$S/ui text '#account-users-count'` prints `1 user in this account.` and `$S/ui text '#account-users'` contains `user@example.com` and `OWNER`.
- **Open the form.** Run `$S/ui click '#add-account-user'`, which prints a URL ending in `/users/new`. `$S/ui count '#account-user-modal'` prints `1`, `$S/ui count '#account-user-form input[type=checkbox]'` prints `3` (Owner, Admin, Member), and `$S/ui count '#account-user-form input[type=checkbox]:checked'` prints `1`, which is Member: `$S/ui count '#account-user-form >> role=checkbox[name=/^Member /][checked=true]'` prints `1`.
- **Add.** (members.add: success) Run `$S/ui fill '#account-user-form input[type=email]' newperson@example.com`, `$S/ui check '#account-user-form >> role=checkbox[name=/^Admin /]'` and `$S/ui click '#account-user-form >> role=button[name="Add user"]'`, which prints a URL ending in `/users`. `$S/ui text '#flash-info'` prints `User added to account.` and `$S/ui text '#account-users-count'` prints `2 users in this account.` Run `NEW_ID=$($S/sql "select au.id from account_users au join users u on u.id = au.user_id where u.email = 'newperson@example.com'")`. `$S/sql "select r.name from account_user_roles aur join roles r on r.id = aur.role_id where aur.account_user_id = '$NEW_ID' order by r.name"` prints `Admin` and `Member`, one per line, and `$S/ui count "[id^=member-role-$NEW_ID-]"` prints `2`.
- **Email.** `$S/mail newperson@example.com "You've been added to Acme Corp"` prints `subject: You've been added to Acme Corp` first.
- **Duplicate.** (members.add: invalid) Run `$S/ui click '#add-account-user'`, `$S/ui fill '#account-user-form input[type=email]' newperson@example.com` and `$S/ui click '#account-user-form >> role=button[name="Add user"]'`, which prints a URL still ending in `/users/new`. `$S/ui text '#account-user-form'` contains `This user is already a member of the account`, `$S/ui count '#flash-info'` prints `0`, and `$S/sql "select count(*) from account_users au join users u on u.id = au.user_id where u.email = 'newperson@example.com'"` prints `1`. Run `$S/ui press Escape`; `$S/ui count '#account-user-modal'` prints `0`.
- **Edit roles.** Run `$S/ui click 'role=button[name="Actions for newperson@example.com"]'` and `$S/ui click "#edit-roles-$NEW_ID"`, which prints a URL ending in `/users/$NEW_ID/roles`. `$S/ui count '#account-user-roles-modal'` prints `1`, `$S/ui count '#account-user-roles-form input[type=checkbox]'` prints `3` and `$S/ui count '#account-user-roles-form input[type=checkbox]:checked'` prints `2`. Run `$S/ui uncheck '#account-user-roles-form >> role=checkbox[name=/^Admin /]'` and `$S/ui click '#account-user-roles-form button'`, which prints a URL ending in `/users`. `$S/ui text '#flash-info'` prints `Roles updated.`, `$S/ui count "[id^=member-role-$NEW_ID-]"` prints `1`, and the roles query from **Add** prints only `Member`.
- **Owner role.** Run `eval "$($S/add-member second@example.com acme-corp Admin)"`, which ends with the first browser signed out and sets `MEMBERSHIP_ID` to the admin's membership. In the second browser, run `VERIFY_BROWSER=2 $S/sign-in second@example.com` and `VERIFY_BROWSER=2 $S/ui goto /dashboard/accounts/acme-corp/users`. `VERIFY_BROWSER=2 $S/ui count 'role=button[name="Actions for user@example.com"]'` prints `0`: an admin gets no controls on the owner's row. Run `VERIFY_BROWSER=2 $S/ui click 'role=button[name="Actions for newperson@example.com"]'` and `VERIFY_BROWSER=2 $S/ui click "#edit-roles-$NEW_ID"`. `VERIFY_BROWSER=2 $S/ui count '#account-user-roles-form input[type=checkbox]:disabled'` prints `1`, and it is Owner: `VERIFY_BROWSER=2 $S/ui count '#account-user-roles-form label:has-text("Full access to the account") input:disabled'` prints `1`. Run `VERIFY_BROWSER=2 $S/ui press Escape`, which prints a URL ending in `/users`.
- **Live update.** The second browser stays open on the Users page as the admin: `VERIFY_BROWSER=2 $S/ui count '#add-account-user'` prints `1`. In the first browser, run `$S/sign-in user@example.com`, `$S/ui goto /dashboard/accounts/acme-corp/users`, `$S/ui click 'role=button[name="Actions for second@example.com"]'`, `$S/ui click "#edit-roles-$MEMBERSHIP_ID"`, `$S/ui uncheck '#account-user-roles-form >> role=checkbox[name=/^Admin /]'`, `$S/ui check '#account-user-roles-form >> role=checkbox[name=/^Member /]'` and `$S/ui click '#account-user-roles-form button'`. `$S/ui text '#flash-info'` prints `Roles updated.` Without reloading the second browser, `VERIFY_BROWSER=2 $S/ui gone '#add-account-user'` exits 0 and prints nothing, `VERIFY_BROWSER=2 $S/ui count '#add-account-user'` prints `0`, and `VERIFY_BROWSER=2 $S/ui url` still ends in `/dashboard/accounts/acme-corp/users`.
- **Remove.** (members.remove: success) In the first browser, run `$S/ui click 'role=button[name="Actions for newperson@example.com"]'`, `$S/ui click "#remove-$NEW_ID"` and then `$S/ui click 'role=button[name="Remove user"]'`. `$S/ui text '#flash-info'` prints `User removed from account.`, `$S/ui text '#account-users-count'` prints `2 users in this account.` and `$S/sql "select count(*) from account_users where id = '$NEW_ID'"` prints `0`.
- **Plain member.** The second browser is still signed in as `second@example.com`, who now holds only Member. Run `VERIFY_BROWSER=2 $S/ui goto /dashboard/accounts/acme-corp/users`. `VERIFY_BROWSER=2 $S/ui count '#add-account-user'`, `VERIFY_BROWSER=2 $S/ui count '[id^=edit-roles-]'`, `VERIFY_BROWSER=2 $S/ui count '[id^=remove-]'` and `VERIFY_BROWSER=2 $S/ui count 'role=link[name="Roles"]'` each print `0`. `VERIFY_BROWSER=2 $S/ui goto /dashboard/accounts/acme-corp/users/new` prints a URL ending in `/users`, and `VERIFY_BROWSER=2 $S/ui text '#flash-error'` prints `You are not authorized to do that.` `VERIFY_BROWSER=2 $S/ui goto /dashboard/accounts/acme-corp/roles` prints a URL ending in `/dashboard/accounts/acme-corp`, and `VERIFY_BROWSER=2 $S/ui text '#flash-error'` prints `You are not authorized to view this page.`
- **Side effect.** `$S/sql "select u.email, r.name from account_users au join users u on u.id = au.user_id join account_user_roles aur on aur.account_user_id = au.id join roles r on r.id = aur.role_id join accounts a on a.id = au.account_id where a.slug = 'acme-corp' order by u.email"` prints `second@example.com|Member` and `user@example.com|Owner`, one per line.
- **Proof.** After **List**, run `$S/ui snapshot account-users/01-list.aria.txt`. With the form open in **Open the form**, run `$S/ui screenshot account-users/02-add-form.png`. After **Add**, run `$S/ui screenshot account-users/03-added.png`. With the Edit roles modal open, before saving, run `$S/ui screenshot account-users/04-edit-roles.png`. After **Remove**, run `$S/ui screenshot account-users/05-removed.png`. After **Live update**, run `VERIFY_BROWSER=2 $S/ui screenshot account-users/06-live-update.png`. Save the **Side effect** output by running its command again with ` > "$RUN_DIR/account-users/07-memberships.txt"` appended.

## Gotchas

- The sidebar is rendered twice (desktop and mobile), so `role=link[name="Users"]` matches two elements. Go by URL, or narrow the selector. A count of `0` for a sidebar link is still a valid absence check.
- The baseline seed makes `user@example.com` owner of both accounts, so no seeded user is a plain member or an admin. `add-member` makes one with the role you need.
- Role badges print in capitals: `ui text` prints `ADMIN`, while the stored role name is `Admin`.
- A member holds roles, not a single role. A user with no role holds no permissions and cannot open the page.
- The Edit roles link and the Remove link are hidden for members whose roles the signed-in user does not fully hold, and `Remove` is also hidden on the signed-in user's own row.
- A disabled checkbox is not submitted. Saving an edit keeps a ticked role the editor cannot change.
