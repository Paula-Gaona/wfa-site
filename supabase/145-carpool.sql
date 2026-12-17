-- WFA update: carpool. An event can say how people are getting there. When it's set to carpool, people who RSVP'd can
-- offer a ride, ask a driver for a seat (the driver accepts or declines), or say they need one.
--   * Before a driver accepts: riders see the driver's name, general area, times, and open seats.
--   * After: the exact meeting spot, the car and its picture, and a group chat for that car.
-- These tables can't be read directly. The functions below decide who sees what.
-- Run once in Supabase -> SQL Editor, after 144. Safe to run again. Then deploy the new auto-emails function.

alter table public.events add column if not exists travel text not null default '' check (travel in ('', 'provided', 'carpool'));
alter table public.events add column if not exists travel_note text not null default '' check (char_length(travel_note) <= 300);

-- ---------- Tables ----------
create table if not exists public.carpool_rides (
  id uuid primary key default gen_random_uuid(),
  event_id uuid not null references public.events (id) on delete cascade,
  driver text not null,
  seats int not null check (seats between 1 and 7),
  area text not null check (char_length(area) between 1 and 80),          -- everyone who RSVP'd sees this
  place text not null check (char_length(place) between 1 and 200),       -- accepted riders only
  car text not null check (char_length(car) between 1 and 80),            -- accepted riders only, like the picture
  photo text not null,                                                    -- in the carpool-cars folder
  meet_at time not null,
  leave_at time not null,
  round_trip boolean not null default true,
  back_at time,
  note text not null default '' check (char_length(note) <= 300),
  chat_id uuid references public.chats (id) on delete set null,
  created_at timestamptz not null default now(),
  reminded_at timestamptz,
  unique (event_id, driver),
  check (leave_at - meet_at >= interval '15 minutes')
);
create table if not exists public.carpool_requests (
  id uuid primary key default gen_random_uuid(),
  ride_id uuid not null references public.carpool_rides (id) on delete cascade,
  event_id uuid not null references public.events (id) on delete cascade,
  rider text not null,
  note text not null default '' check (char_length(note) <= 300),
  status text not null default 'pending' check (status in ('pending', 'accepted', 'declined')),
  created_at timestamptz not null default now(),
  nudged_at timestamptz,
  unique (ride_id, rider)
);
create unique index if not exists carpool_one_seat_each on public.carpool_requests (event_id, rider) where status = 'accepted';
create table if not exists public.carpool_needs (
  event_id uuid not null references public.events (id) on delete cascade,
  email text not null,
  area text not null default '' check (char_length(area) <= 80),
  created_at timestamptz not null default now(),
  primary key (event_id, email)
);
-- Messages waiting to go out. The automatic emails function sends them within about 10 minutes.
create table if not exists public.carpool_notes (
  id uuid primary key default gen_random_uuid(),
  event_id uuid not null references public.events (id) on delete cascade,
  to_email text not null,
  subject text not null,
  body text not null,
  created_at timestamptz not null default now(),
  sent_at timestamptz
);
alter table public.carpool_rides enable row level security;
alter table public.carpool_requests enable row level security;
alter table public.carpool_needs enable row level security;
alter table public.carpool_notes enable row level security;
revoke all on public.carpool_rides, public.carpool_requests, public.carpool_needs, public.carpool_notes from anon, authenticated;
grant select, insert, update, delete on public.carpool_rides, public.carpool_requests, public.carpool_needs, public.carpool_notes to service_role;

-- ---------- Helpers (not callable from the site) ----------
create or replace function public.carpool_name(p_email text) returns text
language sql stable security definer set search_path = public as $$
  select coalesce((select nullif(trim(m.first || ' ' || m.last), '') from members m where m.email = p_email), 'A member');
