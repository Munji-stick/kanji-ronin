-- Kanji Ronin premium access (writing practice and later premium features).
-- Premium is granted per email address. Only the dashboard / service role can add grants;
-- players can only ask "am I premium?" through is_premium().
create table if not exists public.premium_grants(
  email text primary key,
  note text,
  created_at timestamptz not null default now()
);
alter table public.premium_grants enable row level security;
revoke all on public.premium_grants from anon, authenticated;

create or replace function public.is_premium() returns boolean
language sql stable security definer set search_path = public, auth as $$
  select exists(
    select 1 from public.premium_grants g
    join auth.users u on lower(u.email) = lower(g.email)
    where u.id = auth.uid() and u.email_confirmed_at is not null
  );
$$;
revoke execute on function public.is_premium() from public, anon;
grant execute on function public.is_premium() to authenticated;

-- Grant free premium (run in the SQL editor, never commit real emails):
-- insert into public.premium_grants(email, note) values ('someone@example.com', 'free') on conflict do nothing;
