-- Career fair registration: a confirmation email with the private link, up to 3 people per firm, and what each firm is
-- hiring for (kinds of positions, and whether it's year-round or on certain dates). Firms can also cancel with their link.
-- Run once in Supabase -> SQL Editor, after 134. Safe to run again. The email itself is in auto-emails.ts.

alter table public.fair_firms add column if not exists hiring_types text[] not null default '{}';
alter table public.fair_firms add column if not exists hiring_when text not null default '' check (hiring_when in ('', 'year', 'dates'));
alter table public.fair_firms add column if not exists hiring_dates text not null default '' check (char_length(hiring_dates) <= 200);
alter table public.fair_firms add column if not exists canceled_at timestamptz;   -- set when the firm cancels; it can undo that until the fair
-- When the confirmation email went out. Firms that registered before this existed are marked as done, so they aren't emailed now.
do $$ begin
  if not exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'fair_firms' and column_name = 'confirm_sent_at') then
    alter table public.fair_firms add column confirm_sent_at timestamptz;
    update public.fair_firms set confirm_sent_at = now();
  end if;
end $$;

-- Send it right away: a new registration calls the auto-emails function, the same way a new question does (55).
drop trigger if exists fair_firms_confirm_now on public.fair_firms;
create trigger fair_firms_confirm_now after insert on public.fair_firms for each row execute function public.notify_new_question();

-- The people coming, cleaned up: a name is required, an email that isn't valid is dropped, and 3 at most.
create or replace function public.fair_people(p jsonb) returns jsonb
language plpgsql immutable set search_path = public as $$
declare m jsonb; res jsonb := '[]';
begin
  if p is null or jsonb_typeof(p) <> 'array' then return res; end if;
  for m in select value from jsonb_array_elements(p) limit 3 loop
    if jsonb_typeof(m) = 'object' and btrim(coalesce(m->>'name', '')) <> '' then
      res := res || jsonb_build_array(jsonb_build_object('name', left(btrim(m->>'name'), 120), 'title', left(btrim(coalesce(m->>'title', '')), 160),
        'email', case when char_length(m->>'email') <= 254 and m->>'email' ~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then lower(m->>'email') else '' end));
    end if;
  end loop;
  return res;
end $$;

-- Only the kinds of positions the form offers.
create or replace function public.fair_types(p jsonb) returns text[]
language sql immutable set search_path = public as $$
  select coalesce(array_agg(x order by n), '{}') from unnest(array['Internships', 'Entry-level (full-time)', 'Part-time', 'Experienced hires', 'Not hiring right now']) with ordinality t(x, n)
  where jsonb_typeof(p) = 'array' and p ? x;
$$;

-- The hiring lines of the contact's note.
create or replace function public.fair_hiring_note(p_roles text, p_types text[], p_when text, p_dates text) returns text
language sql immutable set search_path = public as $$
  select case when p_roles <> '' then E'\nHiring for: ' || p_roles else '' end
    || case when cardinality(p_types) > 0 then E'\nPositions: ' || array_to_string(p_types, ', ') else '' end
    || case p_when when 'year' then E'\nHires year-round' when 'dates' then E'\nHires: ' || p_dates else '' end;
$$;

-- What the private link shows.
create or replace function public.get_fair_firm(p_token uuid) returns json
language sql stable security definer set search_path = public as $$
  select json_build_object('title', e.title, 'date', e.date, 'start', to_char(e.start_time, 'HH24:MI'), 'end', to_char(e.end_time, 'HH24:MI'), 'loc', e.loc,
    'org', f.org, 'reps', f.reps, 'people', f.people,
    'hiring', f.hiring, 'hiring_types', f.hiring_types, 'hiring_when', f.hiring_when, 'hiring_dates', f.hiring_dates, 'canceled', f.canceled_at is not null, 'can_edit', e.date >= (now() at time zone 'America/Denver')::date)
  from fair_firms f join events e on e.id = f.event_id where f.edit_token = p_token;
$$;

