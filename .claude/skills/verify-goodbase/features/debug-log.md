---
paths:
  - "app/apps/goodbase_web/lib/goodbase_web/debug_log/**"
  - "app/apps/goodbase_web/lib/goodbase_web/live/admin/debug_log_live/**"
  - "app/apps/goodbase/lib/goodbase/debug_log.ex"
  - "app/apps/goodbase/lib/goodbase/debug_log/**"
---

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

- Choose `Admin` in the top menu while signed in as a superadmin (`#admin-link`), which opens the debug log, the first admin screen.
- Choose `Admin` in the user menu of the dashboard (`#dashboard-admin-link`), which has no top menu.
- Open `/admin/debug-log`.
- Open `/admin/debug-log/<entry id>` directly, or choose an entry's time in the list.

## Driving it with scripts/ui

Preconditions:

- Baseline state on a fresh `launch`: `$S/sql "select count(*) from debug_log_entries"` prints `0`.
- Signed in as the seed superadmin: `$S/sign-in user@example.com` prints `sign-in: signed in as user@example.com`.

- **Empty list.** Run `$S/ui goto /` and `$S/ui click '#admin-link'`, which prints a URL ending in `/admin/debug-log`. `$S/ui count '#debug-log-empty'` prints `1` and `$S/ui count '#capture-off-notice'` prints `0`.
- **Cause an error.** Run `$S/ui goto /` and `$S/ui post /users/log-in 'user[foo]=bar'`. It prints `status 500`.
- **Entry appears.** Run `$S/ui goto /admin/debug-log`. `$S/ui count '#debug-log-entries tr'` prints `1`, and `$S/ui text '#debug-log-entries tr'` contains `ERROR` and `phoenix.router_dispatch.exception`.
- **Stored row.** `$S/sql "select event, level, data->>'route', data->>'user_id' is not null from debug_log_entries"` prints `phoenix.router_dispatch.exception|error|/users/log-in|t`.
- **Filter that excludes.** Level is the first select in `#debug-log-filters` and Event the second. Run `$S/ui select '#debug-log-filters select >> nth=0' info`. `$S/ui url` ends in `/admin/debug-log?level=eq.info` and `$S/ui count '#debug-log-empty'` prints `1`.
- **Filter that includes.** Run `$S/ui select '#debug-log-filters select >> nth=0' error` and `$S/ui select '#debug-log-filters select >> nth=1' phoenix.router_dispatch.exception`. `$S/ui url` ends in `/admin/debug-log?event=eq.phoenix.router_dispatch.exception&level=eq.error` and `$S/ui count '#debug-log-entries tr'` prints `1`.
- **Filter from the URL.** Run `$S/ui goto '/admin/debug-log?level=eq.info'`. `$S/ui text '#debug-log-filters select >> nth=0 >> option:checked'` prints `info` and `$S/ui count '#debug-log-empty'` prints `1`.
- **Clear.** Run `$S/ui click '#debug-log-filters button[phx-click="clear_all"]'`, which prints a URL ending in `/admin/debug-log`. `$S/ui count '#debug-log-entries tr'` prints `1`.
- **Add a filter.** Run `$S/ui click '#add-filter-trigger'`, `$S/ui click '#add-filter-correlation'`, `$S/ui fill '#filter-value-form-correlation input' nope` and `sleep 1`. `$S/ui url` ends in `/admin/debug-log?correlation=eq.nope` and `$S/ui count '#debug-log-empty'` prints `1`. Run `$S/ui click '#filter-chip-correlation >> role=button[name="Remove filter"]'`, which prints a URL ending in `/admin/debug-log`; `$S/ui count '#debug-log-entries tr'` prints `1`.
- **Unusable filters.** Run `$S/ui goto '/admin/debug-log?level=neq.error&account=eq.0b3c&from=2026-12-01T10:00'`. It prints `status 200`, and `$S/ui count '#debug-log-entries tr'` prints `1`.
- **Open the entry.** Run `$S/ui click '#debug-log-entries tr >> nth=0 >> role=link'`, which prints a URL `BASE_URL/admin/debug-log/` followed by the entry's id. `$S/ui count '#debug-log-entry'` prints `1`, and `$S/ui text '#debug-log-data'` contains `"exception": "MatchError"`, `"method": "POST"`, `"route": "/users/log-in"`, `"source": "request"` and `"user_id"`.
- **Related entries.** Run `$S/ui click '#debug-log-correlation-link'`, which prints a URL containing `/admin/debug-log?correlation=eq.`. `$S/ui count '#debug-log-entries tr'` prints `1`.
- **Missing entry.** `$S/ui goto /admin/debug-log/nope` prints `status 404`.
- **Not a superadmin.** Run `eval "$($S/add-member second@example.com acme-corp Member)"` and `$S/sign-in second@example.com`. Run `$S/ui goto /`; `$S/ui count '#admin-link'` prints `0`. `$S/ui goto /admin/debug-log` prints `status 404`.
- **Signed out.** Run `$S/ui reset` and `$S/ui goto /admin/debug-log`. It prints a URL ending in `/users/log-in`.
- **Proof.** After **Empty list**, run `$S/ui snapshot debug-log/01-empty.aria.txt` and `$S/ui screenshot debug-log/01-empty.png`; after **Entry appears**, the same two commands with `02-entry`; after **Filter that includes**, with `03-filtered`; after **Open the entry**, with `04-entry-page`. Save the **Stored row** output by running its command again with ` > "$RUN_DIR/debug-log/05-row.txt"` appended, and the 404 with `$S/ui goto /admin/debug-log/nope > "$RUN_DIR/debug-log/06-missing.txt"`.

## Gotchas

- The error trigger relies on a defect: `POST /users/log-in` with a `user` map that has neither a token nor a password raises `MatchError`. When that is fixed, `post` stops printing `status 500`; report `debug-log-capture` as failed with that reason and record it under `drift`, so the map gets a new trigger.
- `ui post` needs an app page loaded first, for its CSRF token. `goto /` before it.
- An entry is written just after the response. If the list is empty right after the error, `goto` the list once more before calling it a failure.
- `ui attr` prints `null` for a `<select>`'s value; read the chosen option with `>> option:checked`.
- Entries have no account for this trigger, so the `Account` column shows `—` and the entry page has no `#debug-log-account-link`.
- Each entry's time is a link; the row itself is not clickable. Levels print in capitals in the list (`ERROR`) and in lowercase in the database.
- The add-filter step changes the URL after a 300 ms debounce, which is why it runs `sleep 1` before reading the URL.
- From and To are added from the same menu (`#add-filter-from`, `#add-filter-to`) and open a date picker; choose a day with `$S/ui click '#filter-chip-from [phx-value-date="2026-12-01"]'`.
- More than 50 entries are paged with `#load-more`. This recipe never creates that many.
- In dev, a 404 or 500 renders Phoenix's debug page. Assert the printed status.
- `#capture-off-notice` appears only when the instance runs with `DEBUG_LOG_ENABLED=false`. `launch` does not set it.
