-- ======================================================================
-- Fully automatic delivery: member-chosen brief time + self-monitoring
-- Run ONCE in Supabase -> SQL Editor (safe to re-run).
-- Run AFTER SUPABASE_MIGRATION_push_log_and_member_digests.sql.
--
-- 1. Each member can choose WHEN their morning brief / weekly report
--    arrives (inside the allowed sending window). They can NOT switch
--    it off: there is no off value.
-- 2. Every day the server checks itself. If anyone has no device with
--    notifications on, or pushes failed, or the server's own sends got
--    errors, the admins get ONE message listing it. Nothing is sent when
--    all is healthy.
-- 3. Members with no device get an automatic in-app reminder (every 3
--    days) that explains how to turn notifications on.
-- ======================================================================

-- ---- 1. Member-chosen time ---------------------------------------------
create table if not exists public.member_prefs (
  member_id   uuid primary key references public.team(id) on delete cascade,
  brief_hour  smallint check (brief_hour between 0 and 23),   -- NULL = use the admin's default time
  updated_at  timestamptz not null default now()
);
alter table public.member_prefs enable row level security;
drop policy if exists "member_prefs read" on public.member_prefs;
create policy "member_prefs read" on public.member_prefs for select using (true);   -- writes only through the function below

create or replace function public.set_member_brief_hour(p_member_id uuid, p_hour int)
returns jsonb
language plpgsql security definer set search_path = public as $fn$
declare v_start int; v_end int;
begin
  if not exists (select 1 from public.team where id = p_member_id and coalesce(status, 'Active') = 'Active') then
    return jsonb_build_object('ok', false, 'error', 'unknown member');
  end if;
  select start_hour, end_hour into v_start, v_end from public.auto_reminder_settings where id = 1;
  if p_hour is not null and (p_hour < coalesce(v_start, 8) or p_hour >= coalesce(v_end, 20)) then
    return jsonb_build_object('ok', false, 'error', 'outside the allowed sending hours');
  end if;
  insert into public.member_prefs (member_id, brief_hour) values (p_member_id, p_hour)
  on conflict (member_id) do update set brief_hour = excluded.brief_hour, updated_at = now();
  return jsonb_build_object('ok', true);
end;
$fn$;
grant execute on function public.set_member_brief_hour(uuid, int) to anon, authenticated;

-- the hour a given person's digest goes out (their own choice, else the admin's default)
create or replace function public._dg_member_hour(p_member uuid, p_default numeric) returns int
language sql stable security definer set search_path = public as $$
  select coalesce((select brief_hour from public.member_prefs where member_id = p_member), p_default)::int
$$;
revoke all on function public._dg_member_hour(uuid, numeric) from public, anon, authenticated;

-- ---- 2. Morning brief / weekly report: each person at their own hour ------
create or replace function public.run_morning_brief(p_dry_run boolean default false, p_force boolean default false)
returns jsonb
language plpgsql security definer set search_path = public, extensions as $fn$
declare
  cfg jsonb := public._dg_setting('morning_brief');
  v_tz text; v_end int; v_local timestamp; v_today date; v_hour int;
  v_out jsonb := '[]'::jsonb; a record; c jsonb; v_body text; v_msg text;
begin
  select tz, end_hour into v_tz, v_end from public.auto_reminder_settings where id = 1;
  v_local := now() at time zone coalesce(v_tz, 'Africa/Khartoum');
  v_today := v_local::date; v_hour := extract(hour from v_local)::int;

  if not p_force then
    if coalesce((cfg ->> 'enabled')::boolean, false) is not true then return v_out; end if;
    if v_hour >= coalesce(v_end, 20) then return v_out; end if;
  end if;

  for a in select id, name from public._dg_recipients('brief')
  loop
    if not p_force then
      if v_hour < public._dg_member_hour(a.id, public._dg_num(cfg, 'hour', 8)) then continue; end if;   -- not their time yet
      if exists (select 1 from public.digest_log where kind = 'morning_brief' and recipient_id = a.id and ref = v_today::text) then continue; end if;
    end if;
    c := public._dg_content(a.id, 'brief');
    v_body := public._dg_brief_body(a.id, c ->> 'scope', c -> 'sections', v_today);
    if v_body is null then
      v_out := v_out || jsonb_build_array(jsonb_build_object('recipient', a.name, 'skipped', true,
                 'message', '(nothing to send: no matching tasks, or no sections ticked for this person)'));
      continue;
    end if;
    v_msg := case when c ->> 'scope' = 'team' then '☀️ Morning brief: ' else '☀️ Your morning brief: ' end || v_body;
    v_out := v_out || jsonb_build_array(jsonb_build_object('recipient', a.name, 'message', v_msg));
    if p_dry_run then continue; end if;
    begin
      perform public._dg_deliver(a.id, a.name, v_msg, '☀️ Morning brief', v_body, 'morning_brief');
      insert into public.digest_log (kind, recipient_id, recipient_name, ref, message) values ('morning_brief', a.id, a.name, v_today::text, v_msg);
    exception when others then
      raise warning 'morning brief failed for %: %', a.name, sqlerrm;
    end;
  end loop;
  return v_out;
