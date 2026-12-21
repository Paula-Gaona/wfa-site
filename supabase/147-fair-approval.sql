-- Career fair registration: officers approve each firm, a fair can have a maximum number of firms, and firms that
-- register after it's full go on standby. A firm sees its status on its private page and is emailed when it's approved.
-- Run once in Supabase -> SQL Editor, after 138. Safe to run again.

alter table public.fair_reg add column if not exists max_firms int check (max_firms between 1 and 200);   -- null = no maximum
-- Approving a firm is the same click that shows it on the event page (public_info). approved_at is when, and
-- approve_sent_at is when its "you're approved" email went out. Firms already on an event page count as approved and aren't emailed.
do $$ begin
  if not exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'fair_firms' and column_name = 'approved_at') then
    alter table public.fair_firms add column approved_at timestamptz;
    alter table public.fair_firms add column approve_sent_at timestamptz;
    update public.fair_firms set approved_at = now(), approve_sent_at = now() where public_info is not null;
  end if;
end $$;

-- Where a registration stands: canceled, approved, waiting (for an officer to approve it), or standby (it came in after
-- the fair filled). Every firm that hasn't canceled holds a spot, in the order they registered; approved firms always do.
create or replace function public.fair_status(f public.fair_firms) returns text
language sql stable security definer set search_path = public as $$
  select case when f.canceled_at is not null then 'canceled' when f.public_info is not null then 'approved'
    when r.max_firms is null then 'waiting'
    when (select count(*) from fair_firms g where g.event_id = f.event_id and g.id <> f.id and g.canceled_at is null
        and (g.public_info is not null or g.created_at < f.created_at or (g.created_at = f.created_at and g.id < f.id))) >= r.max_firms then 'standby'
    else 'waiting' end
  from (select (select max_firms from fair_reg where event_id = f.event_id) as max_firms) r;
$$;
revoke execute on function public.fair_status(public.fair_firms) from public, anon, authenticated;
-- For the auto-emails function, which words its emails by status.
create or replace function public.fair_status_of(p_id uuid) returns text
language sql stable security definer set search_path = public as $$
  select fair_status(f) from fair_firms f where f.id = p_id;
$$;
revoke execute on function public.fair_status_of(uuid) from public, anon, authenticated;
grant execute on function public.fair_status_of(uuid) to service_role;

-- Officers: approve a firm (or approve its latest answers), or undo that. Approving puts it on the event page.
create or replace function public.show_fair_firm(p_id uuid, p_on boolean) returns text
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_officer() then raise exception 'Officers only'; end if;
  update fair_firms f set public_info = case when p_on then jsonb_build_object('org', f.org, 'website', f.website, 'types', f.hiring_types, 'areas', f.areas, 'jobs', f.jobs) end,
      approved_at = case when p_on then coalesce(f.approved_at, now()) end
    where f.id = p_id;
  return case when found then 'ok' else 'err:gone' end;
end $$;
revoke execute on function public.show_fair_firm(uuid, boolean) from public, anon;
grant execute on function public.show_fair_firm(uuid, boolean) to authenticated;

-- Email the firm right away when it's approved for the first time, the same way its confirmation goes out (135).
drop trigger if exists fair_firms_approved_now on public.fair_firms;
create trigger fair_firms_approved_now after update of approved_at on public.fair_firms for each row
  when (new.approved_at is not null and old.approved_at is null and new.approve_sent_at is null)
  execute function public.notify_new_question();

-- The registration page: the same as before, plus whether spots are limited and, with five or fewer left, how many.
create or replace function public.get_fair_reg(p_token uuid) returns json
language plpgsql stable security definer set search_path = public as $$
declare r fair_reg; e events; is_open boolean; today date := (now() at time zone 'America/Denver')::date; spots int;
begin
  select * into r from fair_reg where token = p_token;
  if not found then return null; end if;
  select * into e from events where id = r.event_id;
  is_open := r.open and e.date >= today and (r.closes_on is null or r.closes_on >= today);
  if not is_open and not public.is_officer() then
    return json_build_object('open', false, 'title', case when r.open or not e.draft then e.title else 'WFA career fair' end);
  end if;
  if r.max_firms is not null then
    spots := greatest(0, r.max_firms - (select count(*) from fair_firms where event_id = e.id and canceled_at is null)::int);
  end if;
  return json_build_object('open', is_open, 'title', e.title, 'date', e.date,
    'start', to_char(e.start_time, 'HH24:MI'), 'end', to_char(e.end_time, 'HH24:MI'),
    'loc', e.loc, 'descr', e.descr, 'intro', r.intro, 'closes_on', r.closes_on, 'questions', r.questions,
    'limited', r.max_firms is not null, 'left', case when spots <= 5 then spots end);
end $$;

-- A firm's private page: the same as before, plus its status.
create or replace function public.get_fair_firm(p_token uuid) returns json
language sql stable security definer set search_path = public as $$
  select json_build_object('title', e.title, 'date', e.date, 'start', to_char(e.start_time, 'HH24:MI'), 'end', to_char(e.end_time, 'HH24:MI'), 'loc', e.loc,
    'org', f.org, 'reps', f.reps, 'people', f.people, 'jobs', f.jobs, 'areas', f.areas,
    'hiring', f.hiring, 'hiring_types', f.hiring_types, 'hiring_when', f.hiring_when, 'hiring_dates', f.hiring_dates, 'canceled', f.canceled_at is not null, 'can_edit', e.date >= (now() at time zone 'America/Denver')::date,
    'status', fair_status(f))
  from fair_firms f join events e on e.id = f.event_id where f.edit_token = p_token;
$$;

-- Registering: the same as before, but it answers 'ok:standby' when the fair was already full.
create or replace function public.submit_fair_reg(p_token uuid, p jsonb) returns text
language plpgsql security definer set search_path = public as $$
declare r fair_reg; e events; c contacts; q jsonb; a jsonb; ans jsonb := '[]'; today date := (now() at time zone 'America/Denver')::date;
  f_org text := btrim(coalesce(p->>'org', '')); f_name text := btrim(coalesce(p->>'name', '')); f_email text := lower(btrim(coalesce(p->>'email', '')));
  f_web text := btrim(coalesce(p->>'website', '')); f_title text := btrim(coalesce(p->>'title', '')); f_phone text := btrim(coalesce(p->>'phone', ''));
  f_hiring text := btrim(coalesce(p->>'hiring', '')); f_reps int; cid uuid; note text; said text := ''; ppl jsonb; edit_id uuid := gen_random_uuid(); h_types text[]; h_when text; h_dates text; job_list jsonb; area_list text[]; sem text; busy boolean; nf fair_firms;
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
    values (e.id, f_org, f_web, f_name, f_title, f_email, f_phone, f_hiring, f_reps, ppl, ans, cid, edit_id, h_types, h_when, h_dates, job_list, area_list)
    returning * into nf;
  return case when fair_status(nf) = 'standby' then 'ok:standby' else 'ok' end;
end $$;

-- Should show: true
select (select count(*) from information_schema.columns where table_schema = 'public' and table_name = 'fair_firms' and column_name in ('approved_at', 'approve_sent_at')) = 2
  and exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'fair_reg' and column_name = 'max_firms')
  and pg_get_functiondef('public.submit_fair_reg(uuid, jsonb)'::regprocedure) like '%ok:standby%' as ready;
