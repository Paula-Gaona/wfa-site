-- Terms for officers who serve a set time (faculty advisors). Before the term starts and after it ends, the person has
-- no officer access, even though they are still on the access list. Empty dates mean no limit. Admins are never limited.
-- Run once in Supabase -> SQL Editor. Safe to run again.

alter table public.officer_profiles add column if not exists term_start date;
alter table public.officer_profiles add column if not exists term_end date;

-- The role everything else is built on: an officer outside their term counts as a member.
create or replace function public.my_role() returns text
language sql stable security definer set search_path = public as $$
  select case when auth.uid() is null then 'guest'
    else coalesce((
      select case when a.role = 'officer' and exists (
          select 1 from officer_profiles p where p.email = a.email
            and ((p.term_start is not null and p.term_start > (now() at time zone 'America/Denver')::date)
              or (p.term_end is not null and p.term_end < (now() at time zone 'America/Denver')::date)))
        then 'member' else a.role end
      from access_list a where a.email = jwt_email()), 'member') end
$$;

-- Only admins can set a term (same rule as rank, branch, title, and publishing rights).
create or replace function public.guard_officer_profile() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  -- Admins, the invite-officer function (service role), and the SQL editor are trusted.
  if not (public.is_admin() or coalesce(auth.role(), '') = 'service_role' or session_user <> 'authenticator') then
    if tg_op = 'INSERT' then
      new.tier := 'officer'; new.branch := ''; new.can_publish := false; new.term_start := null; new.term_end := null;
    else
      new.tier := old.tier; new.branch := old.branch; new.title := old.title; new.can_publish := old.can_publish;
      new.term_start := old.term_start; new.term_end := old.term_end;
    end if;
  end if;
  return new;
end $$;

-- The site reads profiles through this view, which has to be rebuilt to include the new columns (same as 93).
drop view if exists public.officers_public;
create view public.officers_public as
  select p.*, a.role,
    coalesce(m.majors, '{}') as majors,
    coalesce(m.minor, '') as minor
  from public.officer_profiles p
  join public.access_list a using (email)
  left join public.members m on m.email = p.email;
grant select on public.officers_public to anon, authenticated;
