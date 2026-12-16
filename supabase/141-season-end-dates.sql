-- WFA update: leaderboard seasons with set end dates. A season ends at 11:59 PM (Mountain Time) on its last day: the
-- standings are saved to past seasons and the next one starts. The auto-emails function ends it, sends members a last
-- call a week before and a notification the day before, and tells the presidents who won.
-- Admins set the dates in Admin -> Leaderboard seasons. Starts with Spring 2027, ending May 5, 2027.
-- Run once in Supabase -> SQL Editor, after 140. Safe to run again.

create table if not exists public.leaderboard_plan (
  ends_on date primary key,                                     -- the season's last day
  name text not null check (char_length(trim(name)) between 1 and 80),
  last_call_at timestamptz,                                     -- when each message went out, and when it ended
  last_day_at timestamptz,
  ended_at timestamptz
);
alter table public.leaderboard_plan enable row level security;
drop policy if exists "members read season dates" on public.leaderboard_plan;
create policy "members read season dates" on public.leaderboard_plan for select to authenticated using (true);
drop policy if exists "admins add season dates" on public.leaderboard_plan;
create policy "admins add season dates" on public.leaderboard_plan for insert to authenticated
  with check (public.is_admin() and ends_on >= (now() at time zone 'America/Denver')::date);
drop policy if exists "admins remove season dates" on public.leaderboard_plan;
create policy "admins remove season dates" on public.leaderboard_plan for delete to authenticated using (public.is_admin() and ended_at is null);
revoke all on public.leaderboard_plan from anon, authenticated;
grant select, delete on public.leaderboard_plan to authenticated;
grant insert (ends_on, name) on public.leaderboard_plan to authenticated;
grant select, insert, update, delete on public.leaderboard_plan to service_role;

insert into public.leaderboard_plan (ends_on, name)
select date '2027-05-05', 'Spring 2027' where not exists (select 1 from public.leaderboard_plan);

-- Ends the season whose last day has passed. Points earned up to midnight count for it, even if this runs a little
-- later. Returns its name and who finished first (null when nothing is due). Only the auto-emails function calls it.
create or replace function public.end_due_season() returns jsonb
language plpgsql security definer set search_path = public as $$
declare d leaderboard_plan; since timestamptz; cut timestamptz; board jsonb;
begin
  select * into d from leaderboard_plan
    where ended_at is null and ((ends_on + 1)::timestamp at time zone 'America/Denver') <= now()
    order by ends_on limit 1 for update skip locked;
  if d.ends_on is null then return null; end if;
  cut := (d.ends_on + 1)::timestamp at time zone 'America/Denver';
  update leaderboard_plan set ended_at = now() where ends_on = d.ends_on;
  select lb_since into since from settings where id = 1;
  if since >= cut then return null; end if;   -- the leaderboard was already reset after that day
  select coalesce(jsonb_agg(to_jsonb(s) order by s.points desc, s.events desc, s.last), '[]'::jsonb) into board
    from lb_standings(since, cut) s where s.events > 0 or s.points <> 0;
  insert into leaderboard_seasons (name, started_at, ended_at, created_by, standings) values (trim(d.name), since, cut - interval '1 second', 'system', board);
  update settings set lb_since = cut where id = 1;
  insert into change_log (who, text) values ('leaderboard', 'Ended the ' || trim(d.name) || ' leaderboard season and started a new one');
  return jsonb_build_object('name', trim(d.name), 'ranked', jsonb_array_length(board), 'points', coalesce((board->0->>'points')::int, 0),
    'winners', coalesce((select jsonb_agg(r->>'first' || ' ' || (r->>'last')) from jsonb_array_elements(board) r
      where (r->>'points')::int = (board->0->>'points')::int and (r->>'points')::int > 0), '[]'::jsonb));
end $$;
revoke execute on function public.end_due_season() from public, anon, authenticated;
grant execute on function public.end_due_season() to service_role;

-- What the last call says: every ranked member's points, rank, and unclaimed profile points, and the events left.
create or replace function public.season_last_call(p_ends date) returns jsonb
language sql stable security definer set search_path = public as $$
  with board as (
    select s.email, s.points, rank() over (order by s.points desc) as place,
      (select coalesce(sum(profile_section_points(x)), 0) from unnest(array['year', 'majors', 'careers', 'jobs', 'resume']) x
        where not exists (select 1 from profile_checks c where c.email = lower(s.email) and c.section = x and c.term = profile_term())) as profile
    from lb_standings((select lb_since from settings where id = 1), null) s
  )
  select jsonb_build_object(
    'top', (select coalesce(max(points), 0) from board),
    'leaders', (select count(*) from board where place = 1),
    'members', (select coalesce(jsonb_agg(to_jsonb(b)), '[]'::jsonb) from board b),
    'events', (select coalesce(jsonb_agg(jsonb_build_object('title', e.title, 'date', e.date, 'start', e.start_time, 'points', event_points_of(e.cat, e.points)) order by e.date, e.start_time), '[]'::jsonb)
      from events e where not e.draft and not e.test and e.cat <> 'officer_meeting' and e.date <= p_ends
        and (e.date + e.start_time) at time zone 'America/Denver' > now()
        and coalesce(e.host, '') = '' and coalesce(e.reg_mode, 'rsvp') <> 'link' and event_points_of(e.cat, e.points) > 0));
$$;
revoke execute on function public.season_last_call(date) from public, anon, authenticated;
grant execute on function public.season_last_call(date) to service_role;

-- Ending a season early by hand also closes its set date, so it doesn't end twice.
create or replace function public.reset_leaderboard(season_name text)
returns void language plpgsql security definer set search_path = public as $$
declare since timestamptz;
begin
  if not is_admin() then raise exception 'Only admins can reset the leaderboard.'; end if;
  if coalesce(trim(season_name), '') = '' then raise exception 'Give the season a name, like Fall 2026.'; end if;
  select lb_since into since from settings where id = 1;
  insert into leaderboard_seasons (name, started_at, ended_at, created_by, standings)
  values (trim(season_name), since, now(), jwt_email(), coalesce((
    select jsonb_agg(to_jsonb(s) order by s.points desc, s.events desc, s.last)
    from lb_standings(since, now()) s where s.events > 0 or s.points <> 0), '[]'::jsonb));
  update settings set lb_since = now() where id = 1;
  update leaderboard_plan set ended_at = now() where ended_at is null and lower(trim(name)) = lower(trim(season_name));
end $$;
grant execute on function public.reset_leaderboard(text) to authenticated;

select name, ends_on as last_day from public.leaderboard_plan where ended_at is null order by ends_on;