end;
$fn$;
revoke all on function public.run_morning_brief(boolean, boolean) from public, anon, authenticated;

create or replace function public.run_weekly_report(p_dry_run boolean default false, p_force boolean default false)
returns jsonb
language plpgsql security definer set search_path = public, extensions as $fn$
declare
  cfg jsonb := public._dg_setting('weekly_report');
  v_tz text; v_end int; v_local timestamp; v_today date; v_hour int; v_week text;
  v_out jsonb := '[]'::jsonb; a record; c jsonb; v_body text; v_msg text; v_range text;
begin
  select tz, end_hour into v_tz, v_end from public.auto_reminder_settings where id = 1;
  v_local := now() at time zone coalesce(v_tz, 'Africa/Khartoum');
  v_today := v_local::date; v_hour := extract(hour from v_local)::int;
  v_week := date_trunc('week', v_local)::date::text;
  if not p_force then
    if coalesce((cfg ->> 'enabled')::boolean, false) is not true then return v_out; end if;
    if extract(isodow from v_local)::int <> public._dg_num(cfg, 'day', 1)::int then return v_out; end if;
    if v_hour >= coalesce(v_end, 20) then return v_out; end if;
  end if;
  v_range := to_char(v_today - 6, 'Mon DD') || ' - ' || to_char(v_today, 'Mon DD');

  for a in select id, name from public._dg_recipients('weekly')
  loop
    if not p_force then
      if v_hour < public._dg_member_hour(a.id, public._dg_num(cfg, 'hour', 8)) then continue; end if;
      if exists (select 1 from public.digest_log where kind = 'weekly_report' and recipient_id = a.id and ref = v_week) then continue; end if;
    end if;
    c := public._dg_content(a.id, 'weekly');
    v_body := public._dg_weekly_body(a.id, c ->> 'scope', c -> 'sections', v_today);
    if v_body is null then
      v_out := v_out || jsonb_build_array(jsonb_build_object('recipient', a.name, 'skipped', true,
                 'message', '(nothing to send: no sections ticked for this person)'));
      continue;
    end if;
    v_msg := case when c ->> 'scope' = 'team' then '📊 Weekly report (' else '📊 Your week (' end || v_range || '): ' || v_body;
    v_out := v_out || jsonb_build_array(jsonb_build_object('recipient', a.name, 'message', v_msg));
    if p_dry_run then continue; end if;
    begin
      perform public._dg_deliver(a.id, a.name, v_msg, case when c ->> 'scope' = 'team' then '📊 Weekly team report' else '📊 Your weekly report' end, v_range || ': ' || v_body, 'weekly_report');
      insert into public.digest_log (kind, recipient_id, recipient_name, ref, message) values ('weekly_report', a.id, a.name, v_week, v_msg);
    exception when others then
      raise warning 'weekly report failed for %: %', a.name, sqlerrm;
    end;
  end loop;
  return v_out;
end;
$fn$;
revoke all on function public.run_weekly_report(boolean, boolean) from public, anon, authenticated;

-- ---- 3. Daily self-check + automatic "turn on notifications" reminder -----
create or replace function public.run_delivery_watchdog(p_dry_run boolean default false, p_force boolean default false)
returns jsonb
language plpgsql security definer set search_path = public, extensions as $fn$
declare
  v_tz text; v_end int; v_local timestamp; v_today date; v_hour int; v_start_h int;
  v_out jsonb := '[]'::jsonb; a record; m record;
  v_nodev text; v_n_nodev int := 0; v_failed text; v_n_failed int := 0; v_http int := 0; v_http_codes text;
  v_parts text[] := array[]::text[]; v_msg text; v_body text;
  c_nudge constant text := '🔔 Turn on notifications to get your tasks, reminders and daily brief on your phone: open the app, tap "Enable" at the top and allow notifications. On iPhone, first add the app to your Home Screen.';
