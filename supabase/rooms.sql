-- Kanji Ronin group play: party raid, free-for-all, team duel and quiz race.
-- Run once in Supabase > SQL editor (project Kanji-ronin). Safe to run again.
-- Everything goes through security definer functions; the tables have RLS on and no policies.

create table if not exists public.rooms (
  id uuid primary key default gen_random_uuid(),
  code text unique not null,
  mode text not null check (mode in ('raid','ffa','team','race')),
  host uuid not null,
  status text not null default 'lobby' check (status in ('lobby','live','done')),
  round int not null default 0,
  round_at timestamptz,
  seed int not null default floor(random()*1000000000)::int,
  boss jsonb,
  log jsonb not null default '[]'::jsonb,
  winner jsonb,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now());
create table if not exists public.room_members (
  room_id uuid not null references public.rooms(id) on delete cascade,
  user_id uuid not null,
  status text not null default 'in' check (status in ('in','invited')),
  team smallint not null default 0,
  name text, look jsonb, lv int not null default 1, comp text,
  hp int not null default 0, max int not null default 0,
  pool text[], sub jsonb, used text[] not null default '{}', trap text, shield boolean not null default false,
  score int not null default 0, ms int not null default 0,
  joined_at timestamptz not null default now(),
  primary key (room_id, user_id));
create index if not exists room_members_user on public.room_members(user_id);
alter table public.rooms enable row level security;
alter table public.room_members enable row level security;
revoke all on public.rooms, public.room_members from anon, authenticated;

create or replace function public._room_json(p_room uuid) returns jsonb
language sql stable security definer set search_path to '' as $$
  select to_jsonb(r) || jsonb_build_object('members', coalesce((select jsonb_agg(to_jsonb(m) order by m.joined_at)
    from public.room_members m where m.room_id = r.id), '[]'::jsonb))
  from public.rooms r where r.id = p_room $$;

create or replace function public._room_dmg(p_lv int) returns int language sql immutable set search_path = '' as $$ select (8 + least(greatest(p_lv,1),99) * 2) * 2 $$;

create or replace function public._room_me(p_room uuid) returns public.room_members
language plpgsql security definer set search_path to '' as $$
declare m public.room_members; begin
  select * into m from public.room_members where room_id = p_room and user_id = auth.uid();
  if not found then raise exception 'You are not in that room' using errcode = 'P0001'; end if;
  return m; end $$;

-- resolve the current round: everyone who answered hits, then the boss (raid) strikes back
create or replace function public._room_resolve(p_room uuid) returns void
language plpgsql security definer set search_path to '' as $$
declare r public.rooms; m record; t public.room_members; lg jsonb; n int; d int; nhp int; alive int; teams int;
        wk uuid; bd int; dn int;
