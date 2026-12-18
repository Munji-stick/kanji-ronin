-- Kanji Ronin duels v3: same questions per round (best answers win a bonus hit), trap cards, ranked monthly seasons.
-- Run once in Supabase > SQL editor (project Kanji-ronin). Safe to run again.

-- 1) Turn with round result + trap card. Wraps pvp_turn2 (unchanged) so old app versions keep working.
create or replace function public.pvp_turn3(p_match uuid, p_right int, p_fast int, p_wrong int, p_moves text[],
                                            p_ms int, p_trap text, p_pool text[])
returns public.matches language plpgsql security definer set search_path to '' as $$
declare me uuid := auth.uid(); m public.matches; ks text; ko text; rn int; a jsonb; b jsonb; cost int;
        r1 int; r2 int; ms1 int; ms2 int; wk text := null; lk text; bonus int; lg jsonb; hp int;
begin
  select * into m from public.matches where id = p_match;
  if not found or (m.p1 <> me and m.p2 <> me) then raise exception 'Duel not found' using errcode = 'P0001'; end if;
  ks := case when me = m.p1 then 'p1' else 'p2' end; ko := case when ks = 'p1' then 'p2' else 'p1' end;
  rn := (m.turn_no + 1) / 2;
  perform public.pvp_turn2(p_match, p_right, p_fast, p_wrong, p_moves);
  select * into m from public.matches where id = p_match for update;
  a := (m.state->ks) - 'trap'; b := m.state->ko; lg := m.log;
  a := jsonb_set(a, '{rr}', jsonb_build_object('n', rn, 'r', least(greatest(coalesce(p_right, 0), 0), 3),
                                               'ms', least(greatest(coalesce(p_ms, 99999), 0), 99999)));
  if a->'pool' is null and p_pool is not null then a := jsonb_set(a, '{pool}', to_jsonb(p_pool[1:300])); end if;
  if m.status = 'active' and p_trap in ('rush', 'fog', 'hard') then
    cost := case p_trap when 'rush' then 3 when 'fog' then 4 else 5 end;
    if (a->>'ki')::int < cost then raise exception 'Not enough Ki for that trap' using errcode = 'P0001'; end if;
    if b ? 'trap' then raise exception 'Your opponent already has a trap waiting' using errcode = 'P0001'; end if;
    a := jsonb_set(a, '{ki}', to_jsonb((a->>'ki')::int - cost)); b := jsonb_set(b, '{trap}', to_jsonb(p_trap));
  end if;
  -- both players answered this round: more right wins, a tie goes to the faster total time
  if m.status = 'active' and (b->'rr'->>'n')::int = rn then
    r1 := (a->'rr'->>'r')::int; r2 := (b->'rr'->>'r')::int; ms1 := (a->'rr'->>'ms')::int; ms2 := (b->'rr'->>'ms')::int;
    if r1 > r2 or (r1 = r2 and r1 > 0 and ms1 < ms2) then wk := ks; lk := ko;
    elsif r2 > r1 or (r1 = r2 and r2 > 0 and ms2 < ms1) then wk := ko; lk := ks; end if;
    if wk is not null then
      if lk = ks then
        bonus := round((a->>'max')::int * 0.06); hp := greatest(0, (a->>'hp')::int - bonus); a := jsonb_set(a, '{hp}', to_jsonb(hp));
      else
        bonus := round((b->>'max')::int * 0.06); hp := greatest(0, (b->>'hp')::int - bonus); b := jsonb_set(b, '{hp}', to_jsonb(hp));
      end if;
      lg := lg || jsonb_build_array(jsonb_build_object('n', m.turn_no - 1, 'by', wk, 'r', greatest(r1, r2), 'w', 0, 'mv', 'sharp',
              'd', bonus, 'h', 0, 'burn', 0, 'fx', '', 'at', extract(epoch from now())::bigint));
      if jsonb_array_length(lg) > 12 then lg := lg - 0; end if;
    end if;
  end if;
  update public.matches set state = jsonb_build_object(ks, a, ko, b), log = lg, updated_at = now(),
    status = case when (a->>'hp')::int <= 0 or (b->>'hp')::int <= 0 then 'done' else m.status end,
    winner = case when m.status = 'done' then m.winner when (b->>'hp')::int <= 0 then me
                  when (a->>'hp')::int <= 0 then case when ks = 'p1' then m.p2 else m.p1 end else null end,
    turn = case when (a->>'hp')::int <= 0 or (b->>'hp')::int <= 0 then null else m.turn end
  where id = p_match returning * into m;
  return m;