$$;
create or replace function public.carpool_time(t time) returns text
language sql immutable as $$ select to_char(date '2000-01-01' + t, 'FMHH12:MI AM'); $$;
create or replace function public.carpool_tell(p_event uuid, p_to text, p_subject text, p_body text) returns void
language sql security definer set search_path = public as $$
  insert into carpool_notes (event_id, to_email, subject, body) values (p_event, p_to, p_subject, p_body);
$$;
-- Everything an accepted rider needs to know.
create or replace function public.carpool_details(r public.carpool_rides) returns text
language sql stable security definer set search_path = public as $$
  select 'Date: ' || (select to_char(e.date, 'FMDay, FMMonth FMDD') from events e where e.id = r.event_id)
    || E'\nBe there at: ' || carpool_time(r.meet_at)
    || E'\nLeaving at: ' || carpool_time(r.leave_at) || ' (the car won''t wait past this)'
    || E'\nWhere: ' || r.place || E'\nCar: ' || r.car
    || case when not r.round_trip then E'\nRide back: not included, so plan your own way back'
            when r.back_at is null then E'\nRide back: yes'
            else E'\nHeading back: around ' || carpool_time(r.back_at) end
    || case when r.note <> '' then E'\nNote: ' || r.note else '' end;
$$;
-- Takes a ride down and tells the people it affects. p_why finishes "Your ride with <driver> ...".
create or replace function public.carpool_drop_ride(p_ride uuid, p_why text) returns void
language plpgsql security definer set search_path = public as $$
declare r carpool_rides; q record; t text;
begin
  select * into r from carpool_rides where id = p_ride;
  if r.id is null then return; end if;
  select title into t from events where id = r.event_id;
  for q in select x.rider, x.status from carpool_requests x where x.ride_id = r.id and x.status in ('accepted', 'pending') loop
    perform carpool_tell(r.event_id, q.rider, case when q.status = 'accepted' then 'Your ride to ' || t || ' was canceled' else 'That ride to ' || t || ' isn''t available' end,
      case when q.status = 'accepted' then 'Your ride with ' else 'The ride you asked for with ' end || carpool_name(r.driver) || ' ' || p_why
      || ' See the event page to ask another driver or say you need a ride.');
  end loop;
  delete from carpool_rides where id = r.id;
end $$;
-- Takes one person out of a car, and out of its chat.
create or replace function public.carpool_drop_rider(p_req uuid) returns void
language plpgsql security definer set search_path = public as $$
declare q carpool_requests;
begin
  delete from carpool_requests where id = p_req returning * into q;
  if q.status = 'accepted' then
    delete from chat_members cm using carpool_rides c where c.id = q.ride_id and cm.chat_id = c.chat_id and cm.email = q.rider;
  end if;
end $$;
revoke execute on function public.carpool_name(text) from public, anon, authenticated;
revoke execute on function public.carpool_tell(uuid, text, text, text) from public, anon, authenticated;
revoke execute on function public.carpool_details(public.carpool_rides) from public, anon, authenticated;
revoke execute on function public.carpool_drop_ride(uuid, text) from public, anon, authenticated;
revoke execute on function public.carpool_drop_rider(uuid) from public, anon, authenticated;

-- Whether the person signed in can use this event's carpool right now. 'ok' or why not.
create or replace function public.carpool_state(p_event uuid) returns text
language plpgsql stable security definer set search_path = public as $$
declare e events;
begin
  if auth.uid() is null or public.jwt_email() is null then return 'signin'; end if;
  select * into e from events where id = p_event;
  if e.id is null or e.draft or e.travel <> 'carpool' or e.test <> public.is_test() then return 'missing'; end if;
  if not public.signed_up_for(p_event) then return 'norsvp'; end if;
  if now() >= (e.date + e.start_time) at time zone 'America/Denver' then return 'started'; end if;
  return 'ok';
end $$;
revoke execute on function public.carpool_state(uuid) from public, anon;
grant execute on function public.carpool_state(uuid) to authenticated;