begin
  select * into r from public.rooms where id = p_room for update;
  if r.status <> 'live' then return; end if;
  n := r.round; lg := r.log;
  if r.mode = 'race' then
    update public.room_members set score = coalesce((sub->>'r')::int, 0), ms = coalesce((sub->>'ms')::int, 999999)
      where room_id = p_room and status = 'in';
    update public.rooms set status = 'done', updated_at = now(),
      winner = (select jsonb_agg(user_id order by score desc, ms asc) from public.room_members where room_id = p_room and status = 'in')
      where id = p_room;
    return;
  end if;
  -- hits
  for m in select * from public.room_members where room_id = p_room and status = 'in' and hp > 0 and (sub->>'n')::int = n order by joined_at loop
    d := public._room_dmg(m.lv) * least(greatest(coalesce((m.sub->>'r')::int,0),0),3);
    if d > 0 and coalesce((m.sub->>'ms')::int, 99999) < 18000 then d := round(d * 1.25); end if;
    update public.room_members set score = score + d, ms = ms + coalesce((m.sub->>'ms')::int, 0) where room_id = p_room and user_id = m.user_id;
    if r.mode = 'raid' then
      if d > 0 then
        bd := greatest(0, (r.boss->>'hp')::int - d); r.boss := jsonb_set(r.boss, '{hp}', to_jsonb(bd));
        lg := lg || jsonb_build_array(jsonb_build_object('n', n, 'k', 'hit', 'a', m.user_id, 'b', 'boss', 'd', d, 'r', (m.sub->>'r')::int));
      end if;
    else
      select * into t from public.room_members where room_id = p_room and user_id = nullif(m.sub->>'t','')::uuid and status = 'in' and hp > 0;
      if found and t.user_id <> m.user_id and (r.mode = 'ffa' or t.team <> m.team) then
        if t.shield then d := d / 2; end if;
        nhp := greatest(0, t.hp - d);
        update public.room_members set hp = nhp, shield = false where room_id = p_room and user_id = t.user_id;
        if d > 0 then lg := lg || jsonb_build_array(jsonb_build_object('n', n, 'k', 'hit', 'a', m.user_id, 'b', t.user_id, 'd', d, 'r', (m.sub->>'r')::int, 'sh', t.shield)); end if;
        if nhp = 0 and t.hp > 0 then lg := lg || jsonb_build_array(jsonb_build_object('n', n, 'k', 'ko', 'a', m.user_id, 'b', t.user_id)); end if;
        if (m.sub->>'trap') in ('rush','fog','hard') and nhp > 0 and not (m.sub->>'trap' = any(m.used)) then
          update public.room_members set trap = m.sub->>'trap' where room_id = p_room and user_id = t.user_id;
          update public.room_members set used = used || (m.sub->>'trap') where room_id = p_room and user_id = m.user_id;
          lg := lg || jsonb_build_array(jsonb_build_object('n', n, 'k', 'trap', 'a', m.user_id, 'b', t.user_id, 'x', m.sub->>'trap'));
        end if;
      end if;
      -- team duel: a perfect round covers the weakest teammate (next hit on them is halved)
      if r.mode = 'team' and coalesce((m.sub->>'r')::int,0) >= 3 then
        select * into t from public.room_members where room_id = p_room and status = 'in' and hp > 0 and team = m.team and user_id <> m.user_id and not shield
          order by hp::float / greatest(max,1) asc limit 1;
        if found then
          update public.room_members set shield = true where room_id = p_room and user_id = t.user_id;
          lg := lg || jsonb_build_array(jsonb_build_object('n', n, 'k', 'cover', 'a', m.user_id, 'b', t.user_id));
        end if;
      end if;
    end if;
  end loop;
  -- traps last only one round
  update public.room_members set trap = null where room_id = p_room and status = 'in'
    and not exists (select 1 from jsonb_array_elements(lg) e where (e->>'n')::int = n and e->>'k' = 'trap' and e->>'b' = room_members.user_id::text);
  -- raid: the boss strikes whoever did worst (fewest right, then slowest), and grazes anyone who got nothing right
  if r.mode = 'raid' and (r.boss->>'hp')::int > 0 then
    select user_id into wk from public.room_members where room_id = p_room and status = 'in' and hp > 0
      order by coalesce(case when (sub->>'n')::int = n then (sub->>'r')::int end, -1) asc,
               coalesce(case when (sub->>'n')::int = n then (sub->>'ms')::int end, 999999) desc limit 1;
    for m in select * from public.room_members where room_id = p_room and status = 'in' and hp > 0 loop
      d := 0;
      if m.user_id = wk then d := round(m.max * 0.22);
      elsif coalesce(case when (m.sub->>'n')::int = n then (m.sub->>'r')::int end, 0) = 0 then d := round(m.max * 0.10); end if;
      if d > 0 then
        nhp := greatest(0, m.hp - d);
        update public.room_members set hp = nhp where room_id = p_room and user_id = m.user_id;
        lg := lg || jsonb_build_array(jsonb_build_object('n', n, 'k', 'boss', 'a', 'boss', 'b', m.user_id, 'd', d));
        if nhp = 0 then lg := lg || jsonb_build_array(jsonb_build_object('n', n, 'k', 'ko', 'a', 'boss', 'b', m.user_id)); end if;
      end if;
    end loop;
  end if;
  while jsonb_array_length(lg) > 40 loop lg := lg - 0; end loop;
  select count(*) into alive from public.room_members where room_id = p_room and status = 'in' and hp > 0;
  if r.mode = 'raid' then
    if (r.boss->>'hp')::int <= 0 then
      update public.rooms set status = 'done', boss = r.boss, log = lg, updated_at = now(), winner = '"party"'::jsonb where id = p_room; return;
    elsif alive = 0 then
      update public.rooms set status = 'done', boss = r.boss, log = lg, updated_at = now(), winner = '"boss"'::jsonb where id = p_room; return;
    end if;
  elsif r.mode = 'ffa' then
    if alive <= 1 then
      update public.rooms set status = 'done', log = lg, updated_at = now(),
        winner = (select to_jsonb(user_id) from public.room_members where room_id = p_room and status = 'in' order by (hp > 0) desc, score desc limit 1)
        where id = p_room; return;
    end if;
  elsif r.mode = 'team' then
    select count(distinct team) into teams from public.room_members where room_id = p_room and status = 'in' and hp > 0;
    if teams <= 1 then
      update public.rooms set status = 'done', log = lg, updated_at = now(),
        winner = (select to_jsonb(team) from public.room_members where room_id = p_room and status = 'in' order by (hp > 0) desc, score desc limit 1)
        where id = p_room; return;
    end if;
  end if;
  update public.rooms set round = n + 1, round_at = now(), boss = r.boss, log = lg, updated_at = now() where id = p_room;
