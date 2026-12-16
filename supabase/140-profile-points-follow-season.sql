-- WFA update: profile points follow the leaderboard season. Once the leaderboard is reset at the end of a semester,
-- profile updates count for the next semester, so nobody can earn both semesters' points in one season.
--   Reset in November or December: the rest of the year counts as next spring.
--   Reset from April to July: the rest of that stretch counts as the coming fall.
-- Fall 2026 profile points claimed after the December 2026 reset become those members' Spring 2027 points (they keep them).
-- Run once in Supabase -> SQL Editor, after 139. Safe to run again.

create or replace function public.profile_term() returns date
language sql stable set search_path = public as $$
  select case
    when m >= 11 and reset_on >= make_date(y, 11, 1) then make_date(y + 1, 1, 1)
    when m >= 8 then make_date(y, 8, 1)
    when m >= 4 and reset_on >= make_date(y, 4, 1) then make_date(y, 8, 1)
    else make_date(y, 1, 1) end
  from (select extract(year from d)::int as y, extract(month from d)::int as m,
          (select (lb_since at time zone 'America/Denver')::date from settings where id = 1) as reset_on
        from (select (now() at time zone 'America/Denver')::date as d) a) b;
$$;

do $$
declare since timestamptz;
begin
  select lb_since into since from public.settings where id = 1;
  if since is null then return; end if;
  update public.point_awards set reason = replace(reason, '(Fall 2026)', '(Spring 2027)')
    where created_at >= since and awarded_by = 'system' and reason like 'Profile up to date: %(Fall 2026)';
  update public.profile_checks c set term = date '2027-01-01'
    where c.term = date '2026-08-01' and c.created_at >= since
      and not exists (select 1 from public.profile_checks x where x.email = c.email and x.section = c.section and x.term = date '2027-01-01');
end $$;

select profile_term() as counts_for, profile_term_name() as semester;
