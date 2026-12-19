// ======================================================================
// send-push v2 - Supabase Edge Function
//
// The one server-side piece Web Push requires: signing outgoing pushes
// with the VAPID *private* key, which must never be shipped to the
// browser.
//
// Called as:
//   POST https://<project-ref>.functions.supabase.co/send-push
//   { "member_id": "...", "title": "...", "body": "...", "url": "...",
//     "kind": "task_assigned", "sent_by": "Aymoon" }          (kind, sent_by optional)
//   { "diagnose": true }   -> reports the server's VAPID setup (no secrets)
//
// v2 changes: every device attempt is written to public.push_log (needs
// SUPABASE_MIGRATION_push_log_and_member_digests.sql) so Settings ->
// Notification Delivery can show who got what and why a push failed.
// Failures other than "subscription gone" are no longer swallowed: the
// push service's status code and message are logged and returned.
// ======================================================================

import { createClient } from 'npm:@supabase/supabase-js@2';
import webpush from 'npm:web-push@3';

const SUPABASE_URL = Deno.env.get('SUPABASE_URL')!;
const SERVICE_ROLE_KEY = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!;
const VAPID_PUBLIC_KEY = Deno.env.get('VAPID_PUBLIC_KEY') || '';
const VAPID_PRIVATE_KEY = Deno.env.get('VAPID_PRIVATE_KEY') || '';
const VAPID_SUBJECT = Deno.env.get('VAPID_SUBJECT') || 'mailto:admin@example.com';

const corsHeaders = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
};

// A bad key used to crash the whole function at start-up with no explanation.
let vapidError = '';
try {
  webpush.setVapidDetails(VAPID_SUBJECT, VAPID_PUBLIC_KEY, VAPID_PRIVATE_KEY);
} catch (e: any) {
  vapidError = String(e?.message || e);
}

function json(obj: unknown, status = 200) {
  return new Response(JSON.stringify(obj), { status, headers: { ...corsHeaders, 'Content-Type': 'application/json' } });
}

function deviceLabel(ua: string): string {
  const u = ua || '';
  let os = 'Device';
  if (/iPhone|iPad|iPod/i.test(u)) os = 'iPhone/iPad';
  else if (/Android/i.test(u)) os = 'Android';
  else if (/Windows/i.test(u)) os = 'Windows';
  else if (/Mac OS X|Macintosh/i.test(u)) os = 'Mac';
  else if (/Linux/i.test(u)) os = 'Linux';
  let br = '';
  if (/Edg\//i.test(u)) br = 'Edge';
  else if (/Firefox|FxiOS/i.test(u)) br = 'Firefox';
  else if (/SamsungBrowser/i.test(u)) br = 'Samsung Internet';
  else if (/Chrome|CriOS/i.test(u)) br = 'Chrome';
  else if (/Safari/i.test(u)) br = 'Safari';
  return br ? os + ' ' + br : os;
}

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: corsHeaders });

  try {
    const input = await req.json();
    const supabase = createClient(SUPABASE_URL, SERVICE_ROLE_KEY);

    // ---- diagnose: is the server set up the way the app expects? ----
    if (input && input.diagnose === true) {
      let subs = -1;
      try {
        const { count } = await supabase.from('push_subscriptions').select('id', { count: 'exact', head: true });
        subs = count ?? 0;
      } catch (_e) { /* ignore */ }
      return json({
        ok: true,
        version: 2,
        vapid_public_key: VAPID_PUBLIC_KEY,
        has_private_key: VAPID_PRIVATE_KEY.length > 0,
        vapid_subject: VAPID_SUBJECT,
        vapid_error: vapidError,
        subscriptions: subs,
      });
    }

    const { member_id, title, body, url, kind, sent_by } = input;
    if (!member_id || !title) return json({ error: 'member_id and title are required' }, 400);
    if (typeof member_id !== 'string' || member_id.length > 100) return json({ error: 'invalid member_id' }, 400);
    if (typeof title !== 'string' || title.length > 200 || (body && (typeof body !== 'string' || body.length > 1000))) {
      return json({ error: 'title/body too long' }, 400);
    }
    const kindStr = typeof kind === 'string' ? kind.slice(0, 60) : null;
    const byStr = typeof sent_by === 'string' ? sent_by.slice(0, 100) : null;

    const { data: member } = await supabase.from('team').select('name').eq('id', member_id).maybeSingle();
    const memberName = member?.name || null;

    const writeLog = async (rows: any[]) => {
      if (!rows.length) return;
      try {
        const { error } = await supabase.from('push_log').insert(rows);
        if (error) console.error('push_log insert failed:', error.message);
      } catch (e) { console.error('push_log insert error:', e); }
    };
    const base = {
      channel: 'push', kind: kindStr, member_id, member_name: memberName,
      title: title.slice(0, 200), body: (body || '').slice(0, 300), sent_by: byStr,
    };

    const { data: subs, error } = await supabase.from('push_subscriptions').select('*').eq('member_id', member_id);
    if (error) throw error;

    if (!subs || subs.length === 0) {
      await writeLog([{ ...base, status: 'no_device', error: 'No device has push turned on for this member' }]);
      return json({ sent: 0, failed: 0, no_device: true, message: 'No subscriptions for this member' });
    }

    if (vapidError) {
      await writeLog(subs.map((s: any) => ({ ...base, device: deviceLabel(s.user_agent), status: 'failed', error: 'Server VAPID setup is broken: ' + vapidError.slice(0, 200) })));
      return json({ sent: 0, failed: subs.length, error: 'vapid_setup', detail: vapidError });
    }

    const payload = JSON.stringify({ title, body: body || '', url: url || '/' });
    const dead: string[] = [];
    const rows: any[] = [];
    const errors: any[] = [];
    let sent = 0;

    await Promise.all(
      subs.map(async (s: any) => {
        const device = deviceLabel(s.user_agent);
        const subscription = { endpoint: s.endpoint, keys: { p256dh: s.p256dh, auth: s.auth } };
        try {
          // urgency high + a real TTL help wake a device in Doze mode.
          // iOS only delivers to a PWA that was "Added to Home Screen" (iOS 16.4+).
          const res: any = await webpush.sendNotification(subscription, payload, { TTL: 86400, urgency: 'high' });
          sent++;
          rows.push({ ...base, device, status: 'sent', http_status: res?.statusCode ?? 201 });
        } catch (err: any) {
          const code = err?.statusCode ?? null;
          const detail = String(err?.body || err?.message || err).slice(0, 240);
          if (code === 404 || code === 410) {
            dead.push(s.endpoint);
            rows.push({ ...base, device, status: 'failed', http_status: code, error: 'Subscription expired - removed. The member must open the app once to re-enable.' });
          } else {
            rows.push({ ...base, device, status: 'failed', http_status: code, error: detail });
          }
          errors.push({ device, status: code, error: detail });
        }
      })
    );

    if (dead.length) await supabase.from('push_subscriptions').delete().in('endpoint', dead);
    await writeLog(rows);

    return json({ sent, failed: subs.length - sent, pruned: dead.length, errors: errors.slice(0, 5) });
  } catch (err: any) {
    console.error('send-push error:', err);
    return json({ error: err?.message || 'Unknown error' }, 500);
  }
});