end $$;

create or replace function public.room_create(p_mode text, p_pool text[]) returns jsonb
language plpgsql security definer set search_path to '' as $$
declare me uuid := auth.uid(); c text; id uuid; p public.profiles; begin
  perform public.need_email();
  if me is null then raise exception 'Sign in first' using errcode = 'P0001'; end if;
  if p_mode not in ('raid','ffa','team','race') then raise exception 'Unknown mode' using errcode = 'P0001'; end if;
  select * into p from public.profiles where profiles.id = me;
  loop
    c := (select string_agg(substr('ABCDEFGHJKLMNPQRSTUVWXYZ23456789', 1 + floor(random()*32)::int, 1), '') from generate_series(1,5));
    exit when not exists (select 1 from public.rooms where code = c);
  end loop;
  insert into public.rooms(code, mode, host) values (c, p_mode, me) returning rooms.id into id;
  insert into public.room_members(room_id, user_id, name, look, lv, comp, pool)
    values (id, me, coalesce(p.name,'Traveller'), p.look, coalesce(p.lv,1), p.comp, p_pool[1:300]);
  return public._room_json(id); end $$;

create or replace function public.room_join(p_code text, p_pool text[]) returns jsonb
language plpgsql security definer set search_path to '' as $$
declare me uuid := auth.uid(); r public.rooms; p public.profiles; n int; begin
  perform public.need_email();
  select * into r from public.rooms where code = upper(trim(p_code)) for update;
  if not found then raise exception 'No room with that code' using errcode = 'P0001'; end if;
  if exists (select 1 from public.room_members where room_id = r.id and user_id = me and status = 'in') then return public._room_json(r.id); end if;
  if r.status <> 'lobby' then raise exception 'That room has already started' using errcode = 'P0001'; end if;
  select count(*) into n from public.room_members where room_id = r.id and status = 'in';
  if n >= (case r.mode when 'ffa' then 4 else 6 end) then raise exception 'That room is full' using errcode = 'P0001'; end if;
  select * into p from public.profiles where id = me;
  insert into public.room_members(room_id, user_id, name, look, lv, comp, pool, status, joined_at)
    values (r.id, me, coalesce(p.name,'Traveller'), p.look, coalesce(p.lv,1), p.comp, p_pool[1:300], 'in', now())
    on conflict (room_id, user_id) do update set status = 'in', name = excluded.name, look = excluded.look, lv = excluded.lv,
      comp = excluded.comp, pool = excluded.pool, joined_at = now();
  update public.rooms set updated_at = now() where id = r.id;
  return public._room_json(r.id); end $$;

