-- Kanji Ronin analytics v2: keep anonymized data, admin dashboard, crash pulse, duel anti-cheat.
-- Run once in the Supabase SQL Editor after analytics.sql. Safe to run again.

-- ========== 1) Keep data: anonymize instead of delete ==========
-- When an account is deleted, analytics rows are unlinked (user_id -> null) rather than deleted.
alter table analytics.events alter column user_id drop not null;
alter table analytics.attempts alter column user_id drop not null;
alter table analytics.sessions alter column user_id drop not null;
alter table analytics.events drop constraint if exists events_user_id_fkey;
alter table analytics.attempts drop constraint if exists attempts_user_id_fkey;
alter table analytics.sessions drop constraint if exists sessions_user_id_fkey;
alter table analytics.events add constraint events_user_id_fkey foreign key (user_id) references auth.users(id) on delete set null;
alter table analytics.attempts add constraint attempts_user_id_fkey foreign key (user_id) references auth.users(id) on delete set null;
alter table analytics.sessions add constraint sessions_user_id_fkey foreign key (user_id) references auth.users(id) on delete set null;

-- Unlink a player's analytics from their identity. Device details that could single someone out are coarsened.
create or replace function analytics.anonymize(p_uid uuid) returns void language plpgsql security definer set search_path = '' as $$
begin
  update analytics.attempts set user_id = null where user_id = p_uid;
  update analytics.events set user_id = null where user_id = p_uid;
  update analytics.sessions set user_id = null, meta = null, tz = null, cores = null, mem = null, dpr = null where user_id = p_uid;
end $$;
revoke execute on function analytics.anonymize(uuid) from public, anon, authenticated;

-- Withdrawing consent now anonymizes instead of deleting (stops processing as personal data).
create or replace function public.consent_set(p jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare uid uuid := auth.uid(); age text := coalesce(p->>'age','unknown');
  an boolean := coalesce(analytics.b(p->>'analytics'),false);
  rs boolean := coalesce(analytics.b(p->>'research'),false);
begin
  if uid is null then raise exception 'not signed in'; end if;
  if age not in ('u13','13-15','16-17','18+','unknown') then age := 'unknown'; end if;
  if age in ('u13','13-15','unknown') then an := false; rs := false; end if;
  if not an then rs := false; end if;
  insert into analytics.consents(user_id,analytics,research,do_not_sell,age_band,country,tz,policy_ver,terms_ver,updated_at)
  values(uid,an,rs,not rs,age,left(p->>'country',8),left(p->>'tz',48),coalesce(analytics.i(p->>'pv'),1),coalesce(analytics.i(p->>'tv'),1),now())
  on conflict(user_id) do update set analytics=excluded.analytics,research=excluded.research,do_not_sell=excluded.do_not_sell,
    age_band=excluded.age_band,country=excluded.country,tz=excluded.tz,policy_ver=excluded.policy_ver,terms_ver=excluded.terms_ver,updated_at=now();
  insert into analytics.consent_log(user_id,analytics,research,age_band,country,policy_ver,terms_ver,source)
  values(uid,an,rs,age,left(p->>'country',8),coalesce(analytics.i(p->>'pv'),1),coalesce(analytics.i(p->>'tv'),1),left(p->>'src',24));
  if not an then perform analytics.anonymize(uid); end if;
  return jsonb_build_object('analytics',an,'research',rs);
end $$;

-- Retention: after 25 months raw rows are anonymized (kept forever, no longer linked to anyone).
create or replace function analytics.purge() returns void language sql security definer set search_path = '' as $$
  update analytics.events set user_id = null where at < now() - interval '25 months' and user_id is not null;
  update analytics.attempts set user_id = null where at < now() - interval '25 months' and user_id is not null;
  update analytics.sessions set user_id = null, meta = null, tz = null, cores = null, mem = null, dpr = null
    where last_at < now() - interval '25 months' and user_id is not null;
$$;
revoke execute on function analytics.purge() from public, anon, authenticated;

-- Run it monthly with pg_cron.
create extension if not exists pg_cron with schema pg_catalog;
do $$ begin perform cron.unschedule('kr-analytics-purge'); exception when others then null; end $$;
select cron.schedule('kr-analytics-purge', '0 4 1 * *', 'select analytics.purge()');

-- ========== 2) Admin dashboard ==========
create table if not exists analytics.admins(user_id uuid primary key references auth.users(id) on delete cascade);
alter table analytics.admins enable row level security;
insert into analytics.admins(user_id)
  select u.id from public.premium_grants g join auth.users u on lower(u.email) = lower(g.email)
  where g.note like 'Munji (owner)%' on conflict do nothing;

create or replace function public.is_admin() returns boolean language sql stable security definer set search_path = '' as $$
  select exists(select 1 from analytics.admins where user_id = auth.uid());
$$;

