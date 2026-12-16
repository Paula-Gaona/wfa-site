-- Career fair registration: what area of finance each role is in (or the whole firm, if it doesn't list roles), and a
-- list of registered firms on the event page. A firm only shows there after an officer clicks "Show on event page".
-- Run once in Supabase -> SQL Editor, after 137. Safe to run again.

alter table public.fair_firms add column if not exists areas text[] not null default '{}';   -- with roles listed, every area those roles are in
-- What the event page shows for this firm: a copy made when an officer approves it, so a later change by the firm isn't
-- public until an officer looks at it. Null = not shown.
alter table public.fair_firms add column if not exists public_info jsonb;

create or replace function public.fair_areas(p jsonb) returns text[]
language sql immutable set search_path = public as $$
  select coalesce(array_agg(left(btrim(x), 80) order by n), '{}')
  from jsonb_array_elements_text(case when jsonb_typeof(p) = 'array' then p else '[]'::jsonb end) with ordinality t(x, n)
  where btrim(x) <> '' and n <= 25;
$$;
-- The roles, cleaned up: [{title, type, length: 'ongoing' | 'dates' | '', dates, areas, link}]
create or replace function public.fair_jobs(p jsonb) returns jsonb
language plpgsql immutable set search_path = public as $$
declare j jsonb; res jsonb := '[]';
begin
  if p is null or jsonb_typeof(p) <> 'array' then return res; end if;
  for j in select value from jsonb_array_elements(p) limit 10 loop
    if jsonb_typeof(j) = 'object' and btrim(coalesce(j->>'title', '')) <> ''
      and j->>'type' in ('Internship', 'Entry-level (full-time)', 'Part-time', 'Experienced') then
      res := res || jsonb_build_array(jsonb_build_object('title', left(btrim(j->>'title'), 160), 'type', j->>'type',
        'length', case when j->>'length' in ('ongoing', 'dates') then j->>'length' else '' end,
        'dates', case when j->>'length' = 'dates' then left(btrim(coalesce(j->>'dates', '')), 120) else '' end,
        'areas', to_jsonb(fair_areas(j->'areas')),
        'link', case when char_length(j->>'link') <= 500 and j->>'link' ~* '^https?://[^\s]+$' then j->>'link' else '' end));
    end if;
  end loop;
  return res;
end $$;

-- The contact's note. Roles and firms without these answers read the same as they did before.
create or replace function public.fair_jobs_note(p jsonb) returns text
language sql immutable set search_path = public as $$
  select coalesce((select E'\nRoles: ' || string_agg((x->>'title') || ' (' || (x->>'type')
      || case x->>'length' when 'ongoing' then ', ongoing' when 'dates' then ', ' || (x->>'dates') else '' end
      || case when jsonb_typeof(x->'areas') = 'array' and x->'areas' <> '[]'::jsonb then '; ' || array_to_string(fair_areas(x->'areas'), ', ') else '' end || ')', ', ' order by n)
    from jsonb_array_elements(p) with ordinality t(x, n)), '');
$$;
create or replace function public.fair_areas_note(p_areas text[], p_jobs jsonb) returns text
language sql immutable set search_path = public as $$
  select case when p_jobs = '[]'::jsonb and cardinality(p_areas) > 0 then E'\nAreas: ' || array_to_string(p_areas, ', ') else '' end;
$$;
revoke execute on function public.fair_areas(jsonb), public.fair_areas_note(text[], jsonb) from public, anon, authenticated;

-- Officers: show a firm on the event page (or show its latest answers), or take it off.
create or replace function public.show_fair_firm(p_id uuid, p_on boolean) returns text
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_officer() then raise exception 'Officers only'; end if;
  update fair_firms f set public_info = case when p_on then jsonb_build_object('org', f.org, 'website', f.website, 'types', f.hiring_types, 'areas', f.areas, 'jobs', f.jobs) end
    where f.id = p_id;
  return case when found then 'ok' else 'err:gone' end;
end $$;
revoke execute on function public.show_fair_firm(uuid, boolean) from public, anon;
grant execute on function public.show_fair_firm(uuid, boolean) to authenticated;

-- Everyone: the firms shown on published career fairs. Never includes contact details or representatives.
create or replace function public.get_fair_shown() returns json
language sql stable security definer set search_path = public as $$
  select coalesce(json_agg(json_build_object('event_id', f.event_id, 'info', f.public_info) order by lower(f.org)), '[]')
  from fair_firms f join events e on e.id = f.event_id
  where f.public_info is not null and f.canceled_at is null and (not e.draft or public.is_officer());
$$;
revoke execute on function public.get_fair_shown() from public;
grant execute on function public.get_fair_shown() to anon, authenticated;

-- These three are the same as before, plus the areas.
create or replace function public.get_fair_firm(p_token uuid) returns json
language sql stable security definer set search_path = public as $$
  select json_build_object('title', e.title, 'date', e.date, 'start', to_char(e.start_time, 'HH24:MI'), 'end', to_char(e.end_time, 'HH24:MI'), 'loc', e.loc,
    'org', f.org, 'reps', f.reps, 'people', f.people, 'jobs', f.jobs, 'areas', f.areas,
    'hiring', f.hiring, 'hiring_types', f.hiring_types, 'hiring_when', f.hiring_when, 'hiring_dates', f.hiring_dates, 'canceled', f.canceled_at is not null, 'can_edit', e.date >= (now() at time zone 'America/Denver')::date)
  from fair_firms f join events e on e.id = f.event_id where f.edit_token = p_token;
$$;

create or replace function public.update_fair_people(p_token uuid, p jsonb) returns text
language plpgsql security definer set search_path = public as $$
declare f fair_firms; e events; ppl jsonb; n int; was text; fresh text; roles text; types text[]; h_when text; h_dates text; job_list jsonb; area_list text[];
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
  job_list := case when p ? 'jobs' then fair_jobs(p->'jobs') else f.jobs end;
  area_list := case when p ? 'areas' then fair_areas(p->'areas') else f.areas end;
  if p ? 'hiring_types' then
    roles := left(btrim(coalesce(p->>'hiring', '')), 300);
    types := fair_types(p->'hiring_types');
    h_when := case when p->>'hiring_when' in ('year', 'dates') then p->>'hiring_when' else '' end;
    h_dates := case when h_when = 'dates' then left(btrim(coalesce(p->>'hiring_dates', '')), 200) else '' end;
  end if;
  if ppl = f.people and n = f.reps and roles = f.hiring and types = f.hiring_types and h_when = f.hiring_when and h_dates = f.hiring_dates and job_list = f.jobs and area_list = f.areas then return 'ok'; end if;
  was := fair_note(e.title, f.created_at, f.reps, f.people) || fair_hiring_note(f.hiring, f.hiring_types, f.hiring_when, f.hiring_dates) || fair_jobs_note(f.jobs) || fair_areas_note(f.areas, f.jobs);
  fresh := fair_note(e.title, f.created_at, n, ppl) || fair_hiring_note(roles, types, h_when, h_dates) || fair_jobs_note(job_list) || fair_areas_note(area_list, job_list);
  update contacts set updated_at = now(),
    notes = case when strpos(notes, was) > 0 and char_length(notes) - char_length(was) + char_length(fresh) <= 8000 then replace(notes, was, fresh)
      when strpos(notes, was) = 0 and char_length(notes) + char_length(fresh) + 2 <= 8000 then case when notes = '' then fresh else notes || E'\n\n' || fresh end
      else notes end
    where id = f.contact_id;
  update fair_firms set people = ppl, reps = n, hiring = roles, hiring_types = types, hiring_when = h_when, hiring_dates = h_dates, jobs = job_list, areas = area_list, people_at = now() where id = f.id;
  return 'ok';
end $$;

create or replace function public.submit_fair_reg(p_token uuid, p jsonb) returns text
language plpgsql security definer set search_path = public as $$
declare r fair_reg; e events; c contacts; q jsonb; a jsonb; ans jsonb := '[]'; today date := (now() at time zone 'America/Denver')::date;
  f_org text := btrim(coalesce(p->>'org', '')); f_name text := btrim(coalesce(p->>'name', '')); f_email text := lower(btrim(coalesce(p->>'email', '')));
  f_web text := btrim(coalesce(p->>'website', '')); f_title text := btrim(coalesce(p->>'title', '')); f_phone text := btrim(coalesce(p->>'phone', ''));
  f_hiring text := btrim(coalesce(p->>'hiring', '')); f_reps int; cid uuid; note text; said text := ''; ppl jsonb; edit_id uuid := gen_random_uuid(); h_types text[]; h_when text; h_dates text; job_list jsonb; area_list text[]; sem text; busy boolean;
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
  job_list := fair_jobs(p->'jobs');
  area_list := fair_areas(p->'areas');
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
      || fair_hiring_note(f_hiring, h_types, h_when, h_dates) || fair_jobs_note(job_list) || fair_areas_note(area_list, job_list) || case when f_web <> '' then E'\nWebsite: ' || f_web else '' end || left(said, 3000);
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
  insert into fair_firms (event_id, org, website, name, title, email, phone, hiring, reps, people, answers, contact_id, edit_token, hiring_types, hiring_when, hiring_dates, jobs, areas)
    values (e.id, f_org, f_web, f_name, f_title, f_email, f_phone, f_hiring, f_reps, ppl, ans, cid, edit_id, h_types, h_when, h_dates, job_list, area_list);
  return 'ok';
end $$;
