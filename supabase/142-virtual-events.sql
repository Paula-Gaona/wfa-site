-- WFA update: virtual events. Any event can be virtual, with a join link that only officers and people who signed up
-- can see. The automatic emails function sends the link to everyone who signs up (and again if it changes).
-- Events we host use the check-in code as usual. For virtual events another organization hosts, members send a
-- screenshot of themselves attending, an officer reviews it, and approving it gives them the event's points.
-- Run once in Supabase -> SQL Editor, after 141. Safe to run again. Then deploy the new auto-emails function.

alter table public.events add column if not exists is_virtual boolean not null default false;

-- ---------- The join link ----------
-- Whether the person signed in is signed up for an event: an RSVP, or a confirmed spot on an accepted team.
create or replace function public.signed_up_for(p_event uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from rsvps r where r.event_id = p_event and r.email = public.jwt_email())
      or exists (select 1 from case_team_members cm join case_teams t on t.id = cm.team_id
                 where cm.event_id = p_event and cm.email = public.jwt_email() and cm.confirmed and t.status = 'in')
$$;
revoke execute on function public.signed_up_for(uuid) from public, anon;
grant execute on function public.signed_up_for(uuid) to authenticated;

create table if not exists public.event_links (
  event_id uuid primary key references public.events (id) on delete cascade,
  url text not null check (url ~* '^https?://[^[:space:]]+$' and char_length(url) <= 2000)
);
alter table public.event_links enable row level security;
drop policy if exists "officers manage join links" on public.event_links;
create policy "officers manage join links" on public.event_links for all to authenticated
  using (public.is_officer()) with check (public.is_officer());
drop policy if exists "test admin manages test join links" on public.event_links;
create policy "test admin manages test join links" on public.event_links for all to authenticated
  using (public.is_test_admin() and exists (select 1 from public.events e where e.id = event_id and e.test))
  with check (public.is_test_admin() and exists (select 1 from public.events e where e.id = event_id and e.test));
drop policy if exists "signed up people read join links" on public.event_links;
create policy "signed up people read join links" on public.event_links for select to authenticated
  using (public.signed_up_for(event_id));
revoke all on public.event_links from anon, authenticated;
grant select, insert, update, delete on public.event_links to authenticated;
grant select, insert, update, delete on public.event_links to service_role;

-- Which link each person was last emailed, so nobody gets the same one twice.
create table if not exists public.event_link_sent (
  event_id uuid not null references public.events (id) on delete cascade,
  email text not null,
  url text not null,
  sent_at timestamptz not null default now(),
  primary key (event_id, email)
);
alter table public.event_link_sent enable row level security;
revoke all on public.event_link_sent from anon, authenticated;
grant select, insert, update, delete on public.event_link_sent to service_role;

-- Someone who cancels and signs up again gets the link again.
create or replace function public.forget_link_sent() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  delete from event_link_sent where event_id = old.event_id and email = old.email;
  return old;
end $$;
drop trigger if exists forget_link_sent on public.rsvps;
create trigger forget_link_sent after delete on public.rsvps for each row execute function public.forget_link_sent();
drop trigger if exists forget_link_sent on public.guest_rsvps;
create trigger forget_link_sent after delete on public.guest_rsvps for each row execute function public.forget_link_sent();

-- Everyone signed up for a virtual event who hasn't been emailed its current link yet.
create or replace function public.virtual_links_due()
returns table (event_id uuid, email text, first text, guest boolean, earns boolean, changed boolean, url text,
  title text, cat text, date date, start_time time, end_time time, host text, points int)