create or replace function public.analytics_dashboard() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare r jsonb;
begin
  if not exists(select 1 from analytics.admins where user_id = auth.uid()) then raise exception 'not allowed' using errcode = '42501'; end if;
  select jsonb_build_object(
    'totals', (select jsonb_build_object(
        'players', (select count(distinct user_id) from analytics.sessions),
        'sessions', (select count(*) from analytics.sessions),
        'events', (select count(*) from analytics.events),
        'answers', (select count(*) from analytics.attempts),
        'opted_in', (select count(*) from analytics.consents where analytics),
        'research', (select count(*) from analytics.consents where research),
        'consents', (select count(*) from analytics.consents),
        'accounts', (select count(*) from auth.users),
        'flags_7d', (select count(*) from public.cheat_flags where at > now() - interval '7 days'))),
    'daily', (select coalesce(jsonb_agg(d order by d.day), '[]') from (select * from analytics.daily_active where day > current_date - 14) d),
    'retention', (select coalesce(jsonb_agg(x), '[]') from (select * from analytics.retention limit 8) x),
    'hardest', (select coalesce(jsonb_agg(x), '[]') from (select src, item, tries, players, pct_right, median_ms from analytics.item_difficulty limit 15) x),
    'styles', (select coalesce(jsonb_agg(x), '[]') from (select * from analytics.style_accuracy where tries >= 5 limit 20) x),
    'funnel', (select coalesce(jsonb_agg(x), '[]') from (select * from analytics.lesson_funnel order by starts desc limit 12) x),
    'dropoff', (select coalesce(jsonb_agg(x), '[]') from (select * from analytics.drop_off limit 10) x),
    'screens', (select coalesce(jsonb_agg(x), '[]') from (select * from analytics.screens limit 12) x),
    'tutorial', (select coalesce(jsonb_agg(x), '[]') from (select * from analytics.tutorial_funnel) x),
    'battles', (select coalesce(jsonb_agg(x), '[]') from (select * from analytics.battles where name = 'boss_end' limit 10) x),
    'errors', (select coalesce(jsonb_agg(x), '[]') from (select * from analytics.errors limit 10) x),
    'platforms', (select coalesce(jsonb_agg(x), '[]') from (select platform, count(distinct user_id) players from analytics.sessions group by 1 order by 2 desc) x),
    'countries', (select coalesce(jsonb_agg(x), '[]') from (select coalesce(country,'?') country, count(distinct user_id) players from analytics.sessions group by 1 order by 2 desc limit 10) x),
    'flags', (select coalesce(jsonb_agg(x), '[]') from (select kind, reason, count(*) n, max(at) last from public.cheat_flags group by 1,2 order by 3 desc limit 10) x)
  ) into r;
  return r;
end $$;

-- ========== 3) Crash pulse (for the hourly GitHub alert; counts only, no personal data) ==========
create or replace function public.error_pulse() returns jsonb language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'last_hour', (select count(*) from analytics.events where name = 'error' and recv_at > now() - interval '1 hour'),
    'players_hour', (select count(distinct user_id) from analytics.events where name = 'error' and recv_at > now() - interval '1 hour'),
    'avg_hour_7d', (select round(count(*) / 168.0, 2) from analytics.events where name = 'error' and recv_at > now() - interval '7 days'),
    'top', (select coalesce(jsonb_agg(x), '[]') from (select left(props->>'m', 120) m, count(*) n from analytics.events
             where name = 'error' and recv_at > now() - interval '1 hour' group by 1 order by 2 desc limit 3) x));
$$;

-- ========== 4) Duel anti-cheat ==========
-- The server starts a clock when a player's round begins and checks submissions against it.
create table if not exists public.round_clock(
  kind text not null, ref uuid not null, user_id uuid not null references auth.users(id) on delete cascade,
  round int not null, started_at timestamptz not null default now(),
  primary key(kind, ref, user_id, round));
alter table public.round_clock enable row level security;
revoke all on public.round_clock from anon, authenticated;

create table if not exists public.cheat_flags(
  id bigint generated always as identity primary key,
  user_id uuid references auth.users(id) on delete cascade,
  kind text, ref uuid, round int, reason text, data jsonb, at timestamptz not null default now());
alter table public.cheat_flags enable row level security;
revoke all on public.cheat_flags from anon, authenticated;

create or replace function public.round_start(p_kind text, p_ref uuid, p_round int) returns void
language plpgsql security definer set search_path = '' as $$
begin
  if auth.uid() is null or p_kind not in ('duel','room') then return; end if;
  if p_kind = 'duel' and not exists(select 1 from public.matches where id = p_ref and auth.uid() in (p1, p2)) then return; end if;
  if p_kind = 'room' and not exists(select 1 from public.room_members where room_id = p_ref and user_id = auth.uid()) then return; end if;
  insert into public.round_clock(kind, ref, user_id, round) values (p_kind, p_ref, auth.uid(), p_round) on conflict do nothing;
  delete from public.round_clock where started_at < now() - interval '3 days';
end $$;