-- ---------- Car pictures: <event id>/<the driver's user id>.jpg ----------
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('carpool-cars', 'carpool-cars', false, 5242880, array['image/jpeg'])
on conflict (id) do update set public = excluded.public, file_size_limit = excluded.file_size_limit, allowed_mime_types = excluded.allowed_mime_types;

create or replace function public.carpool_photo_ok(p_name text) returns boolean
language plpgsql stable security definer set search_path = public as $$
begin
  if auth.uid() is null or p_name !~ '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}/[0-9a-f-]{36}\.jpg$' then return false; end if;
  if split_part(p_name, '/', 2) <> auth.uid()::text || '.jpg' then return false; end if;
  return public.carpool_state(split_part(p_name, '/', 1)::uuid) = 'ok';
end $$;
-- The driver, and riders the driver accepted.
create or replace function public.carpool_photo_seen(p_name text) returns boolean
language sql stable security definer set search_path = public as $$
  select auth.uid() is not null and (split_part(p_name, '/', 2) = auth.uid()::text || '.jpg' or exists (
    select 1 from carpool_rides c join carpool_requests x on x.ride_id = c.id
    where c.photo = p_name and x.rider = public.jwt_email() and x.status = 'accepted'));
$$;
revoke execute on function public.carpool_photo_ok(text) from public, anon;
revoke execute on function public.carpool_photo_seen(text) from public, anon;
grant execute on function public.carpool_photo_ok(text), public.carpool_photo_seen(text) to authenticated;

drop policy if exists "drivers add car pictures" on storage.objects;
create policy "drivers add car pictures" on storage.objects for insert to authenticated
  with check (bucket_id = 'carpool-cars' and public.carpool_photo_ok(name));
drop policy if exists "drivers replace car pictures" on storage.objects;
create policy "drivers replace car pictures" on storage.objects for update to authenticated
  using (bucket_id = 'carpool-cars' and public.carpool_photo_ok(name)) with check (bucket_id = 'carpool-cars' and public.carpool_photo_ok(name));
drop policy if exists "drivers and accepted riders see car pictures" on storage.objects;
create policy "drivers and accepted riders see car pictures" on storage.objects for select to authenticated
  using (bucket_id = 'carpool-cars' and public.carpool_photo_seen(name));

-- ---------- What people do ----------
-- Offer a ride, or change yours.
create or replace function public.carpool_offer(p_event uuid, p_seats int, p_area text, p_place text, p_car text, p_leave time, p_meet time,
  p_back boolean, p_back_at time, p_note text) returns text
language plpgsql security definer set search_path = public as $$
declare me text := public.jwt_email(); st text := public.carpool_state(p_event); old carpool_rides; r carpool_rides; n int; q record; t text;
  path text := p_event::text || '/' || auth.uid()::text || '.jpg';