language sql stable security definer set search_path = public as $$
  with people as (
    select r.event_id as ev, r.email as em, coalesce(m.first, '') as fn, false as is_guest
      from rsvps r left join members m on m.email = r.email
    union
    select cm.event_id, cm.email, coalesce(m.first, ''), false
      from case_team_members cm join case_teams t on t.id = cm.team_id and t.status = 'in'
      left join members m on m.email = cm.email where cm.confirmed
    union
    select g.event_id, g.email, coalesce(g.first, ''), true
      from guest_rsvps g where not exists (select 1 from rsvps r where r.event_id = g.event_id and r.email = g.email)
  )
  select e.id, p.em, p.fn, p.is_guest,
    not p.is_guest and not exists (select 1 from access_list al where al.email = p.em),
    s.email is not null, l.url, e.title, e.cat, e.date, e.start_time, e.end_time, coalesce(e.host, ''),
    event_points_of(e.cat, e.points)
  from people p
  join events e on e.id = p.ev and e.is_virtual and not e.draft and not e.test
    and (e.date + e.end_time) at time zone 'America/Denver' > now()
  join event_links l on l.event_id = e.id
  left join event_link_sent s on s.event_id = e.id and s.email = p.em
  where s.email is null or s.url <> l.url
  order by e.date, e.start_time
  limit 500
$$;
revoke execute on function public.virtual_links_due() from public, anon, authenticated;
grant execute on function public.virtual_links_due() to service_role;

-- ---------- Screenshots for virtual events someone else hosts ----------
alter table public.attendance_claims add column if not exists proof text not null default '';
alter table public.attendance_claims add column if not exists reason text not null default '';
alter table public.attendance_claims add column if not exists told_at timestamptz;   -- when they were told it wasn't approved
alter table public.attendance_claims drop constraint if exists attendance_claims_status_check;
alter table public.attendance_claims add constraint attendance_claims_status_check check (status in ('pending', 'denied', 'approved'));

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('event-proofs', 'event-proofs', false, 5242880, array['image/jpeg'])
on conflict (id) do update set public = excluded.public, file_size_limit = excluded.file_size_limit, allowed_mime_types = excluded.allowed_mime_types;

-- Whether the person signed in can send a screenshot for this event now: from the start until 48 hours after the end
-- (or 48 hours after an officer turned one down). Returns 'ok' or why not.
create or replace function public.proof_state(p_event uuid) returns text
language plpgsql stable security definer set search_path = public as $$
declare me text := public.jwt_email(); e events; c attendance_claims; due timestamptz;
begin
  if auth.uid() is null or me is null then return 'signin'; end if;
  select * into e from events where id = p_event;
  if e.id is null or e.draft or e.test <> public.is_test() or e.cat = 'officer_meeting' or not e.is_virtual
     or (coalesce(e.host, '') = '' and e.reg_mode <> 'link') then return 'missing'; end if;
  if exists (select 1 from attendance a where a.event_id = p_event and a.email = me) then return 'here'; end if;
  if now() < (e.date + e.start_time) at time zone 'America/Denver' then return 'early'; end if;
  select * into c from attendance_claims x where x.event_id = p_event and x.email = me;
  due := (e.date + e.end_time) at time zone 'America/Denver' + interval '48 hours';
  if c.status = 'denied' and c.reviewed_at is not null then due := greatest(due, c.reviewed_at + interval '48 hours'); end if;
  if now() > due then return 'late'; end if;
  return 'ok';
end $$;
revoke execute on function public.proof_state(uuid) from public, anon;
grant execute on function public.proof_state(uuid) to authenticated;

-- Each person has one file per event: <event id>/<their user id>.jpg. Sending another one replaces it.
create or replace function public.proof_file_ok(p_name text) returns boolean
language plpgsql stable security definer set search_path = public as $$
begin
  if auth.uid() is null or p_name !~ '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}/[0-9a-f-]{36}\.jpg$' then return false; end if;
  if split_part(p_name, '/', 2) <> auth.uid()::text || '.jpg' then return false; end if;
  return public.proof_state(split_part(p_name, '/', 1)::uuid) = 'ok';
end $$;
revoke execute on function public.proof_file_ok(text) from public, anon;
grant execute on function public.proof_file_ok(text) to authenticated;

drop policy if exists "members send attendance screenshots" on storage.objects;
create policy "members send attendance screenshots" on storage.objects for insert to authenticated
  with check (bucket_id = 'event-proofs' and public.proof_file_ok(name));
drop policy if exists "members replace attendance screenshots" on storage.objects;
create policy "members replace attendance screenshots" on storage.objects for update to authenticated
  using (bucket_id = 'event-proofs' and public.proof_file_ok(name)) with check (bucket_id = 'event-proofs' and public.proof_file_ok(name));