create or replace function public.room_invite(p_room uuid, p_user uuid) returns jsonb
language plpgsql security definer set search_path to '' as $$
declare me uuid := auth.uid(); r public.rooms; begin
  perform public.need_email();
  select * into r from public.rooms where id = p_room;
  if not found or r.status <> 'lobby' then raise exception 'That room is not open' using errcode = 'P0001'; end if;
  perform public._room_me(p_room);
  if not exists (select 1 from public.friends where status = 'accepted' and
      ((user_id = me and friend_id = p_user) or (user_id = p_user and friend_id = me))) then
    raise exception 'You can only invite friends' using errcode = 'P0001'; end if;
  insert into public.room_members(room_id, user_id, status, name)
    select p_room, p_user, 'invited', coalesce(name,'Traveller') from public.profiles where id = p_user
    on conflict do nothing;
  return public._room_json(p_room); end $$;

create or replace function public.room_start(p_room uuid) returns jsonb
language plpgsql security definer set search_path to '' as $$
declare me uuid := auth.uid(); r public.rooms; n int; i int := 0; m record; bh int := 0; begin
  select * into r from public.rooms where id = p_room for update;
  if not found or r.host <> me then raise exception 'Only the host can start' using errcode = 'P0001'; end if;
  if r.status <> 'lobby' then return public._room_json(p_room); end if;
  delete from public.room_members where room_id = p_room and status = 'invited';
  select count(*) into n from public.room_members where room_id = p_room;
  if n < (case r.mode when 'raid' then 1 when 'ffa' then 3 when 'team' then 2 else 2 end) then
    raise exception '%', (case r.mode when 'ffa' then 'Free-for-all needs 3 or 4 players' else 'You need at least 2 players' end) using errcode = 'P0001'; end if;
  for m in select * from public.room_members where room_id = p_room order by joined_at loop
    update public.room_members set team = (i % 2), max = round((100 + lv * 10) * 2.5), hp = round((100 + lv * 10) * 2.5),
      sub = null, used = '{}', trap = null, shield = false, score = 0, ms = 0 where room_id = p_room and user_id = m.user_id;
    bh := bh + public._room_dmg(m.lv) * 3 * 5; i := i + 1;
  end loop;
  update public.rooms set status = 'live', round = 1, round_at = now(), updated_at = now(),
    boss = case when r.mode = 'raid' then jsonb_build_object('hp', bh, 'max', bh, 'id', (array['oni','kappa','tengu','yurei','namahage'])[1 + floor(random()*5)::int]) end
    where id = p_room;
  return public._room_json(p_room); end $$;

create or replace function public.room_submit(p_room uuid, p_n int, p_right int, p_ms int, p_target uuid, p_trap text) returns jsonb
language plpgsql security definer set search_path to '' as $$
declare r public.rooms; me public.room_members; left_n int; begin
  select * into r from public.rooms where id = p_room for update;
  me := public._room_me(p_room);
  if r.status <> 'live' or p_n <> r.round or me.status <> 'in' or me.hp <= 0 and r.mode <> 'race' then return public._room_json(p_room); end if;
  if (me.sub->>'n')::int = r.round then return public._room_json(p_room); end if;
  if p_trap is not null and (p_trap not in ('rush','fog','hard') or p_trap = any(me.used) or r.mode not in ('ffa','team')) then p_trap := null; end if;
  update public.room_members set sub = jsonb_build_object('n', r.round,
      'r', least(greatest(coalesce(p_right,0),0), case when r.mode = 'race' then 10 else 3 end),
      'ms', least(greatest(coalesce(p_ms,99999),0), 600000), 't', coalesce(p_target::text,''), 'trap', p_trap)
    where room_id = p_room and user_id = me.user_id;
  update public.rooms set updated_at = now() where id = p_room;
  select count(*) into left_n from public.room_members where room_id = p_room and status = 'in'
    and (hp > 0 or r.mode = 'race') and coalesce((sub->>'n')::int, 0) <> r.round;
  if left_n = 0 then perform public._room_resolve(p_room); end if;
  return public._room_json(p_room); end $$;