begin
  if st <> 'ok' then return st; end if;
  perform pg_advisory_xact_lock(hashtext('carpool' || p_event::text));
  p_area := left(trim(coalesce(p_area, '')), 80); p_place := left(trim(coalesce(p_place, '')), 200);
  p_car := left(trim(coalesce(p_car, '')), 80); p_note := left(trim(coalesce(p_note, '')), 300);
  if p_area = '' or p_place = '' or p_car = '' or p_leave is null or p_meet is null then return 'fields'; end if;
  if p_seats is null or p_seats < 1 or p_seats > 7 then return 'seats'; end if;
  if p_leave - p_meet < interval '15 minutes' then return 'meet'; end if;
  if not exists (select 1 from storage.objects o where o.bucket_id = 'carpool-cars' and o.name = path) then return 'nophoto'; end if;
  if exists (select 1 from carpool_requests x where x.event_id = p_event and x.rider = me and x.status = 'accepted') then return 'riding'; end if;
  select * into old from carpool_rides x where x.event_id = p_event and x.driver = me;
  if old.id is null then
    insert into carpool_rides (event_id, driver, seats, area, place, car, photo, meet_at, leave_at, round_trip, back_at, note)
    values (p_event, me, p_seats, p_area, p_place, p_car, path, p_meet, p_leave, coalesce(p_back, true), case when coalesce(p_back, true) then p_back_at end, p_note);
    delete from carpool_needs x where x.event_id = p_event and x.email = me;
    delete from carpool_requests x where x.event_id = p_event and x.rider = me and x.status = 'pending';
    return 'ok';
  end if;
  select count(*) into n from carpool_requests x where x.ride_id = old.id and x.status = 'accepted';
  if p_seats < n then return 'taken'; end if;
  update carpool_rides x set seats = p_seats, area = p_area, place = p_place, car = p_car, photo = path, meet_at = p_meet, leave_at = p_leave,
    round_trip = coalesce(p_back, true), back_at = case when coalesce(p_back, true) then p_back_at end, note = p_note
  where x.id = old.id returning x.* into r;
  select title into t from events where id = p_event;
  if old.place <> r.place or old.car <> r.car or old.meet_at <> r.meet_at or old.leave_at <> r.leave_at
     or old.round_trip <> r.round_trip or old.back_at is distinct from r.back_at then
    for q in select x.rider from carpool_requests x where x.ride_id = r.id and x.status = 'accepted' loop
      perform carpool_tell(p_event, q.rider, 'Your ride to ' || t || ' changed', carpool_name(me) || E' changed your ride. Here''s the latest:\n\n' || carpool_details(r));
    end loop;
  end if;
  if old.meet_at <> r.meet_at or old.leave_at <> r.leave_at or old.area <> r.area then
    for q in select x.rider from carpool_requests x where x.ride_id = r.id and x.status = 'pending' loop
      perform carpool_tell(p_event, q.rider, 'A ride you asked for changed', carpool_name(me) || ' changed their ride to ' || t || '. It now leaves from ' || r.area
        || ' at ' || carpool_time(r.leave_at) || ', and riders should be there at ' || carpool_time(r.meet_at) || '. If that doesn''t work, take back your request on the event page.');
    end loop;
  end if;
  return 'ok';
end $$;

-- Take a ride down: the driver, or an officer.
create or replace function public.carpool_cancel(p_ride uuid) returns text
language plpgsql security definer set search_path = public as $$
declare me text := public.jwt_email(); r carpool_rides; e events;
begin
  select * into r from carpool_rides where id = p_ride;
  if auth.uid() is null or r.id is null then return 'gone'; end if;
  select * into e from events where id = r.event_id;
  if e.test <> public.is_test() or (r.driver <> me and not public.is_officer()) then return 'gone'; end if;
  perform pg_advisory_xact_lock(hashtext('carpool' || r.event_id::text));
  perform carpool_drop_ride(r.id, 'isn''t happening anymore.');
  if r.driver <> me then
    perform carpool_tell(r.event_id, r.driver, 'Your carpool for ' || e.title || ' was taken down', 'An officer took down the ride you offered to ' || e.title || '. Contact us on the site if you have questions.');
  end if;
  return 'ok';
end $$;