end $$;
revoke all on function public.pvp_turn3(uuid,int,int,int,text[],int,text,text[]) from public, anon;
grant execute on function public.pvp_turn3(uuid,int,int,int,text[],int,text,text[]) to authenticated;

-- 2) Ranked seasons: one row per player per month, Elo-style points, updated when any duel ends.
create table if not exists public.pvp_seasons (
  user_id uuid not null references auth.users(id) on delete cascade,
  season text not null, rp int not null default 1000, w int not null default 0, l int not null default 0,
  primary key (user_id, season));
alter table public.pvp_seasons enable row level security;
revoke all on public.pvp_seasons from anon, authenticated;

create or replace function public.pvp_rate() returns trigger
language plpgsql security definer set search_path to '' as $$
declare s text := to_char(now() at time zone 'utc', 'YYYY-MM'); wn uuid; ls uuid; rw int; rl int; d int;
begin
  if new.status = 'done' and old.status = 'active' and new.winner is not null then
    wn := new.winner; ls := case when new.winner = new.p1 then new.p2 else new.p1 end;
    insert into public.pvp_seasons (user_id, season) values (wn, s), (ls, s) on conflict do nothing;
    select rp into rw from public.pvp_seasons where user_id = wn and season = s;
    select rp into rl from public.pvp_seasons where user_id = ls and season = s;
    d := greatest(4, round(32 * (1 - 1 / (1 + power(10, (rl - rw) / 400.0)))));
    update public.pvp_seasons set rp = rp + d, w = w + 1 where user_id = wn and season = s;
    update public.pvp_seasons set rp = greatest(0, rp - d), l = l + 1 where user_id = ls and season = s;
  end if;
  return new;
end $$;
revoke all on function public.pvp_rate() from public, anon, authenticated;
drop trigger if exists pvp_rate on public.matches;
create trigger pvp_rate after update on public.matches for each row execute function public.pvp_rate();

create or replace function public.season_board() returns jsonb
language plpgsql stable security definer set search_path to '' as $$
declare me uuid := auth.uid(); s text := to_char(now() at time zone 'utc', 'YYYY-MM'); top jsonb; mine jsonb;
begin
  if me is null then raise exception 'Not signed in'; end if;
  with r as (select x.user_id, x.rp, x.w, x.l, rank() over (order by x.rp desc, x.w desc) as rk
             from public.pvp_seasons x where x.season = s)
  select coalesce(jsonb_agg(jsonb_build_object('rk', r.rk, 'name', p.name, 'tag', p.tag, 'rp', r.rp, 'w', r.w, 'l', r.l, 'me', r.user_id = me) order by r.rk), '[]')
    into top from r join public.profiles p on p.id = r.user_id where r.rk <= 20;
  with r as (select x.user_id, x.rp, x.w, x.l, rank() over (order by x.rp desc, x.w desc) as rk
             from public.pvp_seasons x where x.season = s)
  select jsonb_build_object('rk', r.rk, 'rp', r.rp, 'w', r.w, 'l', r.l) into mine from r where r.user_id = me;
  return jsonb_build_object('season', s, 'ends', (date_trunc('month', now() at time zone 'utc') + interval '1 month')::date,
    'players', (select count(*) from public.pvp_seasons where season = s), 'top', top, 'me', mine);
end $$;

-- your final rank last month, so the app can hand out the season reward once
create or replace function public.season_reward() returns jsonb
language plpgsql stable security definer set search_path to '' as $$
declare me uuid := auth.uid(); s text := to_char((now() at time zone 'utc') - interval '1 month', 'YYYY-MM'); res jsonb;
begin
  if me is null then raise exception 'Not signed in'; end if;
  with r as (select x.user_id, x.rp, x.w, rank() over (order by x.rp desc, x.w desc) as rk from public.pvp_seasons x where x.season = s)
  select jsonb_build_object('season', s, 'rk', r.rk, 'rp', r.rp, 'w', r.w) into res from r where r.user_id = me;
  return res;
end $$;
revoke all on function public.season_board(), public.season_reward() from public, anon;
grant execute on function public.season_board(), public.season_reward() to authenticated;