drop policy if exists "own or officers read attendance screenshots" on storage.objects;
create policy "own or officers read attendance screenshots" on storage.objects for select to authenticated
  using (bucket_id = 'event-proofs' and (public.is_officer() or split_part(name, '/', 2) = auth.uid()::text || '.jpg'));

-- Sends the uploaded screenshot for review. Sending another one after being turned down puts it back on the list.
create or replace function public.submit_attendance_proof(p_event uuid) returns text
language plpgsql security definer set search_path = public as $$
declare st text := public.proof_state(p_event); path text := p_event::text || '/' || auth.uid()::text || '.jpg';
begin
  if st <> 'ok' then return st; end if;
  if not exists (select 1 from storage.objects o where o.bucket_id = 'event-proofs' and o.name = path) then return 'nofile'; end if;
  insert into attendance_claims (event_id, email, proof) values (p_event, public.jwt_email(), path)
  on conflict (event_id, email) do update set proof = excluded.proof, status = 'pending', reason = '', created_at = now(),
    reviewed_by = null, reviewed_at = null, told_at = null;
  return 'ok';
end $$;
revoke execute on function public.submit_attendance_proof(uuid) from public, anon;
grant execute on function public.submit_attendance_proof(uuid) to authenticated;

-- Same as 110-guest-attendance-claims.sql, with a reason when a screenshot is turned down. Officers can't review their own.
drop function if exists public.review_attendance_claim(uuid, text, boolean);
create or replace function public.review_attendance_claim(p_event uuid, p_email text, p_ok boolean, p_reason text default '') returns text
language plpgsql security definer set search_path = public as $$
declare c attendance_claims;
begin
  if not public.is_officer() then return 'officers'; end if;
  select * into c from attendance_claims where event_id = p_event and email = p_email;
  if c.email is null then return 'missing'; end if;
  if c.proof <> '' then
    if c.email = public.jwt_email() then return 'self'; end if;
    if c.status <> 'pending' then return 'done'; end if;
    if p_ok then insert into attendance (event_id, email) values (p_event, p_email) on conflict do nothing; end if;
    update attendance_claims set status = case when p_ok then 'approved' else 'denied' end, reason = left(trim(coalesce(p_reason, '')), 300),
      reviewed_by = public.jwt_email(), reviewed_at = now(), told_at = null
    where event_id = p_event and email = p_email;
    return 'ok';
  end if;
  if p_ok then
    if c.guest then
      insert into guest_checkins (event_id, first, last, email) values (p_event, c.first, c.last, c.email)
      on conflict (event_id, email) do nothing;
    else
      insert into attendance (event_id, email) values (p_event, p_email) on conflict do nothing;
    end if;
    delete from attendance_claims where event_id = p_event and email = p_email;
  else
    update attendance_claims set status = 'denied', reviewed_by = public.jwt_email(), reviewed_at = now()
    where event_id = p_event and email = p_email;
  end if;
  return 'ok';
end $$;
revoke execute on function public.review_attendance_claim(uuid, text, boolean, text) from public, anon;
grant execute on function public.review_attendance_claim(uuid, text, boolean, text) to authenticated;

-- Same as 125-hosted-event-attendance.sql, except officers can add people to a virtual event someone else hosts (by
-- approving a screenshot or uploading the host's attendance list). Members still can't check themselves in.
create or replace function public.checkin_mode_guard() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then return new; end if;   -- run from the SQL Editor, not by someone on the site
  if exists (select 1 from events e where e.id = new.event_id and (e.reg_mode = 'link' or coalesce(e.host, '') <> '')
      and not (e.is_virtual and public.is_officer())) then
    raise exception 'This event is run by another organization, so there''s no WFA check-in.';
  end if;
  return new;
end $$;

-- This should show: true, 1, 0
select exists (select 1 from information_schema.columns where table_name = 'events' and column_name = 'is_virtual') as virtual_ready,
  (select count(*) from storage.buckets where id = 'event-proofs') as screenshot_folder,
  (select count(*) from public.virtual_links_due()) as links_waiting;
