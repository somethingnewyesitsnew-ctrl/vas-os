# Digital Plus OS (VAS OS)

Team operations app for I&S Group: tasks, projects, team, reminders, meetings,
reports. A static web app (PWA) that talks to Supabase. No build step, no
bundler: open `material.html` and it runs.

Current version: see `APP_VERSION` in `js/00-core-preamble.js`.

## 1. How it fits together

```
 Phone / desktop browser (PWA)  <---->  Supabase (project "VAS OS")
   material.html + js/*.js                 Postgres tables + RPC functions
   service worker (sw.js)                  pg_cron jobs (the automatic part)
            |                              Edge Function: send-push
            +--- Web Push <--- push service (Google / Apple / Mozilla)
```

- **App:** `material.html` loads `js/00-...` to `js/29-...` then
  `js/material-overrides.js`, in that order. Order matters: later files
  patch earlier ones. All functions are globals (no modules).
- **Data:** the app reads and writes through Supabase helpers
  (`js/03-supabase-helpers.js`: `sbQ` to read a table, `sbRpc` to call a
  database function). Writes that must be controlled go through RPC
  functions, for example `verify_login`, `upsert_member`,
  `set_member_push_state`, `set_member_brief_hour`.
- **Automatic work runs in the database, not in the browser.** pg_cron jobs
  call SQL functions which write in-app notifications and call the
  `send-push` Edge Function for phone/desktop pushes.

## 2. Notifications in one picture

```
event in the app (task assigned, etc.)  -> notifyTG() in js/00 + js/07
        -> in-app row in `notifications` + sendPushToMember() in js/01
cron jobs (server)                      -> SQL _dg_deliver()
        -> in-app row in `notifications` + POST to send-push
send-push (Edge Function)               -> signs with the VAPID private key,
        -> sends to every row of `push_subscriptions` for that member
        -> writes one row per device to `push_log` (sent / failed / no_device)
```

Everyone gets the in-app copy even if push is broken. Push needs a device that
opened the app, allowed notifications and registered (rows in
`push_subscriptions`). iPhone only works from the Home Screen icon.

## 3. Automatic jobs (pg_cron)

| Job | Runs | What it does |
|---|---|---|
| `auto-task-reminders` | every 15 min | task check-ins inside the allowed hours |
| `digest-morning-brief` | every 15 min | each person's own morning brief, at their chosen hour |
| `digest-weekly-report` | every 15 min | each person's weekly report, on the set day, at their hour |
| `delivery-watchdog` | :05 and :35 hourly | daily self-check for admins; reminds people with no device (every 3 days) |
| `prune-push-log` | daily 03:17 | deletes delivery-log rows older than 30 days |

Each person is sent at most once per day / week (dedupe in `digest_log`).
Members can move their own time (`member_prefs.brief_hour`) but cannot turn the
digests off.

## 4. Database (what lives where)

- `team` (members; read only through RPC/view, not directly), `tasks`,
  `notifications`, `push_subscriptions` (one row per device).
- `app_settings` (key/value). Keys: `morning_brief`, `weekly_report`,
  `escalation`, `recipient_access` (Who Gets What), `digest_content`
  (What Each Person Gets), `login_reminder_days`, `workload_warning`,
  `service_test_areas`.
- `auto_reminder_settings` (timezone and the sending window),
  `digest_log` (what each digest sent), `auto_reminder_log`,
  `login_reminders`.
- `push_log` (delivery log: who got what, per device, and why a push failed),
  `member_prefs` (each member's chosen brief hour).

## 5. Setting it up from nothing

1. Create the Supabase project. Enable the `pg_cron` and `pg_net` extensions.
2. Run the SQL files in the repo root in the SQL Editor. Start with
   `SUPABASE_MIGRATION.sql`, then the rest. The digest chain must be in this
   exact order:
   1. `SUPABASE_MIGRATION_server_digests.sql`
   2. `SUPABASE_MIGRATION_push_log_and_member_digests.sql`
   3. `SUPABASE_MIGRATION_automation_and_member_times.sql`
   4. `SUPABASE_MIGRATION_fix_coassignees.sql`
   All files are safe to re-run.
3. Generate a VAPID key pair (`npx web-push generate-vapid-keys`).
   Put the **public** key in `VAPID_PUBLIC_KEY` in `js/01-push-notifications.js`.
   Never commit the **private** key.
4. Supabase -> Edge Functions -> Secrets: set `VAPID_PUBLIC_KEY` (same as the
   app), `VAPID_PRIVATE_KEY`, `VAPID_SUBJECT` (`mailto:` + a real email).
5. Deploy `supabase/functions/send-push/index.ts` (paste into the dashboard;
   keep the file plain ASCII). See `supabase/functions/send-push/README.md`.
6. Deploy the app (section 6), open it on each device, tap **Enable**.
7. Settings -> Notification Delivery: the top line must be green.

## 6. Deploying a new version (checklist, in this order)

1. Run any new `SUPABASE_MIGRATION_*.sql` first, before the app code.
2. Run the tests (section 7). All must pass.
3. Bump `APP_VERSION` in `js/00-core-preamble.js` and the cache version in `sw.js`.
4. Build the hosting package: `bash scripts/build-package.sh`. It checks that
   no GitHub reference ends up in the shipped files.
5. Upload the contents of the zip to the server, replacing the current files.
6. Reload the app on a device and confirm the version number changed.

Changing the push keys is separate: update the secrets, update the key in the
app, run `delete from public.push_subscriptions;`, and have everyone open the
app once.

## 7. Tests

```
python3 tests/wiring-check.py .        # every button points at a real function
node tests/runtime-harness.js .        # loads all modules, renders every page
node tests/feature-tests-v4.4.js .     # feature tests
python3 tests/sql/*.py                 # SQL logic against a local Postgres
```
Details in `tests/README.md`.

## 8. Known limits (read before adding features)

- The app uses Supabase's public key plus its own login check. Anyone holding
  that key can call the same RPC functions and public tables. Real
  per-user login is the proper fix.
- `push_subscriptions` is open to anyone with the key (read, add, delete).
- `push_log`, `digest_preview` expose notification text to anyone with the key.
- `send-push` accepts calls from anyone with the public key.
- `js/material-overrides.js` patches earlier modules. Prefer fixing the
  original function when you touch one.

## 9. If notifications stop

See `RUNBOOK.md`.