-- Ask a driver for a seat. Someone can ask several; the first to accept gets them.
create or replace function public.carpool_ask(p_ride uuid, p_note text) returns text
language plpgsql security definer set search_path = public as $$
declare me text := public.jwt_email(); r carpool_rides; st text; cur text; t text;
begin
  select * into r from carpool_rides where id = p_ride;
  if r.id is null then return 'gone'; end if;
  st := public.carpool_state(r.event_id); if st <> 'ok' then return st; end if;
  perform pg_advisory_xact_lock(hashtext('carpool' || r.event_id::text));
  select * into r from carpool_rides where id = p_ride;
  if r.id is null then return 'gone'; end if;
  if exists (select 1 from carpool_rides x where x.event_id = r.event_id and x.driver = me) then return 'driving'; end if;
  if exists (select 1 from carpool_requests x where x.event_id = r.event_id and x.rider = me and x.status = 'accepted') then return 'riding'; end if;
  select x.status into cur from carpool_requests x where x.ride_id = r.id and x.rider = me;
  if cur = 'declined' then return 'declined'; end if;
  if cur = 'pending' then return 'ok'; end if;
  if (select count(*) from carpool_requests x where x.ride_id = r.id and x.status = 'accepted') >= r.seats then return 'full'; end if;
  p_note := left(trim(coalesce(p_note, '')), 300);
  insert into carpool_requests (ride_id, event_id, rider, note) values (r.id, r.event_id, me, p_note);
  select title into t from events where id = r.event_id;
  perform carpool_tell(r.event_id, r.driver, carpool_name(me) || ' wants a seat in your car', carpool_name(me) || ' asked to ride with you to ' || t || '.'
    || case when p_note <> '' then E'\n\nTheir note: ' || p_note else '' end || E'\n\nAccept or decline on the event page.');
  return 'ok';
end $$;