-- Saves what a firm changes with its private link, and keeps the note on its contact up to date. Works until the fair,
-- even after registration closes.
create or replace function public.update_fair_people(p_token uuid, p jsonb) returns text
language plpgsql security definer set search_path = public as $$
declare f fair_firms; e events; ppl jsonb; n int; was text; fresh text; roles text; types text[]; h_when text; h_dates text;
begin
  if p is null or jsonb_typeof(p) <> 'object' or octet_length(p::text) > 60000 then return 'err:size'; end if;
  select * into f from fair_firms where edit_token = p_token for update;
  if not found then return 'err:gone'; end if;
  select * into e from events where id = f.event_id;
  if e.date < (now() at time zone 'America/Denver')::date then return 'err:over'; end if;
  if f.canceled_at is not null then return 'err:canceled'; end if;
  ppl := fair_people(p->'people');
  n := greatest(case when coalesce(p->>'reps', '') ~ '^[0-9]{1,2}$' then greatest(1, least(3, (p->>'reps')::int)) else 1 end, jsonb_array_length(ppl));
  roles := f.hiring; types := f.hiring_types; h_when := f.hiring_when; h_dates := f.hiring_dates;
  if p ? 'hiring_types' then
    roles := left(btrim(coalesce(p->>'hiring', '')), 300);
    types := fair_types(p->'hiring_types');
    h_when := case when p->>'hiring_when' in ('year', 'dates') then p->>'hiring_when' else '' end;
    h_dates := case when h_when = 'dates' then left(btrim(coalesce(p->>'hiring_dates', '')), 200) else '' end;
  end if;
  if ppl = f.people and n = f.reps and roles = f.hiring and types = f.hiring_types and h_when = f.hiring_when and h_dates = f.hiring_dates then return 'ok'; end if;
  was := fair_note(e.title, f.created_at, f.reps, f.people) || fair_hiring_note(f.hiring, f.hiring_types, f.hiring_when, f.hiring_dates);
  fresh := fair_note(e.title, f.created_at, n, ppl) || fair_hiring_note(roles, types, h_when, h_dates);
  update contacts set updated_at = now(),
    notes = case when strpos(notes, was) > 0 and char_length(notes) - char_length(was) + char_length(fresh) <= 8000 then replace(notes, was, fresh)
      when strpos(notes, was) = 0 and char_length(notes) + char_length(fresh) + 2 <= 8000 then case when notes = '' then fresh else notes || E'\n\n' || fresh end
      else notes end
    where id = f.contact_id;
  update fair_firms set people = ppl, reps = n, hiring = roles, hiring_types = types, hiring_when = h_when, hiring_dates = h_dates, people_at = now() where id = f.id;
  return 'ok';
end $$;

-- Cancels a registration, or undoes that. The firm stays on the officers' list marked as canceled, and its contact changes
-- from Confirmed to Declined (only if it was confirmed for this fair), with a line in the notes.
create or replace function public.cancel_fair_firm(p_token uuid, p_cancel boolean) returns text
language plpgsql security definer set search_path = public as $$
declare f fair_firms; e events; line text;
begin
  select * into f from fair_firms where edit_token = p_token for update;
  if not found then return 'err:gone'; end if;
  select * into e from events where id = f.event_id;
  if e.date < (now() at time zone 'America/Denver')::date then return 'err:over'; end if;
  if p_cancel is null or p_cancel = (f.canceled_at is not null) then return 'ok'; end if;
  line := E'\n\n' || case when p_cancel then 'Canceled' else 'Undid the cancellation' end || ' for ' || e.title || ' (' || to_char(now() at time zone 'America/Denver', 'Mon DD, YYYY') || ').';
  update contacts set updated_at = now(),
    status = case when event_id = e.id and p_cancel and status = 'confirmed' then 'declined' when event_id = e.id and not p_cancel and status = 'declined' then 'confirmed' else status end,
    notes = case when char_length(notes) + char_length(line) <= 8000 then notes || line else notes end
    where id = f.contact_id;
  update fair_firms set canceled_at = case when p_cancel then now() end where id = f.id;
  return 'ok';
end $$;
revoke execute on function public.cancel_fair_firm(uuid, boolean) from public;
grant execute on function public.cancel_fair_firm(uuid, boolean) to anon, authenticated;

revoke execute on function public.fair_types(jsonb), public.fair_hiring_note(text, text[], text, text) from public, anon, authenticated;

-- Same as in 134, plus the hiring details and the limit of 3.
create or replace function public.submit_fair_reg(p_token uuid, p jsonb) returns text
language plpgsql security definer set search_path = public as $$
declare r fair_reg; e events; c contacts; q jsonb; a jsonb; ans jsonb := '[]'; today date := (now() at time zone 'America/Denver')::date;
  f_org text := btrim(coalesce(p->>'org', '')); f_name text := btrim(coalesce(p->>'name', '')); f_email text := lower(btrim(coalesce(p->>'email', '')));
  f_web text := btrim(coalesce(p->>'website', '')); f_title text := btrim(coalesce(p->>'title', '')); f_phone text := btrim(coalesce(p->>'phone', ''));
  f_hiring text := btrim(coalesce(p->>'hiring', '')); f_reps int; cid uuid; note text; said text := ''; ppl jsonb; edit_id uuid := gen_random_uuid(); h_types text[]; h_when text; h_dates text; sem text; busy boolean;
