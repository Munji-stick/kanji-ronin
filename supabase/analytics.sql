-- Kanji Ronin learning analytics + consent (run once in the Supabase SQL Editor).
-- Raw data lives in the private "analytics" schema, which the public API cannot read.
-- Players can only write through the consent_* / track / analytics_delete_mine RPCs,
-- and track() stores nothing unless that player has opted in to analytics.

create schema if not exists analytics;
revoke all on schema analytics from public, anon, authenticated;

-- Current consent per player (one row) + full history (proof of consent for GDPR).
create table if not exists analytics.consents(
  user_id uuid primary key references auth.users(id) on delete cascade,
  analytics boolean not null default false,      -- learning + usage analytics
  research boolean not null default false,       -- aggregated, de-identified insights may be shared or sold
  do_not_sell boolean not null default true,     -- CCPA: opposite of research
  age_band text not null default 'unknown',      -- u13 | 13-15 | 16-17 | 18+
  country text, tz text,
  policy_ver int not null default 1,
  terms_ver int not null default 1,
  updated_at timestamptz not null default now()
);
create table if not exists analytics.consent_log(
  id bigint generated always as identity primary key,
  user_id uuid references auth.users(id) on delete cascade,
  analytics boolean, research boolean, age_band text, country text,
  policy_ver int, terms_ver int, source text, at timestamptz not null default now()
);

-- App sessions (one row per visit, updated as events arrive).
create table if not exists analytics.sessions(
  id uuid primary key,
  user_id uuid not null references auth.users(id) on delete cascade,
  started_at timestamptz not null default now(),
  last_at timestamptz not null default now(),
  events int not null default 0,
  app_ver text, platform text, build text, standalone boolean,
  lang text, tz text, country text,
  screen_w int, screen_h int, dpr numeric, cores int, mem numeric, net text,
  mode text, level int, theme text, meta jsonb
);
create index if not exists sessions_user_idx on analytics.sessions(user_id, started_at desc);

-- Every tracked action: screens, taps, lessons, battles, duels, errors, etc.
create table if not exists analytics.events(
  id bigint generated always as identity primary key,
  user_id uuid not null references auth.users(id) on delete cascade,
  session_id uuid,
  at timestamptz not null,
  recv_at timestamptz not null default now(),
  name text not null,
  screen text,
  props jsonb
);
create index if not exists events_name_idx on analytics.events(name, at desc);
create index if not exists events_user_idx on analytics.events(user_id, at desc);
create index if not exists events_session_idx on analytics.events(session_id, at);

-- Every answered question anywhere in the app (the learning data).
create table if not exists analytics.attempts(
  id bigint generated always as identity primary key,
  user_id uuid not null references auth.users(id) on delete cascade,
  session_id uuid,
  at timestamptz not null,
  src text not null,           -- lesson | quiz | numbers | roleplay | dojo | write | boss | duel | room
  item text,                   -- the word / kana / kanji / phrase asked
  style text,                  -- question style (mc, type, match, trace, ...)
  ok boolean,
  ms int,                      -- response time
  given text, expected text,
  level int, script text,
  extra jsonb
);
create index if not exists attempts_item_idx on analytics.attempts(src, item);
create index if not exists attempts_user_idx on analytics.attempts(user_id, at desc);

alter table analytics.consents enable row level security;
alter table analytics.consent_log enable row level security;
alter table analytics.sessions enable row level security;
alter table analytics.events enable row level security;
alter table analytics.attempts enable row level security;

-- Safe casts so one bad value never drops a whole batch.
create or replace function analytics.i(t text) returns int language plpgsql immutable as $$ begin return t::numeric::int; exception when others then return null; end $$;
create or replace function analytics.n(t text) returns numeric language plpgsql immutable as $$ begin return t::numeric; exception when others then return null; end $$;
create or replace function analytics.b(t text) returns boolean language plpgsql immutable as $$ begin return t::boolean; exception when others then return null; end $$;
create or replace function analytics.ts(t text) returns timestamptz language plpgsql stable as $$ begin return least(now(),coalesce(t::timestamptz,now())); exception when others then return now(); end $$;