-- Shared check. p_ans = [{ok:bool, ms:int}] one per answered question.
-- Returns {right, fast, ms} clamped to what is humanly possible, and logs a flag when something is off.
create or replace function public._ac_check(p_kind text, p_ref uuid, p_round int, p_n int, p_right int, p_fast int, p_ms int, p_ans jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare st timestamptz; el int; okn int; good int; n int; why text[] := '{}'; r int := greatest(0, coalesce(p_right,0)); f int := greatest(0, coalesce(p_fast,0)); ms int := greatest(0, coalesce(p_ms, 99999));
begin
  select started_at into st from public.round_clock where kind = p_kind and ref = p_ref and user_id = auth.uid() and round = p_round;
  r := least(r, p_n); f := least(f, r);
  if p_ans is not null and jsonb_typeof(p_ans) = 'array' then
    n := least(jsonb_array_length(p_ans), p_n);
    select count(*) filter (where analytics.b(x->>'ok')), count(*) filter (where analytics.b(x->>'ok') and coalesce(analytics.i(x->>'ms'),0) >= 350)
      into okn, good from jsonb_array_elements(p_ans) with ordinality t(x, i) where i <= p_n;
    if r > okn then why := why || 'right>answers'::text; end if;
    if good < okn then why := why || 'too_fast_answer'::text; end if;
    r := least(r, good); f := least(f, r);
  else
    why := why || 'no_answer_log'::text;
  end if;
  if st is null then
    why := why || 'no_clock'::text;
  else
    el := (extract(epoch from now() - st) * 1000)::int;
    if el < r * 700 then why := why || 'round_too_fast'::text; r := least(r, el / 700); f := least(f, r); end if;
    if ms > el + 2000 then ms := el; end if;
    if ms < r * 350 then why := why || 'ms_too_low'::text; ms := greatest(ms, el); end if;
  end if;
  if array_length(why, 1) > 0 and not (why = array['no_clock'] or why = array['no_answer_log']) then
    insert into public.cheat_flags(user_id, kind, ref, round, reason, data)
    values (auth.uid(), p_kind, p_ref, p_round, array_to_string(why, ','), jsonb_build_object('right', p_right, 'fast', p_fast, 'ms', p_ms, 'el', el, 'ans', p_ans));
  end if;
  return jsonb_build_object('right', r, 'fast', f, 'ms', ms);
end $$;
revoke execute on function public._ac_check(text,uuid,int,int,int,int,int,jsonb) from public, anon, authenticated;

create or replace function public.pvp_turn4(p_match uuid, p_right int, p_fast int, p_wrong int, p_moves text[],
                                            p_ms int, p_trap text, p_pool text[], p_ans jsonb)
returns public.matches language plpgsql security definer set search_path = '' as $$
declare m public.matches; c jsonb; n int := 3;
begin
  select * into m from public.matches where id = p_match;
  if not found or auth.uid() not in (m.p1, m.p2) then raise exception 'Duel not found' using errcode = 'P0001'; end if;
  c := public._ac_check('duel', p_match, m.turn_no, n, p_right, p_fast, p_ms, p_ans);
  return public.pvp_turn3(p_match, (c->>'right')::int, (c->>'fast')::int,
                          least(greatest(coalesce(p_wrong,0),0), n - (c->>'right')::int), p_moves, (c->>'ms')::int, p_trap, p_pool);
end $$;

create or replace function public.room_submit2(p_room uuid, p_n int, p_right int, p_ms int, p_target uuid, p_trap text, p_ans jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare r public.rooms; c jsonb; n int;
begin
  select * into r from public.rooms where id = p_room;
  if not found then raise exception 'Room not found' using errcode = 'P0001'; end if;
  n := case when r.mode = 'race' then 10 else 3 end;
  c := public._ac_check('room', p_room, p_n, n, p_right, 0, p_ms, p_ans);
  return public.room_submit(p_room, p_n, (c->>'right')::int, (c->>'ms')::int, p_target, p_trap);
end $$;

-- New app versions call the checked versions; old entry points are closed so they can't be used to skip the checks.
revoke execute on function public.pvp_turn3(uuid,int,int,int,text[],int,text,text[]) from public, anon, authenticated;
revoke execute on function public.room_submit(uuid,int,int,int,uuid,text) from public, anon, authenticated;
do $$ begin execute 'revoke execute on function public.pvp_turn2(uuid,int,int,int,text[]) from public, anon, authenticated'; exception when others then null; end $$;

revoke execute on function public.is_admin(), public.analytics_dashboard(), public.round_start(text,uuid,int),
  public.pvp_turn4(uuid,int,int,int,text[],int,text,text[],jsonb), public.room_submit2(uuid,int,int,int,uuid,text,jsonb) from public, anon;
grant execute on function public.is_admin(), public.analytics_dashboard(), public.round_start(text,uuid,int),
  public.pvp_turn4(uuid,int,int,int,text[],int,text,text[],jsonb), public.room_submit2(uuid,int,int,int,uuid,text,jsonb) to authenticated;
revoke execute on function public.error_pulse() from public;
grant execute on function public.error_pulse() to anon, authenticated;
