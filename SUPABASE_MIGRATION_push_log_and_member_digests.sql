-- ======================================================================
-- Delivery log + per-member Morning Brief / Weekly Report
-- Run ONCE in Supabase -> SQL Editor (safe to re-run).
--
-- Requires the earlier migrations (server_digests, app_settings).
-- Deploy the NEW supabase/functions/send-push/index.ts as well: it writes
-- one row per device into push_log, which Settings -> Notification Delivery
-- shows (who got what, who failed and why).
-- ======================================================================

-- ---- 1. Delivery log --------------------------------------------------
create table if not exists public.push_log (
  id           uuid primary key default gen_random_uuid(),
  created_at   timestamptz not null default now(),
  channel      text not null default 'push',   -- push = phone/desktop notification, app = in-app bell
  kind         text,                           -- event type or digest name
  member_id    uuid,
  member_name  text,
  title        text,
  body         text,
  device       text,                           -- e.g. "Android Chrome"
  status       text not null,                  -- sent | failed | no_device | recorded
  http_status  int,
  error        text,
  sent_by      text
);
create index if not exists push_log_created_idx on public.push_log (created_at desc);
create index if not exists push_log_member_idx  on public.push_log (member_id, created_at desc);
alter table public.push_log enable row level security;
drop policy if exists "push_log read" on public.push_log;
create policy "push_log read" on public.push_log for select using (true);   -- only the server writes

create or replace function public.prune_push_log() returns void
language sql security definer set search_path = public as $$
  delete from public.push_log where created_at < now() - interval '30 days'
$$;
revoke all on function public.prune_push_log() from public, anon, authenticated;
do $$ begin perform cron.unschedule('prune-push-log'); exception when others then null; end $$;
select cron.schedule('prune-push-log', '17 3 * * *', 'select public.prune_push_log();');

-- ---- 2. Did the server's calls to send-push reach it? -------------------
-- pg_net keeps the answers of the last few hours. A 401/404/500 here means
-- the digests and reminders never reached the push function at all.
create or replace function public.push_server_health() returns jsonb
language plpgsql security definer set search_path = public, extensions as $fn$
declare v jsonb;
begin
  select coalesce(jsonb_agg(x), '[]'::jsonb) into v from (
    select r.status_code, count(*) as n, max(r.created) as last_at,
           max(left(coalesce(r.content, r.error_msg, ''), 160)) as sample
      from net._http_response r
     where r.created > now() - interval '6 hours'
     group by r.status_code
     order by max(r.created) desc
  ) x;
  return jsonb_build_object('ok', true, 'responses', v);
exception when others then
  return jsonb_build_object('ok', false, 'error', sqlerrm);
end;
$fn$;
grant execute on function public.push_server_health() to anon, authenticated;

-- ---- 3. Per-member content --------------------------------------------
-- app_settings key digest_content =
--   { people: { <member id>: { brief:  { scope: 'mine'|'team', sections: {overdue,today,review,help,idle} },
--                              weekly: { scope: 'mine'|'team', sections: {summary,top,attn} } } } }
-- Not set for a member -> Admins get the whole-team digest (as before),
-- everyone else gets only their own tasks.
create or replace function public._dg_content(p_member uuid, p_kind text) returns jsonb
language plpgsql stable security definer set search_path = public as $fn$
declare mine jsonb; v_admin boolean;
begin
  select value #> array['people', p_member::text, p_kind] into mine
    from public.app_settings where key = 'digest_content';
  if mine is not null and jsonb_typeof(mine) = 'object' then
    return jsonb_build_object(
      'scope', case when mine ->> 'scope' = 'team' then 'team' else 'mine' end,
      'sections', coalesce((select jsonb_agg(e.k) from jsonb_each(coalesce(mine -> 'sections', '{}'::jsonb)) e(k, v)
                             where e.v = 'true'::jsonb), '[]'::jsonb));
  end if;
  select (access = 'Admin') into v_admin from public.team where id = p_member;
  if coalesce(v_admin, false) then
    return jsonb_build_object('scope', 'team', 'sections',
      case when p_kind = 'brief' then '["overdue","today","review","help","idle"]'::jsonb else '["summary","top","attn"]'::jsonb end);
  end if;
  return jsonb_build_object('scope', 'mine', 'sections',
    case when p_kind = 'brief' then '["overdue","today","review","help"]'::jsonb else '["summary"]'::jsonb end);
end;
$fn$;
revoke all on function public._dg_content(uuid, text) from public, anon, authenticated;

-- one brief for one person (NULL = nothing worth sending)
create or replace function public._dg_brief_body(p_member uuid, p_scope text, p_sections jsonb, p_today date) returns text
language plpgsql stable security definer set search_path = public as $fn$
declare
  team_wide boolean := (p_scope = 'team');
  n_over int := 0; n_today int := 0; n_review int := 0; n_help int := 0; n_idle int := 0;
  v_top text; v_idle text; v_review_h numeric; v_days int; v_parts text[] := array[]::text[];