-- The driver answers a request, or gives back a seat they'd already accepted (p_ok false).
create or replace function public.carpool_answer(p_req uuid, p_ok boolean) returns text
language plpgsql security definer set search_path = public as $$
declare me text := public.jwt_email(); q carpool_requests; r carpool_rides; st text; n int; t text; cid uuid; x record;
begin
  select * into q from carpool_requests where id = p_req;
  select * into r from carpool_rides where id = q.ride_id;
  if auth.uid() is null or q.id is null or r.id is null or r.driver <> me then return 'gone'; end if;
  st := public.carpool_state(r.event_id); if st <> 'ok' then return st; end if;
  perform pg_advisory_xact_lock(hashtext('carpool' || r.event_id::text));
  select * into q from carpool_requests where id = p_req;   -- again, now that nobody else can change it
  select * into r from carpool_rides where id = q.ride_id;
  if q.id is null or r.id is null then return 'gone'; end if;
  select title into t from events where id = r.event_id;
  if not p_ok then
    if q.status = 'declined' then return 'ok'; end if;
    update carpool_requests set status = 'declined' where id = q.id;
    delete from chat_members cm where cm.chat_id = r.chat_id and cm.email = q.rider;
    perform carpool_tell(r.event_id, q.rider, case when q.status = 'accepted' then 'Your ride to ' || t || ' was canceled' else 'That ride to ' || t || ' isn''t available' end,
      carpool_name(me) || case when q.status = 'accepted' then ' can''t drive you anymore.' else '''s car isn''t available.' end || ' See the event page to ask another driver or say you need a ride.');
    return 'ok';
  end if;
  if q.status = 'accepted' then return 'ok'; end if;
  if q.status <> 'pending' then return 'gone'; end if;
  select count(*) into n from carpool_requests where ride_id = r.id and status = 'accepted';
  if n >= r.seats then return 'full'; end if;
  cid := r.chat_id;
  if cid is null then
    insert into chats (kind, title, event_id, created_by) values ('custom', left('Carpool: ' || t, 80), r.event_id, 'system') returning id into cid;
    update carpool_rides set chat_id = cid where id = r.id;
  end if;
  insert into chat_members (chat_id, email) values (cid, me), (cid, q.rider) on conflict do nothing;
  -- Their other requests go away, and they're no longer looking.
  delete from carpool_requests where event_id = r.event_id and rider = q.rider and id <> q.id and status = 'pending';
  delete from carpool_needs where event_id = r.event_id and email = q.rider;
  update carpool_requests set status = 'accepted' where id = q.id;
  perform carpool_tell(r.event_id, q.rider, 'You have a ride to ' || t, carpool_name(me) || E' accepted you.\n\n' || carpool_details(r)
    || E'\n\nThe event page has a picture of the car and a group chat for your ride. If your plans change, give up your seat there so someone else can have it.');
  if n + 1 >= r.seats then
    for x in select id, rider from carpool_requests where ride_id = r.id and status = 'pending' loop
      perform carpool_tell(r.event_id, x.rider, 'That ride to ' || t || ' is full', carpool_name(me) || '''s car filled up. See the event page to ask another driver or say you need a ride.');
      delete from carpool_requests where id = x.id;
    end loop;
  end if;
  return 'ok';
end $$;

-- A rider takes back a request or gives up their seat.
create or replace function public.carpool_leave(p_ride uuid) returns text
language plpgsql security definer set search_path = public as $$
declare me text := public.jwt_email(); q carpool_requests; r carpool_rides;
begin
  select * into r from carpool_rides where id = p_ride;
  if auth.uid() is null or r.id is null then return 'gone'; end if;
  perform pg_advisory_xact_lock(hashtext('carpool' || r.event_id::text));
  select * into q from carpool_requests where ride_id = p_ride and rider = me and status in ('pending', 'accepted');
  if q.id is null then return 'gone'; end if;
  perform carpool_drop_rider(q.id);
  if q.status = 'accepted' then
    perform carpool_tell(r.event_id, r.driver, carpool_name(me) || ' gave up their seat', carpool_name(me) || ' isn''t riding with you to '
      || (select title from events where id = r.event_id) || ' anymore. Their seat is open again.');
  end if;
  return 'ok';
end $$;

-- "I need a ride", on or off.
create or replace function public.carpool_need(p_event uuid, p_on boolean, p_area text) returns text
language plpgsql security definer set search_path = public as $$
declare me text := public.jwt_email(); st text := public.carpool_state(p_event);
begin
  if st <> 'ok' then return st; end if;
  if not p_on then delete from carpool_needs where event_id = p_event and email = me; return 'ok'; end if;
  if exists (select 1 from carpool_rides where event_id = p_event and driver = me) then return 'driving'; end if;
  if exists (select 1 from carpool_requests where event_id = p_event and rider = me and status = 'accepted') then return 'riding'; end if;
  insert into carpool_needs (event_id, email, area) values (p_event, me, left(trim(coalesce(p_area, '')), 80))
  on conflict (event_id, email) do update set area = excluded.area;
  return 'ok';
end $$;

-- What the site shows: upcoming carpool events the person RSVP'd to (officers see every one), without the parts that
-- are only for a car's own driver and riders.
create or replace function public.my_carpools() returns jsonb
language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object('event_id', e.id,
    'rides', (select coalesce(jsonb_agg(jsonb_build_object(
        'id', r.id, 'driver', carpool_name(r.driver), 'mine', v.mine, 'my_status', v.status,
        'seats', r.seats, 'taken', (select count(*) from carpool_requests q where q.ride_id = r.id and q.status = 'accepted'),
        'area', r.area, 'meet_at', to_char(r.meet_at, 'HH24:MI'), 'leave_at', to_char(r.leave_at, 'HH24:MI'),
        'round_trip', r.round_trip, 'back_at', to_char(r.back_at, 'HH24:MI'), 'note', r.note,
        'place', case when v.inside then r.place end, 'car', case when v.inside then r.car end, 'photo', case when v.inside then r.photo end,
        'chat_id', case when v.inside then r.chat_id end,
        'riders', case when v.inside or public.is_officer() then (select coalesce(jsonb_agg(jsonb_build_object('id', case when v.mine then q.id end, 'name', carpool_name(q.rider)) order by q.created_at), '[]'::jsonb)
          from carpool_requests q where q.ride_id = r.id and q.status = 'accepted') end,
        'requests', case when v.mine then (select coalesce(jsonb_agg(jsonb_build_object('id', q.id, 'name', carpool_name(q.rider), 'note', q.note) order by q.created_at), '[]'::jsonb)
          from carpool_requests q where q.ride_id = r.id and q.status = 'pending') end
      ) order by r.leave_at, r.created_at), '[]'::jsonb)
      from carpool_rides r
      cross join lateral (select r.driver = public.jwt_email() as mine, s.status, r.driver = public.jwt_email() or coalesce(s.status = 'accepted', false) as inside
        from (select (select q.status from carpool_requests q where q.ride_id = r.id and q.rider = public.jwt_email()) as status) s) v
      where r.event_id = e.id),
    'needs', (select coalesce(jsonb_agg(jsonb_build_object('name', carpool_name(n.email), 'me', n.email = public.jwt_email(), 'area', n.area) order by n.created_at), '[]'::jsonb)
      from carpool_needs n where n.event_id = e.id)
  )), '[]'::jsonb)
  from events e
  where auth.uid() is not null and e.travel = 'carpool' and not e.draft and e.test = public.is_test()
    and (e.date + e.end_time) at time zone 'America/Denver' > now()
    and (public.is_officer() or public.signed_up_for(e.id));