-- anyone in the room can push the round on after 90 seconds (race: 5 minutes); missing answers count as 0
create or replace function public.room_resolve(p_room uuid) returns jsonb
language plpgsql security definer set search_path to '' as $$
declare r public.rooms; begin
  perform public._room_me(p_room);
  select * into r from public.rooms where id = p_room;
  if r.status = 'live' and r.round_at < now() - (case when r.mode = 'race' then interval '5 minutes' else interval '90 seconds' end) then
    perform public._room_resolve(p_room); end if;
  return public._room_json(p_room); end $$;

create or replace function public.room_get(p_room uuid) returns jsonb
language plpgsql security definer set search_path to '' as $$
begin perform public._room_me(p_room); return public._room_json(p_room); end $$;

create or replace function public.room_mine() returns jsonb
language sql security definer set search_path to '' as $$
  select coalesce(jsonb_agg(jsonb_build_object('id', r.id, 'code', r.code, 'mode', r.mode, 'status', r.status, 'round', r.round,
      'me', m.status, 'host', (select name from public.room_members h where h.room_id = r.id and h.user_id = r.host),
      'n', (select count(*) from public.room_members x where x.room_id = r.id and x.status = 'in'),
      'mine', (m.sub->>'n')::int = r.round, 'updated_at', r.updated_at) order by r.updated_at desc), '[]'::jsonb)
  from public.room_members m join public.rooms r on r.id = m.room_id
  where m.user_id = auth.uid() and (r.status <> 'done' or r.updated_at > now() - interval '1 day') $$;

create or replace function public.room_leave(p_room uuid) returns jsonb
language plpgsql security definer set search_path to '' as $$
declare r public.rooms; me uuid := auth.uid(); nh uuid; left_n int; begin
  select * into r from public.rooms where id = p_room for update;
  if not found then return '[]'::jsonb; end if;
  if r.status = 'lobby' or (select status from public.room_members where room_id = p_room and user_id = me) = 'invited' then
    delete from public.room_members where room_id = p_room and user_id = me;
    if r.host = me then
      select user_id into nh from public.room_members where room_id = p_room and status = 'in' order by joined_at limit 1;
      if nh is null then delete from public.rooms where id = p_room; return public.room_mine(); end if;
      update public.rooms set host = nh where id = p_room;
    end if;
  elsif r.status = 'live' then
    update public.room_members set hp = 0, sub = null where room_id = p_room and user_id = me;
    update public.rooms set log = log || jsonb_build_array(jsonb_build_object('n', r.round, 'k', 'left', 'b', me)) where id = p_room;
    select count(*) into left_n from public.room_members where room_id = p_room and status = 'in' and hp > 0
      and coalesce((sub->>'n')::int, 0) <> r.round;
    if left_n = 0 then perform public._room_resolve(p_room); end if;
  end if;
  return public.room_mine(); end $$;

revoke all on function public._room_json(uuid), public._room_me(uuid), public._room_resolve(uuid) from public, anon, authenticated;
revoke all on function public.room_create(text,text[]), public.room_join(text,text[]), public.room_invite(uuid,uuid), public.room_start(uuid),
  public.room_submit(uuid,int,int,int,uuid,text), public.room_resolve(uuid), public.room_get(uuid), public.room_mine(), public.room_leave(uuid) from public, anon;
grant execute on function public.room_create(text,text[]), public.room_join(text,text[]), public.room_invite(uuid,uuid), public.room_start(uuid),
  public.room_submit(uuid,int,int,int,uuid,text), public.room_resolve(uuid), public.room_get(uuid), public.room_mine(), public.room_leave(uuid) to authenticated;