begin
  select tz, end_hour into v_tz, v_end from public.auto_reminder_settings where id = 1;
  v_local := now() at time zone coalesce(v_tz, 'Africa/Khartoum');
  v_today := v_local::date; v_hour := extract(hour from v_local)::int;
  v_start_h := public._dg_num(public._dg_setting('morning_brief'), 'hour', 8)::int + 1;   -- after the first briefs went out
  if not p_force and (v_hour < v_start_h or v_hour >= coalesce(v_end, 20)) then return v_out; end if;

  -- (a) people with no device: remind them, automatically, every 3 days
  for m in select t.id, t.name from public.team t
            where coalesce(t.status, 'Active') = 'Active'
              and not exists (select 1 from public.push_subscriptions s where s.member_id = t.id)
  loop
    v_n_nodev := v_n_nodev + 1;
    v_nodev := coalesce(v_nodev || ', ', '') || m.name;
    if not p_force and exists (select 1 from public.digest_log where kind = 'enable_nudge' and recipient_id = m.id and sent_at > now() - interval '3 days') then continue; end if;
    v_out := v_out || jsonb_build_array(jsonb_build_object('recipient', m.name, 'message', c_nudge, 'kind', 'enable_nudge'));
    if p_dry_run then continue; end if;
    begin
      insert into public.notifications (to_name, from_name, message, type, task_title, admins_only, read_by)
      select r.to_name, r.from_name, r.message, r.type, r.task_title, r.admins_only, r.read_by
        from jsonb_populate_record(null::public.notifications, jsonb_build_object(
               'to_name', m.name, 'from_name', 'System', 'message', c_nudge, 'type', 'Reminder',
               'task_title', '', 'admins_only', false, 'read_by', '[]'::jsonb)) r;
      insert into public.push_log (channel, kind, member_id, member_name, title, body, status, sent_by)
      values ('app', 'enable_nudge', m.id, m.name, 'Turn on notifications', left(c_nudge, 300), 'recorded', 'System');
      insert into public.digest_log (kind, recipient_id, recipient_name, ref, message) values ('enable_nudge', m.id, m.name, v_today::text, c_nudge);
    exception when others then
      raise warning 'enable nudge failed for %: %', m.name, sqlerrm;
    end;
  end loop;

  -- (b) pushes that failed in the last 24 hours
  select string_agg(x.member_name || ' ' || x.n, ', ' order by x.n desc, x.member_name), coalesce(sum(x.n), 0)::int
    into v_failed, v_n_failed
    from (select coalesce(member_name, '?') as member_name, count(*) as n from public.push_log
           where channel = 'push' and status = 'failed' and created_at > now() - interval '24 hours'
           group by coalesce(member_name, '?')) x;

  -- (c) the server's own sends that never reached the push function
  begin
    select count(*), string_agg(distinct coalesce(status_code::text, 'no answer'), '/')
      into v_http, v_http_codes
      from net._http_response
     where created > now() - interval '24 hours' and (status_code is null or status_code not between 200 and 299);
  exception when others then v_http := 0;
  end;

  if v_n_nodev > 0 then v_parts := v_parts || ('📵 ' || v_n_nodev || ' with no device: ' || v_nodev); end if;
  if v_n_failed > 0 then v_parts := v_parts || ('❌ ' || v_n_failed || ' pushes failed (' || v_failed || ')'); end if;
  if v_http > 0 then v_parts := v_parts || ('⚠️ server sends got HTTP ' || v_http_codes || ' x' || v_http); end if;
  if cardinality(v_parts) = 0 then return v_out;   -- healthy: stay quiet
  end if;
  v_body := array_to_string(v_parts, ' · ');
  v_msg := '🩺 Notification check: ' || v_body;

  for a in select id, name from public.team where access = 'Admin' and coalesce(status, 'Active') = 'Active'
  loop
    if not p_force and exists (select 1 from public.digest_log where kind = 'watchdog' and recipient_id = a.id and ref = v_today::text) then continue; end if;
    v_out := v_out || jsonb_build_array(jsonb_build_object('recipient', a.name, 'message', v_msg, 'kind', 'watchdog'));
    if p_dry_run then continue; end if;
    begin
      perform public._dg_deliver(a.id, a.name, v_msg, '🩺 Notification check', v_body, 'watchdog');
      insert into public.digest_log (kind, recipient_id, recipient_name, ref, message) values ('watchdog', a.id, a.name, v_today::text, v_msg);
    exception when others then
      raise warning 'watchdog failed for %: %', a.name, sqlerrm;
    end;
  end loop;
  return v_out;
end;
$fn$;
revoke all on function public.run_delivery_watchdog(boolean, boolean) from public, anon, authenticated;

do $$ begin perform cron.unschedule('delivery-watchdog'); exception when others then null; end $$;
select cron.schedule('delivery-watchdog', '5,35 * * * *', 'select public.run_delivery_watchdog(false, false);');