$$;

revoke execute on function public.carpool_offer(uuid, int, text, text, text, time, time, boolean, time, text), public.carpool_cancel(uuid), public.carpool_ask(uuid, text),
  public.carpool_answer(uuid, boolean), public.carpool_leave(uuid), public.carpool_need(uuid, boolean, text), public.my_carpools() from public, anon;
grant execute on function public.carpool_offer(uuid, int, text, text, text, time, time, boolean, time, text), public.carpool_cancel(uuid), public.carpool_ask(uuid, text),
  public.carpool_answer(uuid, boolean), public.carpool_leave(uuid), public.carpool_need(uuid, boolean, text), public.my_carpools() to authenticated;

-- ---------- Keeping up with changes ----------
-- Canceling an RSVP gives up the seat, or takes the car down.
create or replace function public.carpool_after_unrsvp() returns trigger
language plpgsql security definer set search_path = public as $$
declare e events; q record; r record;
begin
  select * into e from events where id = old.event_id;
  if e.id is null then return null; end if;   -- the whole event was deleted
  delete from carpool_needs where event_id = old.event_id and email = old.email;
  if (e.date + e.start_time) at time zone 'America/Denver' <= now() then return null; end if;
  for r in select c.id from carpool_rides c where c.event_id = old.event_id and c.driver = old.email loop
    perform carpool_drop_ride(r.id, 'isn''t happening, because they can''t make it to the event.');
  end loop;
  for q in select x.id, x.status, c.driver from carpool_requests x join carpool_rides c on c.id = x.ride_id where x.event_id = old.event_id and x.rider = old.email loop
    perform carpool_drop_rider(q.id);
    if q.status = 'accepted' then
      perform carpool_tell(old.event_id, q.driver, carpool_name(old.email) || ' gave up their seat', carpool_name(old.email) || ' canceled their RSVP to ' || e.title || ', so their seat in your car is open again.');
    end if;
  end loop;
  return null;
end $$;
drop trigger if exists carpool_after_unrsvp on public.rsvps;
create trigger carpool_after_unrsvp after delete on public.rsvps for each row execute function public.carpool_after_unrsvp();

-- An officer moves the event, or turns carpool off.
create or replace function public.carpool_after_event_change() returns trigger
language plpgsql security definer set search_path = public as $$
declare p record;
begin
  if old.travel <> 'carpool' or new.draft then return null; end if;
  for p in select c.driver as email, true as drives from carpool_rides c where c.event_id = new.id
           union select x.rider, false from carpool_requests x where x.event_id = new.id and x.status = 'accepted' loop
    if new.travel <> 'carpool' then
      perform carpool_tell(new.id, p.email, 'Carpool is off for ' || new.title, 'An officer turned off carpooling for ' || new.title || '. '
        || case when new.travel = 'provided' then 'Transportation is provided now. ' else '' end || 'See the event page for how to get there.');
    elsif old.date <> new.date or old.start_time <> new.start_time or old.loc <> new.loc then
      perform carpool_tell(new.id, p.email, new.title || ' changed, so check your carpool', new.title || ' is now ' || to_char(new.date, 'FMDay, FMMonth FMDD') || ' at ' || carpool_time(new.start_time) || ', ' || new.loc || '. '
        || case when p.drives then 'Update your ride''s times on the event page if they need to change.' else 'Your driver may change when you''re leaving. We''ll tell you if they do.' end);
    end if;
  end loop;
  -- A new date gets its own day-before reminder.
  if old.date <> new.date then update carpool_rides set reminded_at = null where event_id = new.id; end if;
  return null;
