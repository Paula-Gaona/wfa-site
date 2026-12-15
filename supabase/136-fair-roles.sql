-- Career fair registration: firms can list specific roles (title, type, and a link to apply). Optional, up to 10.
-- Run once in Supabase -> SQL Editor, after 135. Safe to run again.

alter table public.fair_firms add column if not exists jobs jsonb not null default '[]';   -- [{title, type, link}]

-- The roles, cleaned up: a title and one of the form's types are required, and a link that isn't a web address is dropped.
create or replace function public.fair_jobs(p jsonb) returns jsonb
language plpgsql immutable set search_path = public as $$
declare j jsonb; res jsonb := '[]';
begin
  if p is null or jsonb_typeof(p) <> 'array' then return res; end if;
  for j in select value from jsonb_array_elements(p) limit 10 loop
    if jsonb_typeof(j) = 'object' and btrim(coalesce(j->>'title', '')) <> ''
      and j->>'type' in ('Internship', 'Entry-level (full-time)', 'Part-time', 'Experienced') then
      res := res || jsonb_build_array(jsonb_build_object('title', left(btrim(j->>'title'), 160), 'type', j->>'type',
        'link', case when char_length(j->>'link') <= 500 and j->>'link' ~* '^https?://[^\s]+$' then j->>'link' else '' end));
    end if;
  end loop;
  return res;
end $$;

-- The roles line of the contact's note.
create or replace function public.fair_jobs_note(p jsonb) returns text
language sql immutable set search_path = public as $$
  select coalesce((select E'\nRoles: ' || string_agg((x->>'title') || ' (' || (x->>'type') || ')', ', ' order by n) from jsonb_array_elements(p) with ordinality t(x, n)), '');
$$;
revoke execute on function public.fair_jobs(jsonb), public.fair_jobs_note(jsonb) from public, anon, authenticated;

-- These three are the same as in 135, plus the roles.
create or replace function public.get_fair_firm(p_token uuid) returns json
language sql stable security definer set search_path = public as $$
  select json_build_object('title', e.title, 'date', e.date, 'start', to_char(e.start_time, 'HH24:MI'), 'end', to_char(e.end_time, 'HH24:MI'), 'loc', e.loc,
    'org', f.org, 'reps', f.reps, 'people', f.people, 'jobs', f.jobs,
    'hiring', f.hiring, 'hiring_types', f.hiring_types, 'hiring_when', f.hiring_when, 'hiring_dates', f.hiring_dates, 'canceled', f.canceled_at is not null, 'can_edit', e.date >= (now() at time zone 'America/Denver')::date)
  from fair_firms f join events e on e.id = f.event_id where f.edit_token = p_token;
$$;

create or replace function public.update_fair_people(p_token uuid, p jsonb) returns text
language plpgsql security definer set search_path = public as $$
declare f fair_firms; e events; ppl jsonb; n int; was text; fresh text; roles text; types text[]; h_when text; h_dates text; job_list jsonb;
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
  if p ? 'hiring_types' then
    roles := left(btrim(coalesce(p->>'hiring', '')), 300);
    types := fair_types(p->'hiring_types');
    h_when := case when p->>'hiring_when' in ('year', 'dates') then p->>'hiring_when' else '' end;
    h_dates := case when h_when = 'dates' then left(btrim(coalesce(p->>'hiring_dates', '')), 200) else '' end;
  end if;
  if ppl = f.people and n = f.reps and roles = f.hiring and types = f.hiring_types and h_when = f.hiring_when and h_dates = f.hiring_dates and job_list = f.jobs then return 'ok'; end if;
  was := fair_note(e.title, f.created_at, f.reps, f.people) || fair_hiring_note(f.hiring, f.hiring_types, f.hiring_when, f.hiring_dates) || fair_jobs_note(f.jobs);
  fresh := fair_note(e.title, f.created_at, n, ppl) || fair_hiring_note(roles, types, h_when, h_dates) || fair_jobs_note(job_list);
  update contacts set updated_at = now(),
    notes = case when strpos(notes, was) > 0 and char_length(notes) - char_length(was) + char_length(fresh) <= 8000 then replace(notes, was, fresh)
      when strpos(notes, was) = 0 and char_length(notes) + char_length(fresh) + 2 <= 8000 then case when notes = '' then fresh else notes || E'\n\n' || fresh end
      else notes end
    where id = f.contact_id;
  update fair_firms set people = ppl, reps = n, hiring = roles, hiring_types = types, hiring_when = h_when, hiring_dates = h_dates, jobs = job_list, people_at = now() where id = f.id;
  return 'ok';
end $$;

create or replace function public.submit_fair_reg(p_token uuid, p jsonb) returns text
language plpgsql security definer set search_path = public as $$
declare r fair_reg; e events; c contacts; q jsonb; a jsonb; ans jsonb := '[]'; today date := (now() at time zone 'America/Denver')::date;
  f_org text := btrim(coalesce(p->>'org', '')); f_name text := btrim(coalesce(p->>'name', '')); f_email text := lower(btrim(coalesce(p->>'email', '')));
  f_web text := btrim(coalesce(p->>'website', '')); f_title text := btrim(coalesce(p->>'title', '')); f_phone text := btrim(coalesce(p->>'phone', ''));
  f_hiring text := btrim(coalesce(p->>'hiring', '')); f_reps int; cid uuid; note text; said text := ''; ppl jsonb; edit_id uuid := gen_random_uuid(); h_types text[]; h_when text; h_dates text; job_list jsonb; sem text; busy boolean;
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
      || fair_hiring_note(f_hiring, h_types, h_when, h_dates) || fair_jobs_note(job_list) || case when f_web <> '' then E'\nWebsite: ' || f_web else '' end || left(said, 3000);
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
  insert into fair_firms (event_id, org, website, name, title, email, phone, hiring, reps, people, answers, contact_id, edit_token, hiring_types, hiring_when, hiring_dates, jobs)
    values (e.id, f_org, f_web, f_name, f_title, f_email, f_phone, f_hiring, f_reps, ppl, ans, cid, edit_id, h_types, h_when, h_dates, job_list);
  return 'ok';
end $$;
