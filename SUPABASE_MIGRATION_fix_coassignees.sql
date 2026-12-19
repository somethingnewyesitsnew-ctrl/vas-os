-- ======================================================================
-- Fix: tasks shared between several people now count for each of them
-- in their personal morning brief / weekly report (before, only the main
-- assignee saw them). Run ONCE in Supabase -> SQL Editor (safe to re-run).
-- Run AFTER the two earlier digest migrations.
-- ======================================================================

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
       and (team_wide or (t.assigned_to::text = p_member::text or (t.assignees is not null and to_jsonb(t.assignees) ? p_member::text)));
    select string_agg(format('"%s" (%s, %sd)', x.title, coalesce(x.who, 'unassigned'), p_today - x.d), ', ' order by x.d) into v_top
      from (select t.title, m.name as who, public._dg_due(t.due::text) as d
              from public.tasks t left join public.team m on m.id::text = t.assigned_to::text
             where coalesce(t.status,'') not in ('Done','Cancelled') and public._dg_due(t.due::text) < p_today
               and (team_wide or (t.assigned_to::text = p_member::text or (t.assignees is not null and to_jsonb(t.assignees) ? p_member::text)))
             order by public._dg_due(t.due::text) limit 3) x;
  end if;
  if p_sections ? 'today' then
    select count(*) into n_today from public.tasks t
     where coalesce(t.status,'') not in ('Done','Cancelled') and public._dg_due(t.due::text) = p_today
       and (team_wide or (t.assigned_to::text = p_member::text or (t.assignees is not null and to_jsonb(t.assignees) ? p_member::text)));
  end if;
  if p_sections ? 'review' then
    select count(*), max(extract(epoch from (now() - t.ts_submitted)) / 3600) into n_review, v_review_h
      from public.tasks t where t.status = 'Pending Review'
       and (team_wide or t.reviewer::text = p_member::text);
  end if;
  if p_sections ? 'help' then
    select count(*) into n_help from public.tasks t where t.status = 'Pending Help'
       and (team_wide or (t.assigned_to::text = p_member::text or (t.assignees is not null and to_jsonb(t.assignees) ? p_member::text)));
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
     and (team_wide or (t.assigned_to::text = p_member::text or (t.assignees is not null and to_jsonb(t.assignees) ? p_member::text)));
  select count(*) into n_done from public.tasks t where t.status = 'Done' and t.ts_reviewed >= v_since
     and (team_wide or (t.assigned_to::text = p_member::text or (t.assignees is not null and to_jsonb(t.assignees) ? p_member::text)));
  select count(*) into n_open from public.tasks t where coalesce(t.status,'') not in ('Done','Cancelled')
     and (team_wide or (t.assigned_to::text = p_member::text or (t.assignees is not null and to_jsonb(t.assignees) ? p_member::text)));
  select count(*) into n_over from public.tasks t where coalesce(t.status,'') not in ('Done','Cancelled') and public._dg_due(t.due::text) < p_today
     and (team_wide or (t.assigned_to::text = p_member::text or (t.assignees is not null and to_jsonb(t.assignees) ? p_member::text)));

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

revoke all on function public._dg_brief_body(uuid, text, jsonb, date) from public, anon, authenticated;
revoke all on function public._dg_weekly_body(uuid, text, jsonb, date) from public, anon, authenticated;