end $$;
drop trigger if exists carpool_after_event_change on public.events;
create trigger carpool_after_event_change after update of date, start_time, loc, travel on public.events for each row execute function public.carpool_after_event_change();

-- ---------- For the automatic emails function ----------
-- Writes any reminders that are due, then returns everything waiting to go out.
create or replace function public.carpool_due() returns table (id uuid, event_id uuid, to_email text, subject text, body text)
language plpgsql security definer set search_path = public as $$
#variable_conflict use_column
declare d record; r carpool_rides; q record; who text; lt timestamp := now() at time zone 'America/Denver';
begin
  -- A driver who hasn't answered someone in a day hears about it once.
  for d in select c.event_id as ev, c.driver as drv, e.title as ttl, count(*) as n from carpool_requests x join carpool_rides c on c.id = x.ride_id
             join events e on e.id = c.event_id and e.travel = 'carpool' and not e.draft and (e.date + e.start_time) at time zone 'America/Denver' > now()
           where x.status = 'pending' and x.nudged_at is null and x.created_at < now() - interval '24 hours'
           group by c.event_id, c.driver, e.title loop
    update carpool_requests x set nudged_at = now() from carpool_rides c where c.id = x.ride_id and c.event_id = d.ev and c.driver = d.drv and x.status = 'pending';
    perform carpool_tell(d.ev, d.drv, 'Someone is waiting to hear about your carpool', d.n::text || case when d.n = 1 then ' person is' else ' people are' end
      || ' waiting for an answer about riding with you to ' || d.ttl || '. Accept or decline on the event page, so they can find another ride if they need one.');
  end loop;
  -- The day before, from 9 AM: the plan for each car that has riders.
  if extract(hour from lt) >= 9 then
    for r in select c.* from carpool_rides c join events e on e.id = c.event_id where e.travel = 'carpool' and not e.draft and e.date = lt::date + 1 and c.reminded_at is null
               and exists (select 1 from carpool_requests x where x.ride_id = c.id and x.status = 'accepted') loop
      update carpool_rides c set reminded_at = now() where c.id = r.id;
      select string_agg(carpool_name(x.rider), ', ' order by x.created_at) into who from carpool_requests x where x.ride_id = r.id and x.status = 'accepted';
      perform carpool_tell(r.event_id, r.driver, 'Tomorrow: you''re driving', E'You''re driving tomorrow.\n\nRiding with you: ' || who || E'\n' || carpool_details(r));
      for q in select x.rider from carpool_requests x where x.ride_id = r.id and x.status = 'accepted' loop
        perform carpool_tell(r.event_id, q.rider, 'Tomorrow: your ride', 'You''re riding with ' || carpool_name(r.driver) || E' tomorrow.\n\n' || carpool_details(r));
      end loop;
    end loop;
  end if;
  return query select c.id, c.event_id, c.to_email, c.subject, c.body from carpool_notes c
    where c.sent_at is null and c.created_at > now() - interval '2 days' order by c.created_at limit 200;
end $$;
revoke execute on function public.carpool_due() from public, anon, authenticated;
grant execute on function public.carpool_due() to service_role;

notify pgrst, 'reload schema';
-- This should show: true, 1, 0
select exists (select 1 from information_schema.columns where table_name = 'events' and column_name = 'travel') as carpool_ready,
  (select count(*) from storage.buckets where id = 'carpool-cars') as photo_folder,
  (select count(*) from public.carpool_rides) as rides;
