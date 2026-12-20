# Debug log

A superadmin reads the events the installation chose to keep: a list with filters, and a page per entry with its data. Out of the box, an unhandled error in a request or LiveView (a 500) is recorded with the route, the exception and the signed-in user. Everyone else is kept out.

## Sub-features

- `debug-log-capture` records an unhandled request error as an entry.
- `debug-log-list` lists entries newest first with time, level, event, account and correlation id.
- `debug-log-filter` narrows the list by event, level, account id, correlation id and time range, kept in the URL.
- `debug-log-show` shows one entry with its data as JSON and links to related entries.
- `debug-log-not-found` answers 404 for an entry that does not exist.
- `debug-log-forbidden` answers 404 to a signed-in user who is not a superadmin, and hides the menu link.
- `debug-log-signed-out` sends a signed-out visitor to the log-in page.

## How to get to it (user POV)

- Choose `Debug log` in the top menu while signed in as a superadmin.
- Choose `Debug log` in the user menu of the dashboard (`#dashboard-debug-log-link`), which has no top menu.
- Open `/admin/debug-log`.
- Open `/admin/debug-log/<entry id>` directly, or choose an entry's time in the list.

## Driving it with scripts/ui

Preconditions:

- Baseline state, signed in as `user@example.com` (password recipe in [log in](./log-in.md)).
- The log holds no entry yet: `psql ... -Atc "select count(*) from debug_log_entries" "$DB"` prints `0`.

- **Empty list.** Run `$S/ui goto /` and `$S/ui click '#debug-log-link'`. The URL ends in `/admin/debug-log`, `$S/ui count '#debug-log-empty'` prints `1`, and `$S/ui count '#capture-off-notice'` prints `0`.
- **Cause an error.** Send a request the app fails on. Run `$S/ui post /users/log-in 'user[foo]=bar'`. It prints `status 500`.
- **Entry appears.** Run `$S/ui goto /admin/debug-log`. `$S/ui count '#debug-log-entries tr'` prints `1`, and `$S/ui text '#debug-log-entries tr'` contains `error` and `phoenix.router_dispatch.exception`.
- **Stored row.** Run `psql ... -Atc "select event, level, data->>'route', data->>'user_id' is not null from debug_log_entries" "$DB"`. It prints `phoenix.router_dispatch.exception|error|/users/log-in|t`.
- **Filter that excludes.** The filters are a LiveFilter bar in `#debug-log-filters`; Level is its first select and Event its second. Run `$S/ui select '#debug-log-filters select >> nth=0' info`. The URL ends in `?level=eq.info` and `$S/ui count '#debug-log-empty'` prints `1`.
- **Filter that includes.** Run `$S/ui select '#debug-log-filters select >> nth=0' error` and `$S/ui select '#debug-log-filters select >> nth=1' phoenix.router_dispatch.exception`. The URL holds `event=eq.phoenix.router_dispatch.exception` and `level=eq.error`, and one row is listed.
- **Filter from the URL.** Run `$S/ui goto '/admin/debug-log?level=eq.info'`. The Level select shows `info` and the empty state is shown.
- **Clear.** Run `$S/ui click '#debug-log-filters button[phx-click="clear_all"]'`. The URL ends in `/admin/debug-log` and the row is back.
- **Add a filter.** Run `$S/ui click '#add-filter-trigger'` and `$S/ui click '#add-filter-correlation'`, then `$S/ui fill '#filter-value-form-correlation input' nope`. Within a second the URL ends in `?correlation=eq.nope` and the empty state is shown. Run `$S/ui click '#filter-chip-correlation >> role=button[name="Remove filter"]'`; the URL ends in `/admin/debug-log` and the row is back.
- **Unusable filters.** Run `$S/ui goto '/admin/debug-log?level=neq.error&account=eq.0b3c&from=2026-12-01T10:00'`. It prints `status 200` and the row is listed.
- **Open the entry.** Run `$S/ui click '#debug-log-entries tr >> nth=0 >> role=link'`. The URL is `/admin/debug-log/<uuid>`, `$S/ui count '#debug-log-entry'` prints `1`, and `$S/ui text '#debug-log-data'` is JSON with `"exception": "MatchError"`, `"method": "POST"`, `"route": "/users/log-in"`, `"source": "request"` and a `"user_id"`.
- **Related entries.** Run `$S/ui click '#debug-log-correlation-link'`. The URL is `/admin/debug-log?correlation=eq.<id>` and the entry is listed.
- **Missing entry.** Run `$S/ui goto /admin/debug-log/nope`. It prints `status 404`.
- **Not a superadmin.** Register and confirm a second user ([register](./register.md)). As that user, `$S/ui goto /` then `$S/ui count '#debug-log-link'` prints `0`, and `$S/ui goto /admin/debug-log` prints `status 404`.
- **Signed out.** Run `$S/ui reset` and `$S/ui goto /admin/debug-log`. The final URL ends in `/users/log-in`.
- **Proof.** Snapshot and screenshot the empty list, the list with the entry, a filtered list, and the entry page, into `debug-log/`. Save the `post` status, the `psql` output, and the 404 statuses as `.txt` files.

## Gotchas

- The error trigger relies on a defect: `POST /users/log-in` with a `user` map that has neither a token nor a password raises `MatchError`. When that is fixed, `post` stops printing `status 500`; report `debug-log-capture` as failed with that reason and record it under `drift`, so the map gets a new trigger.
- `ui post` needs an app page loaded first, for its CSRF token. `goto /` before it.
- An entry is written just after the response. If the list is empty right after the error, `goto` the list once more before calling it a failure.
- Entries have no account for this trigger, so the `Account` column shows `—` and the entry page has no `#debug-log-account-link`.
- Each entry's time is a link; the row itself is not clickable.
- The add-filter step changes the URL after a 300 ms debounce. Read the URL a second after `fill`.
- From and To are added from the same menu (`#add-filter-from`, `#add-filter-to`) and open a date picker; choose a day with `$S/ui click '#filter-chip-from [phx-value-date="2026-12-01"]'`.
- More than 50 entries are paged with `#load-more`. This recipe never creates that many.
- In dev, a 404 or 500 renders Phoenix's debug page. Assert the printed status.
- `#capture-off-notice` appears only when the instance runs with `DEBUG_LOG_ENABLED=false`. `launch` does not set it.
