-- WFA update: what members have lined up. On My roadmap a member can say whether they have an internship for this
-- summer, one for the summer after junior year (sophomores), or a full-time job (seniors and graduate students), and
-- where. Their roadmap changes to match. One row per member per school year, so it starts blank each August.
--   * Members read and change only their own row.
--   * Officers see a row only when the member left "Share this with WFA officers" ticked.
-- Paste into Supabase -> SQL Editor -> New query, then Run. Safe to run again.

create table if not exists public.member_placements (
  email text not null,
  cycle int not null,                                                       -- 2026 = August 2026 through July 2027
  summer text not null default '' check (summer in ('', 'yes', 'no')),      -- an internship this (coming) summer
  summer_firm text not null default '' check (char_length(summer_firm) <= 120),
  summer_role text not null default '' check (char_length(summer_role) <= 120),
  next_summer text not null default '' check (next_summer in ('', 'yes', 'no')),   -- sophomores: the summer after junior year
  next_firm text not null default '' check (char_length(next_firm) <= 120),
  next_role text not null default '' check (char_length(next_role) <= 120),
  job text not null default '' check (job in ('', 'accepted', 'offer', 'no')),     -- seniors and graduate students
  job_firm text not null default '' check (char_length(job_firm) <= 120),
  job_role text not null default '' check (char_length(job_role) <= 120),
  share boolean not null default true,                                      -- officers can see it
  updated_at timestamptz not null default now(),
  primary key (email, cycle)
);
alter table public.member_placements enable row level security;

drop policy if exists "members read their own placement" on public.member_placements;
create policy "members read their own placement" on public.member_placements for select to authenticated
  using (email = public.jwt_email());
drop policy if exists "officers read shared placements" on public.member_placements;
create policy "officers read shared placements" on public.member_placements for select to authenticated
  using (share and public.is_officer() and not public.is_test());
drop policy if exists "members add their own placement" on public.member_placements;
create policy "members add their own placement" on public.member_placements for insert to authenticated
  with check (email = public.jwt_email());
drop policy if exists "members change their own placement" on public.member_placements;
create policy "members change their own placement" on public.member_placements for update to authenticated
  using (email = public.jwt_email()) with check (email = public.jwt_email());
drop policy if exists "members remove their own placement" on public.member_placements;
create policy "members remove their own placement" on public.member_placements for delete to authenticated
  using (email = public.jwt_email());

revoke all on public.member_placements from anon, authenticated;
grant select, insert, update, delete on public.member_placements to authenticated;
grant select, insert, update, delete on public.member_placements to service_role;
notify pgrst, 'reload schema';

-- Check: should show one row with placements_ready = true and policies = 5.
select exists (select 1 from information_schema.tables where table_schema = 'public' and table_name = 'member_placements') as placements_ready,
  (select count(*) from pg_policies where schemaname = 'public' and tablename = 'member_placements') as policies;