-- ---------- RPCs the app calls ----------
create or replace function public.consent_set(p jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare uid uuid := auth.uid(); age text := coalesce(p->>'age','unknown');
  an boolean := coalesce(analytics.b(p->>'analytics'),false);
  rs boolean := coalesce(analytics.b(p->>'research'),false);
begin
  if uid is null then raise exception 'not signed in'; end if;
  if age not in ('u13','13-15','16-17','18+','unknown') then age := 'unknown'; end if;
  if age in ('u13','13-15','unknown') then an := false; rs := false; end if;  -- no analytics for under 16
  if not an then rs := false; end if;
  insert into analytics.consents(user_id,analytics,research,do_not_sell,age_band,country,tz,policy_ver,terms_ver,updated_at)
  values(uid,an,rs,not rs,age,left(p->>'country',8),left(p->>'tz',48),coalesce(analytics.i(p->>'pv'),1),coalesce(analytics.i(p->>'tv'),1),now())
  on conflict(user_id) do update set analytics=excluded.analytics,research=excluded.research,do_not_sell=excluded.do_not_sell,
    age_band=excluded.age_band,country=excluded.country,tz=excluded.tz,policy_ver=excluded.policy_ver,terms_ver=excluded.terms_ver,updated_at=now();
  insert into analytics.consent_log(user_id,analytics,research,age_band,country,policy_ver,terms_ver,source)
  values(uid,an,rs,age,left(p->>'country',8),coalesce(analytics.i(p->>'pv'),1),coalesce(analytics.i(p->>'tv'),1),left(p->>'src',24));
  -- Turning analytics off deletes what was collected.
  if not an then
    delete from analytics.attempts where user_id=uid;
    delete from analytics.events where user_id=uid;
    delete from analytics.sessions where user_id=uid;
  end if;
  return jsonb_build_object('analytics',an,'research',rs);
end $$;

create or replace function public.consent_get() returns jsonb
language sql stable security definer set search_path = '' as $$
  select to_jsonb(c) - 'user_id' from analytics.consents c where c.user_id = auth.uid();
$$;

-- Batch upload: {s:{id,...session info}, e:[{n,at,sc,p}], a:[{src,it,st,ok,ms,gv,ex,lv,sx,x,at}]}
create or replace function public.track(p jsonb) returns int
language plpgsql security definer set search_path = '' as $$
declare uid uuid := auth.uid(); s jsonb := p->'s'; sid uuid; n int := 0; m int := 0;
begin
  if uid is null then return -1; end if;
  if not exists(select 1 from analytics.consents where user_id=uid and analytics) then return -2; end if;
  begin sid := (s->>'id')::uuid; exception when others then sid := null; end;
  if sid is not null then
    insert into analytics.sessions(id,user_id,app_ver,platform,build,standalone,lang,tz,country,screen_w,screen_h,dpr,cores,mem,net,mode,level,theme,meta)
    values(sid,uid,left(s->>'ver',24),left(s->>'pf',24),left(s->>'bd',16),analytics.b(s->>'sa'),left(s->>'lang',16),left(s->>'tz',48),left(s->>'cc',8),
      analytics.i(s->>'w'),analytics.i(s->>'h'),analytics.n(s->>'dpr'),analytics.i(s->>'cores'),analytics.n(s->>'mem'),left(s->>'net',12),left(s->>'mode',12),analytics.i(s->>'lv'),left(s->>'th',8),s->'x')
    on conflict(id) do update set last_at=now(),mode=excluded.mode,level=excluded.level,theme=excluded.theme
      where analytics.sessions.user_id=uid;
  end if;
  insert into analytics.events(user_id,session_id,at,name,screen,props)
  select uid,sid,analytics.ts(x->>'at'),left(x->>'n',40),left(x->>'sc',40),
         case when pg_column_size(x->'p')<4000 then x->'p' end
  from jsonb_array_elements(coalesce(p->'e','[]'::jsonb)) with ordinality t(x,i) where i<=300 and x->>'n' is not null;
  get diagnostics n = row_count;
  insert into analytics.attempts(user_id,session_id,at,src,item,style,ok,ms,given,expected,level,script,extra)
  select uid,sid,analytics.ts(x->>'at'),left(x->>'src',16),left(x->>'it',80),left(x->>'st',24),analytics.b(x->>'ok'),
         case when analytics.i(x->>'ms') between 0 and 600000 then analytics.i(x->>'ms') end,left(x->>'gv',80),left(x->>'ex',80),analytics.i(x->>'lv'),left(x->>'sx',8),
         case when pg_column_size(x->'x')<2000 then x->'x' end
  from jsonb_array_elements(coalesce(p->'a','[]'::jsonb)) with ordinality t(x,i) where i<=300 and x->>'src' is not null;
  get diagnostics m = row_count;
  if sid is not null then update analytics.sessions set events=events+n+m,last_at=now() where id=sid and user_id=uid; end if;
  return n+m;
end $$;

create or replace function public.analytics_delete_mine() returns void
language plpgsql security definer set search_path = '' as $$
begin
  delete from analytics.attempts where user_id=auth.uid();
  delete from analytics.events where user_id=auth.uid();
  delete from analytics.sessions where user_id=auth.uid();
end $$;

revoke execute on function public.consent_set(jsonb), public.consent_get(), public.track(jsonb), public.analytics_delete_mine() from public, anon;
grant execute on function public.consent_set(jsonb), public.consent_get(), public.track(jsonb), public.analytics_delete_mine() to authenticated;

-- ---------- Retention: raw data older than 25 months is deleted ----------
create or replace function analytics.purge() returns void language sql security definer set search_path = '' as $$
  delete from analytics.events where at < now() - interval '25 months';
  delete from analytics.attempts where at < now() - interval '25 months';
  delete from analytics.sessions where last_at < now() - interval '25 months';
$$;
revoke execute on function analytics.purge() from public, anon, authenticated;
-- Optional: enable pg_cron (Database > Extensions) and run:
-- select cron.schedule('kr-analytics-purge','0 4 * * 0','select analytics.purge()');

-- ---------- Ready-made reports (dashboard / SQL Editor only) ----------
create or replace view analytics.daily_active as
  select date_trunc('day',started_at)::date as day, count(distinct user_id) players, count(*) sessions,
         round(avg(extract(epoch from last_at-started_at))/60,1) avg_minutes
  from analytics.sessions group by 1 order by 1 desc;

create or replace view analytics.item_difficulty as
  select src, item, count(*) tries, count(distinct user_id) players,
         round(100.0*avg(ok::int),1) pct_right, percentile_cont(.5) within group(order by ms) median_ms
  from analytics.attempts where item is not null group by 1,2 having count(*)>=5 order by pct_right;

create or replace view analytics.style_accuracy as
  select src, style, count(*) tries, round(100.0*avg(ok::int),1) pct_right, percentile_cont(.5) within group(order by ms) median_ms
  from analytics.attempts group by 1,2 order by 1,4;

create or replace view analytics.lesson_funnel as
  select props->>'path' path, analytics.i(props->>'les') lesson,
         count(*) filter (where name='lesson_start') starts,
         count(*) filter (where name='lesson_end') finishes,
         count(*) filter (where name='lesson_end' and analytics.n(props->>'pc')>=.75) passes,
         count(*) filter (where name='lesson_quit') quits
  from analytics.events where name in ('lesson_start','lesson_end','lesson_quit') group by 1,2 order by 1,2;

create or replace view analytics.drop_off as   -- the last screen people saw before leaving
  select coalesce(e.screen,'?') last_screen, e.name last_event, count(*) sessions
  from (select distinct on (session_id) session_id, screen, name from analytics.events where session_id is not null order by session_id, at desc) e
  group by 1,2 order by 3 desc;

create or replace view analytics.tutorial_funnel as
  select analytics.i(props->>'i') step, count(distinct user_id) players from analytics.events where name='tut_step' group by 1 order by 1;

create or replace view analytics.screens as
  select screen, count(*) views, count(distinct user_id) players from analytics.events where name='screen' group by 1 order by 2 desc;

create or replace view analytics.retention as   -- weekly cohorts: % still playing N weeks later
  with f as (select user_id, min(date_trunc('week',started_at)) wk from analytics.sessions group by 1),
       a as (select distinct s.user_id, (extract(day from date_trunc('week',s.started_at)-f.wk)/7)::int w from analytics.sessions s join f using(user_id))
  select f.wk::date cohort, count(distinct f.user_id) players,
         round(100.0*count(distinct a.user_id) filter (where a.w=1)/count(distinct f.user_id),1) wk1_pct,
         round(100.0*count(distinct a.user_id) filter (where a.w=4)/count(distinct f.user_id),1) wk4_pct
  from f left join a using(user_id) group by 1 order by 1 desc;

create or replace view analytics.battles as
  select name, props->>'kind' kind, props->>'id' boss, count(*) n,
         round(100.0*avg(case when props->>'win'='true' then 1 when props->>'win'='false' then 0 end),1) win_pct
  from analytics.events where name in ('boss_start','boss_end') group by 1,2,3 order by 4 desc;

create or replace view analytics.errors as
  select props->>'m' message, count(*) n, max(at) last_seen, min(props->>'ver') first_ver
  from analytics.events where name='error' group by 1 order by 2 desc;

create or replace view analytics.consent_summary as
  select age_band, analytics, research, count(*) players from analytics.consents group by 1,2,3 order by 4 desc;

-- The ONLY dataset meant for sharing/selling: research-consented, de-identified, aggregated,
-- and every row covers at least 10 different players.
create or replace view analytics.research_item_stats as
  select a.src, a.item, a.style, count(*) tries, count(distinct a.user_id) players,
         round(100.0*avg(a.ok::int),1) pct_right, percentile_cont(.5) within group(order by a.ms) median_ms
  from analytics.attempts a join analytics.consents c on c.user_id=a.user_id and c.research and c.age_band in ('16-17','18+')
  group by 1,2,3 having count(distinct a.user_id) >= 10 order by players desc;

revoke all on all tables in schema analytics from public, anon, authenticated;