begin
  if jsonb_array_length(p_sections) = 0 then return null; end if;

  if p_sections ? 'overdue' then
    select count(*) into n_over from public.tasks t
     where coalesce(t.status,'') not in ('Done','Cancelled') and public._dg_due(t.due::text) < p_today
       and (team_wide or t.assigned_to::text = p_member::text);
    select string_agg(format('"%s" (%s, %sd)', x.title, coalesce(x.who, 'unassigned'), p_today - x.d), ', ' order by x.d) into v_top
      from (select t.title, m.name as who, public._dg_due(t.due::text) as d
              from public.tasks t left join public.team m on m.id::text = t.assigned_to::text
             where coalesce(t.status,'') not in ('Done','Cancelled') and public._dg_due(t.due::text) < p_today
               and (team_wide or t.assigned_to::text = p_member::text)
             order by public._dg_due(t.due::text) limit 3) x;
  end if;
  if p_sections ? 'today' then
    select count(*) into n_today from public.tasks t
     where coalesce(t.status,'') not in ('Done','Cancelled') and public._dg_due(t.due::text) = p_today
       and (team_wide or t.assigned_to::text = p_member::text);
  end if;
  if p_sections ? 'review' then
    select count(*), max(extract(epoch from (now() - t.ts_submitted)) / 3600) into n_review, v_review_h
      from public.tasks t where t.status = 'Pending Review'
       and (team_wide or t.reviewer::text = p_member::text);
  end if;
  if p_sections ? 'help' then
    select count(*) into n_help from public.tasks t where t.status = 'Pending Help'
       and (team_wide or t.assigned_to::text = p_member::text);
  end if;
  if team_wide and p_sections ? 'idle' then
    select coalesce((select (value #>> '{}')::numeric from public.app_settings where key = 'login_reminder_days'), 3)::int into v_days;
    select string_agg(i.name, ', ' order by i.since) into v_idle
      from (select name, coalesce(last_login, created_at) as since from public.team
             where coalesce(status,'Active') = 'Active' and coalesce(last_login, created_at) < now() - make_interval(days => v_days)
             order by coalesce(last_login, created_at) limit 3) i;
    select count(*) into n_idle from public.team
     where coalesce(status,'Active') = 'Active' and coalesce(last_login, created_at) < now() - make_interval(days => v_days);
  end if;

  if n_over   > 0 then v_parts := v_parts || ('🚨 ' || n_over || ' overdue' || case when v_top is not null then ' - oldest: ' || v_top else '' end); end if;
  if n_today  > 0 then v_parts := v_parts || ('⏰ ' || n_today || ' due today'); end if;
  if n_review > 0 then v_parts := v_parts || ('🔍 ' || n_review || ' waiting for review' || case when v_review_h >= 24 then ' (oldest ' || round(v_review_h / 24) || 'd)' else '' end); end if;
  if n_help   > 0 then v_parts := v_parts || ('🆘 ' || n_help || ' need help'); end if;
  if n_idle   > 0 then v_parts := v_parts || ('👤 ' || n_idle || ' not logged in for ' || v_days || '+ days' || case when v_idle is not null then ' (' || v_idle || case when n_idle > 3 then ', ...' else '' end || ')' else '' end); end if;

  if cardinality(v_parts) = 0 then
    -- the whole-team brief always says "all clear"; a personal one stays quiet when there is nothing for that person
    return case when team_wide then '✅ nothing overdue or waiting today' else null end;
  end if;
  return array_to_string(v_parts, ' · ');
end;
$fn$;
revoke all on function public._dg_brief_body(uuid, text, jsonb, date) from public, anon, authenticated;

create or replace function public._dg_weekly_body(p_member uuid, p_scope text, p_sections jsonb, p_today date) returns text
language plpgsql stable security definer set search_path = public as $fn$
declare
  team_wide boolean := (p_scope = 'team');
  v_since timestamptz := now() - interval '7 days';
  n_created int; n_done int; n_open int; n_over int;
  v_top text; v_attn text; v_msg text;
begin
  if jsonb_array_length(p_sections) = 0 then return null; end if;

  select count(*) into n_created from public.tasks t where t.created_at >= v_since
     and (team_wide or t.assigned_to::text = p_member::text);
  select count(*) into n_done from public.tasks t where t.status = 'Done' and t.ts_reviewed >= v_since
     and (team_wide or t.assigned_to::text = p_member::text);
  select count(*) into n_open from public.tasks t where coalesce(t.status,'') not in ('Done','Cancelled')
     and (team_wide or t.assigned_to::text = p_member::text);
  select count(*) into n_over from public.tasks t where coalesce(t.status,'') not in ('Done','Cancelled') and public._dg_due(t.due::text) < p_today
     and (team_wide or t.assigned_to::text = p_member::text);

  if team_wide and p_sections ? 'top' then
    select string_agg(format('%s %s', s.name, s.done), ', ' order by s.done desc, s.name) into v_top
      from (select m.name, count(*) as done from public.tasks t join public.team m on m.id::text = t.assigned_to::text
             where t.status = 'Done' and t.ts_reviewed >= v_since and coalesce(m.status,'Active') = 'Active'
             group by m.name order by count(*) desc, m.name limit 3) s;
  end if;
  if team_wide and p_sections ? 'attn' then
    select string_agg(format('%s %s', s.name, s.late), ', ' order by s.late desc, s.name) into v_attn
      from (select m.name, count(*) as late from public.tasks t join public.team m on m.id::text = t.assigned_to::text
             where coalesce(t.status,'') not in ('Done','Cancelled') and public._dg_due(t.due::text) < p_today and coalesce(m.status,'Active') = 'Active'
             group by m.name order by count(*) desc, m.name limit 3) s;
  end if;

  if p_sections ? 'summary' then
    v_msg := n_done || ' done · ' || n_created || ' created · ' || n_open || ' open · ' || n_over || ' overdue';
  end if;
  if v_top is not null then v_msg := coalesce(v_msg || ' · ', '') || '🏆 Done: ' || v_top; end if;
  if v_attn is not null then v_msg := coalesce(v_msg || ' · ', '') || '⚠️ Overdue: ' || v_attn; end if;
  return v_msg;
end;
$fn$;
revoke all on function public._dg_weekly_body(uuid, text, jsonb, date) from public, anon, authenticated;

-- ---- 4. Delivery: in-app + push, and write the log ----------------------
-- Replaces the old 5-argument version (the new one has an optional 6th argument).
drop function if exists public._dg_deliver(uuid, text, text, text, text);
create or replace function public._dg_deliver(p_member_id uuid, p_member_name text, p_message text, p_push_title text, p_push_body text, p_kind text default null)
returns void
language plpgsql security definer set search_path = public, extensions as $fn$
declare
  c_url constant text := 'https://duglbebwhtuijnduwmvz.supabase.co/functions/v1/send-push';
  c_key constant text := 'eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJzdXBhYmFzZSIsInJlZiI6ImR1Z2xiZWJ3aHR1aWpuZHV3bXZ6Iiwicm9sZSI6ImFub24iLCJpYXQiOjE3NzU5MzQ1NjgsImV4cCI6MjA5MTUxMDU2OH0.0VFefKrp6Zzp9FbvJybzTwxQfK1nCRa8N_ncJrd9xws';
  v_kind text := coalesce(p_kind, 'digest');
begin
  insert into public.notifications (to_name, from_name, message, type, task_title, admins_only, read_by)
  select r.to_name, r.from_name, r.message, r.type, r.task_title, r.admins_only, r.read_by
    from jsonb_populate_record(null::public.notifications, jsonb_build_object(
           'to_name', p_member_name, 'from_name', 'System', 'message', p_message,
           'type', 'Reminder', 'task_title', '', 'admins_only', false,
           'read_by', '[]'::jsonb)) r;
  insert into public.push_log (channel, kind, member_id, member_name, title, body, status, sent_by)
  values ('app', v_kind, p_member_id, p_member_name, p_push_title, left(p_push_body, 300), 'recorded', 'System');
  perform net.http_post(
    url     := c_url,
    headers := jsonb_build_object('Content-Type', 'application/json', 'apikey', c_key, 'Authorization', 'Bearer ' || c_key),
    body    := jsonb_build_object('member_id', p_member_id::text, 'title', p_push_title, 'body', p_push_body,
                                  'kind', v_kind, 'sent_by', 'System'));
end;
$fn$;
revoke all on function public._dg_deliver(uuid, text, text, text, text, text) from public, anon, authenticated;

-- ---- 5. Morning brief, per member -------------------------------------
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
    if v_hour < public._dg_num(cfg, 'hour', 8) or v_hour >= coalesce(v_end, 20) then return v_out; end if;
  end if;

  for a in select id, name from public._dg_recipients('brief')
  loop
    if not p_force and exists (select 1 from public.digest_log where kind = 'morning_brief' and recipient_id = a.id and ref = v_today::text) then
      continue;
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

-- ---- 6. Weekly report, per member -------------------------------------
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
    if v_hour < public._dg_num(cfg, 'hour', 8) or v_hour >= coalesce(v_end, 20) then return v_out; end if;
  end if;
  v_range := to_char(v_today - 6, 'Mon DD') || ' - ' || to_char(v_today, 'Mon DD');

  for a in select id, name from public._dg_recipients('weekly')
  loop
    if not p_force and exists (select 1 from public.digest_log where kind = 'weekly_report' and recipient_id = a.id and ref = v_week) then
      continue;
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
