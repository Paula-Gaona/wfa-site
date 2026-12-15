-- Career fair registration: each firm gets a private link to add or change its representatives until the fair.
-- Run once in Supabase -> SQL Editor, after 133. Safe to run again.

alter table public.fair_firms add column if not exists edit_token uuid not null default gen_random_uuid();   -- the private link's code
alter table public.fair_firms add column if not exists people_at timestamptz;                                 -- when the firm last changed its list
create unique index if not exists fair_firms_edit_token on public.fair_firms (edit_token);

-- The people coming, cleaned up: a name is required, an email that isn't valid is dropped, and 20 at most.
create or replace function public.fair_people(p jsonb) returns jsonb
language plpgsql immutable set search_path = public as $$
declare m jsonb; res jsonb := '[]';
begin
  if p is null or jsonb_typeof(p) <> 'array' then return res; end if;
  for m in select value from jsonb_array_elements(p) limit 20 loop
    if jsonb_typeof(m) = 'object' and btrim(coalesce(m->>'name', '')) <> '' then
      res := res || jsonb_build_array(jsonb_build_object('name', left(btrim(m->>'name'), 120), 'title', left(btrim(coalesce(m->>'title', '')), 160),
        'email', case when char_length(m->>'email') <= 254 and m->>'email' ~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then lower(m->>'email') else '' end));
    end if;
  end loop;
  return res;
end $$;

-- The start of the contact's note. It's built the same way each time, so a change can find the old one and replace it.
create or replace function public.fair_note(p_title text, p_at timestamptz, p_reps int, p_people jsonb) returns text
language sql stable set search_path = public as $$
  select 'Registered for ' || p_title || ' (' || to_char(p_at at time zone 'America/Denver', 'Mon DD, YYYY') || '), bringing ' || p_reps || '.'
    || coalesce((select E'\nComing: ' || string_agg(x->>'name', ', ' order by n) from jsonb_array_elements(p_people) with ordinality t(x, n)), '');
$$;

-- What the private link shows.
create or replace function public.get_fair_firm(p_token uuid) returns json
language sql stable security definer set search_path = public as $$
  select json_build_object('title', e.title, 'date', e.date, 'start', to_char(e.start_time, 'HH24:MI'), 'end', to_char(e.end_time, 'HH24:MI'), 'loc', e.loc,
    'org', f.org, 'reps', f.reps, 'people', f.people, 'can_edit', e.date >= (now() at time zone 'America/Denver')::date)
  from fair_firms f join events e on e.id = f.event_id where f.edit_token = p_token;
$$;

-- Saves a firm's list, and keeps the note on its contact up to date. Works until the fair, even after registration closes.
create or replace function public.update_fair_people(p_token uuid, p jsonb) returns text
language plpgsql security definer set search_path = public as $$
declare f fair_firms; e events; ppl jsonb; n int; was text; fresh text;
begin
  if p is null or jsonb_typeof(p) <> 'object' or octet_length(p::text) > 60000 then return 'err:size'; end if;
  select * into f from fair_firms where edit_token = p_token for update;
  if not found then return 'err:gone'; end if;
  select * into e from events where id = f.event_id;
  if e.date < (now() at time zone 'America/Denver')::date then return 'err:over'; end if;
  ppl := fair_people(p->'people');
  n := greatest(case when coalesce(p->>'reps', '') ~ '^[0-9]{1,2}$' then greatest(1, least(20, (p->>'reps')::int)) else 1 end, jsonb_array_length(ppl));
  if ppl = f.people and n = f.reps then return 'ok'; end if;
  was := fair_note(e.title, f.created_at, f.reps, f.people);
  fresh := fair_note(e.title, f.created_at, n, ppl);
  update contacts set updated_at = now(),
    notes = case when strpos(notes, was) > 0 and char_length(notes) - char_length(was) + char_length(fresh) <= 8000 then replace(notes, was, fresh)
      when strpos(notes, was) = 0 and char_length(notes) + char_length(fresh) + 2 <= 8000 then case when notes = '' then fresh else notes || E'\n\n' || fresh end
      else notes end
    where id = f.contact_id;
  update fair_firms set people = ppl, reps = n, people_at = now() where id = f.id;
  return 'ok';
end $$;

revoke execute on function public.fair_people(jsonb), public.fair_note(text, timestamptz, int, jsonb), public.get_fair_firm(uuid), public.update_fair_people(uuid, jsonb) from public, anon, authenticated;
grant execute on function public.get_fair_firm(uuid), public.update_fair_people(uuid, jsonb) to anon, authenticated;

-- Same as in 133, plus the private link's code.
create or replace function public.submit_fair_reg(p_token uuid, p jsonb) returns text
language plpgsql security definer set search_path = public as $$
declare r fair_reg; e events; c contacts; q jsonb; a jsonb; ans jsonb := '[]'; today date := (now() at time zone 'America/Denver')::date;
  f_org text := btrim(coalesce(p->>'org', '')); f_name text := btrim(coalesce(p->>'name', '')); f_email text := lower(btrim(coalesce(p->>'email', '')));
  f_web text := btrim(coalesce(p->>'website', '')); f_title text := btrim(coalesce(p->>'title', '')); f_phone text := btrim(coalesce(p->>'phone', ''));
  f_hiring text := btrim(coalesce(p->>'hiring', '')); f_reps int; cid uuid; note text; said text := ''; ppl jsonb; edit_id uuid := gen_random_uuid(); sem text; busy boolean;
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
  f_reps := case when coalesce(p->>'reps', '') ~ '^[0-9]{1,2}$' then greatest(1, least(20, (p->>'reps')::int)) else 1 end;
  ppl := fair_people(p->'people');
  f_reps := greatest(f_reps, jsonb_array_length(ppl));
  if exists (select 1 from fair_firms where event_id = e.id and lower(email) = f_email) then return 'err:dup'; end if;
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
      || case when f_hiring <> '' then E'\nHiring for: ' || f_hiring else '' end || case when f_web <> '' then E'\nWebsite: ' || f_web else '' end || left(said, 3000);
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
  insert into fair_firms (event_id, org, website, name, title, email, phone, hiring, reps, people, answers, contact_id, edit_token)
    values (e.id, f_org, f_web, f_name, f_title, f_email, f_phone, f_hiring, f_reps, ppl, ans, cid, edit_id);
  return 'ok';
end $$;
