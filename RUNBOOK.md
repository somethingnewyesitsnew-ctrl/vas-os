# Runbook: "notifications stopped"

Work top to bottom. Stop at the first step that explains it.

## 0. Look first
Settings -> **Notification Delivery**. The top lines say in plain words what
is wrong. The table shows who has a device and each person's last push result.
The log shows every send with the reason a push failed.

## 1. Top line is red: "key mismatch" / "VAPID setup error"
Cause: the server secrets do not match the app's key.
Fix: Supabase -> Edge Functions -> Secrets. `VAPID_PUBLIC_KEY` must equal the
key in `js/01-push-notifications.js`; `VAPID_PRIVATE_KEY` must be its matching
private key. If you lost the private key, generate a new pair, put the new
public key in the app, deploy, set both secrets, then run
`delete from public.push_subscriptions;` and have everyone reopen the app.

## 2. Top line says "OLD version" or "not deployed"
Paste `supabase/functions/send-push/index.ts` into Edge Functions -> send-push
and deploy.

## 3. "Rejected the app's key (401/403)"
The function's Verify JWT setting or the anon key in the app is wrong. The key
in the app must be this project's anon key.

## 4. Server sends got errors (warning in the delivery card, or the daily admin message)
The database calls the function through `net.http_post` inside `_dg_deliver`
(and the reminders function). Check the function URL and the anon key written
inside those SQL functions. `select public.push_server_health();` shows the
status codes of the last 6 hours.

## 5. One person gets nothing
- Table shows **0 devices**: they never tapped Enable, or revoked permission.
  They open the app and tap Enable. iPhone: add to the Home Screen first and
  open from the icon.
- Table shows a device but the last push **failed with 404/410**: the
  registration expired and was removed. They reopen the app once.
- Failed with **403**: key mismatch (step 1) or a placeholder `VAPID_SUBJECT`
  (set it to `mailto:` + a real email).
- Press **Test** next to their name to confirm after the fix.

## 6. Digests (brief / weekly) not arriving
- Settings -> Automatic Digests: is it switched on? Is the person ticked in
  Who Gets What? Are sections ticked in What Each Person Gets?
- 👁 Preview shows what each person would get. "Skipped" means nothing matched.
- Their chosen time (the 🕒 box) may be later than now. It sends once per day.
- Cron running? `select jobname, schedule, active from cron.job;` and
  `select * from cron.job_run_details order by start_time desc limit 20;`

## 7. After any fix
Press Test for one person, then watch the delivery log for "Sent".