begin
  if p is null or jsonb_typeof(p) <> 'object' or octet_length(p::text) > 60000 then return 'err:size'; end if;
  select * into r from fair_reg where token = p_token for update;
  if not found then return 'err:closed'; end if;
  select * into e from events where id = r.event_id;
  if not r.open or e.date < today or (r.closes_on is not null and r.closes_on < today) then return 'err:closed'; end if;
  if f_org = '' or f_name = '' or char_length(f_org) > 160 or char_length(f_name) > 120 or char_length(f_title) > 160
    or char_length(f_phone) > 40 or char_length(f_hiring) > 300 or char_length(f_web) > 300 then return 'err:fields'; end if;
  if char_length(f_email) > 254 or f_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then return 'err:email'; end if;
  if f_web <> '' and f_web !~* '^https?://' then return 'err:fields'; end if;
  f_reps := case when coalesce(p->>'reps', '') ~ '^[0-9]{1,2}$' then greatest(1, least(3, (p->>'reps')::int)) else 1 end;
  ppl := fair_people(p->'people');
  h_types := fair_types(p->'hiring_types');
  h_when := case when p->>'hiring_when' in ('year', 'dates') then p->>'hiring_when' else '' end;
  h_dates := case when h_when = 'dates' then left(btrim(coalesce(p->>'hiring_dates', '')), 200) else '' end;
  f_reps := greatest(f_reps, jsonb_array_length(ppl));
  if exists (select 1 from fair_firms where event_id = e.id and lower(email) = f_email and canceled_at is null) then return 'err:dup'; end if;
  if (select count(*) from fair_firms where event_id = e.id) >= 200 then return 'err:full'; end if;
  for q in select value from jsonb_array_elements(r.questions) loop
    a := p->'answers'->(q->>'id');
    if a is null or a in ('null'::jsonb, '""'::jsonb, '[]'::jsonb) then
      if coalesce((q->>'required')::boolean, false) then return 'err:required:' || (q->>'id'); end if;
    elsif jsonb_typeof(a) in ('string', 'number', 'array') then
      ans := ans || jsonb_build_array(jsonb_build_object('id', q->>'id', 'q', q->>'label', 'a', a));
      said := said || E'\n' || coalesce(q->>'label', '') || ' ' || case when jsonb_typeof(a) = 'array'
        then (select coalesce(string_agg(x, ', '), '') from jsonb_array_elements_text(a) x) else a #>> '{}' end;
    end if;
  end loop;

  if not coalesce(e.test, false) then
    sem := case when extract(month from e.date) <= 4 then 'Spring ' when extract(month from e.date) <= 7 then 'Summer ' else 'Fall ' end || extract(year from e.date)::int;
    note := fair_note(e.title, now(), f_reps, ppl)
      || fair_hiring_note(f_hiring, h_types, h_when, h_dates) || case when f_web <> '' then E'\nWebsite: ' || f_web else '' end || left(said, 3000);
    select * into c from contacts where lower(email) = f_email order by updated_at desc limit 1;
    if not found then
      insert into contacts (created_by, kind, name, org, title, email, phone, preferred, status, types, ways, event_id, confirmed_cat, planned_date, semester, notes, source)
      values ('career fair registration', 'firm', f_name, f_org, f_title, f_email, f_phone, 'Email', 'confirmed', '{career_fair}', '{"Career fairs and recruiting events"}',
        e.id, 'career_fair', e.date, sem, left(note, 8000), 'fair_form') returning id into cid;
    else
      cid := c.id;
      busy := c.status = 'confirmed' and c.event_id is not null;   -- already confirmed for an event: that stays, and the note covers this one
      update contacts set
        org = case when c.org = '' then f_org else c.org end,
        title = case when c.title = '' then f_title else c.title end,
        phone = case when c.phone = '' then f_phone else c.phone end,
        types = case when 'career_fair' = any(c.types) or cardinality(c.types) >= 12 then c.types else c.types || 'career_fair'::text end,
        status = 'confirmed',
        confirmed_cat = case when busy then c.confirmed_cat else 'career_fair' end,
        planned_date = case when busy then c.planned_date else e.date end,
        semester = case when busy then c.semester else sem end,
        event_id = case when busy then c.event_id else e.id end,
        notes = case when c.notes = '' then left(note, 8000) when char_length(c.notes) + char_length(note) + 2 <= 8000 then c.notes || E'\n\n' || note else c.notes end,
        updated_at = now()
      where id = cid;
    end if;
  end if;
  -- The form makes the private link's code, so it can show the link without the database handing codes out.
  if coalesce(p->>'edit', '') ~ '^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$' then edit_id := (p->>'edit')::uuid; end if;
  delete from fair_firms where event_id = e.id and lower(email) = f_email;   -- only a canceled one can be left by now: this replaces it
  insert into fair_firms (event_id, org, website, name, title, email, phone, hiring, reps, people, answers, contact_id, edit_token, hiring_types, hiring_when, hiring_dates)
    values (e.id, f_org, f_web, f_name, f_title, f_email, f_phone, f_hiring, f_reps, ppl, ans, cid, edit_id, h_types, h_when, h_dates);
  return 'ok';
end $$;
