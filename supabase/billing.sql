-- Kanji Ronin: Google Play purchases (Premium). Run once in the Supabase SQL editor.
-- The edge function play-verify (service role) checks each purchase token with Google and writes it here.
-- Players can't read or write this table; they only ask is_premium().
create table if not exists public.play_purchases(
  token text primary key,
  user_id uuid references auth.users(id) on delete cascade,
  product text not null,
  kind text not null check (kind in ('subs','inapp')),
  state text not null,                 -- active | canceled (still paid up) | expired | pending | refunded
  expires_at timestamptz,              -- null for the lifetime purchase
  order_id text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index if not exists play_purchases_user on public.play_purchases(user_id);
alter table public.play_purchases enable row level security;
revoke all on public.play_purchases from anon, authenticated;

-- Premium = a free grant by confirmed email (Munji, Charlie) OR a paid Play purchase that is still valid.
-- Works for guest (anonymous) accounts too, so buyers don't need an email.
create or replace function public.is_premium() returns boolean
language sql stable security definer set search_path = public, auth as $$
  select exists(
    select 1 from public.premium_grants g
    join auth.users u on lower(u.email) = lower(g.email)
    where u.id = auth.uid() and u.email_confirmed_at is not null
  ) or exists(
    select 1 from public.play_purchases p
    where p.user_id = auth.uid() and p.state in ('active','canceled')
      and (p.expires_at is null or p.expires_at > now())
  );
$$;
revoke execute on function public.is_premium() from public, anon;
grant execute on function public.is_premium() to authenticated;
