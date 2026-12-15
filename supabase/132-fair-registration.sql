-- Career fairs: a registration page for firms. Every career fair the club hosts gets one automatically, closed until an
-- officer opens it. Firms register from a private link without an account, and each one is added to Contacts.
-- Run once in Supabase -> SQL Editor. Safe to run again.

create table if not exists public.fair_reg (
  event_id uuid primary key references public.events (id) on delete cascade,
  token uuid not null unique default gen_random_uuid(),
  open boolean not null default false,
  listed boolean not null default false,          -- also show a button on the event page
  closes_on date,
  intro text not null default '' check (char_length(intro) <= 3000),
  questions jsonb not null default '[]' check (jsonb_typeof(questions) = 'array' and octet_length(questions::text) <= 60000),
  updated_by text not null default '',
  updated_at timestamptz not null default now()
);
create table if not exists public.fair_firms (
  id uuid primary key default gen_random_uuid(),
  event_id uuid not null references public.events (id) on delete cascade,
  created_at timestamptz not null default now(),
  org text not null check (char_length(org) between 1 and 160),
  website text not null default '' check (char_length(website) <= 300),
  name text not null check (char_length(name) between 1 and 120),
  title text not null default '' check (char_length(title) <= 160),
  email text not null check (char_length(email) <= 254),
  phone text not null default '' check (char_length(phone) <= 40),
  hiring text not null default '' check (char_length(hiring) <= 300),
  reps int not null default 1 check (reps between 1 and 20),
  answers jsonb not null default '[]',            -- [{id, q, a}]: the question is kept with its answer, so later edits don't change it
  contact_id uuid references public.contacts (id) on delete set null
);
-- Every page starts with an optional question about donating. Officers can change or remove it.
alter table public.fair_reg alter column intro set default '';
alter table public.fair_reg alter column questions set default $q$[{"id": "donate", "type": "single", "label": "Would your firm like to support WFA with a donation?", "hint": "Completely optional, and it doesn’t affect your table.", "required": false, "other": false, "options": ["Yes, please contact me about it", "Maybe, send me more information", "We’d like to give something else, like food or prizes", "Not this time"]}]$q$::jsonb;
-- Pages made before this, if nobody has edited them yet.
update public.fair_reg set questions = default where updated_by = '' and questions = '[]'::jsonb;
-- Tables are free in Spring 2027 only, so only fairs held that semester start with a line saying so.
create or replace function public.fair_reg_intro() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.intro = '' and exists (select 1 from events where id = new.event_id and date between '2027-01-01' and '2027-04-30') then
    new.intro := 'Tables are free for Spring 2027.';
  end if;
  return new;
end $$;
revoke execute on function public.fair_reg_intro() from public;
drop trigger if exists fair_reg_intro on public.fair_reg;
create trigger fair_reg_intro before insert on public.fair_reg for each row execute function public.fair_reg_intro();
update public.fair_reg r set intro = case when e.date between '2027-01-01' and '2027-04-30' then 'Tables are free for Spring 2027.' else '' end
  from public.events e where e.id = r.event_id and r.updated_by = '' and r.intro in ('', 'Tables are free for every firm.');
create unique index if not exists fair_firms_one_per_email on public.fair_firms (event_id, lower(email));

alter table public.fair_reg enable row level security;
alter table public.fair_firms enable row level security;
drop policy if exists "officers manage fair pages" on public.fair_reg;
create policy "officers manage fair pages" on public.fair_reg for all to authenticated using (public.is_officer()) with check (public.is_officer());
-- Everyone else only sees a page that's open and posted on a published event.
drop policy if exists "anyone reads posted fair pages" on public.fair_reg;
create policy "anyone reads posted fair pages" on public.fair_reg for select to anon, authenticated
  using (open and listed and exists (select 1 from public.events e where e.id = event_id and not e.draft));
drop policy if exists "officers read fair firms" on public.fair_firms;
create policy "officers read fair firms" on public.fair_firms for select to authenticated using (public.is_officer());
drop policy if exists "officers remove fair firms" on public.fair_firms;
create policy "officers remove fair firms" on public.fair_firms for delete to authenticated using (public.is_officer());
revoke all on public.fair_reg, public.fair_firms from anon, authenticated;
grant select on public.fair_reg to anon, authenticated;
grant insert, update, delete on public.fair_reg to authenticated;
grant select, delete on public.fair_firms to authenticated;

-- A page for each career fair as it's made (or when an event is changed to a career fair). Not for fairs another organization runs.
create or replace function public.make_fair_reg() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.cat = 'career_fair' and coalesce(new.host, '') = '' and coalesce(new.reg_mode, '') <> 'link' then
    insert into fair_reg (event_id) values (new.id) on conflict (event_id) do nothing;
  end if;
  return new;
end $$;
drop trigger if exists make_fair_reg on public.events;
create trigger make_fair_reg after insert or update on public.events for each row execute function public.make_fair_reg();
insert into public.fair_reg (event_id)
  select id from public.events where cat = 'career_fair' and coalesce(host, '') = '' and coalesce(reg_mode, '') <> 'link'
    and date >= (now() at time zone 'America/Denver')::date
  on conflict (event_id) do nothing;

-- What the page shows. While registration is closed, only officers get more than the title (and a draft's title stays private).
create or replace function public.get_fair_reg(p_token uuid) returns json
language plpgsql stable security definer set search_path = public as $$
declare r fair_reg; e events; is_open boolean; today date := (now() at time zone 'America/Denver')::date;
begin
  select * into r from fair_reg where token = p_token;
  if not found then return null; end if;
  select * into e from events where id = r.event_id;
  is_open := r.open and e.date >= today and (r.closes_on is null or r.closes_on >= today);
  if not is_open and not public.is_officer() then
    return json_build_object('open', false, 'title', case when r.open or not e.draft then e.title else 'WFA career fair' end);
  end if;
  return json_build_object('open', is_open, 'title', e.title, 'date', e.date,
    'start', to_char(e.start_time, 'HH24:MI'), 'end', to_char(e.end_time, 'HH24:MI'),
    'loc', e.loc, 'descr', e.descr, 'intro', r.intro, 'closes_on', r.closes_on, 'questions', r.questions);
end $$;

-- Registers a firm and adds it to Contacts. Someone who's already a contact (same email) is linked instead: blank
-- details are filled in, but nothing officers wrote is replaced, since anyone with the link can send this.
create or replace function public.submit_fair_reg(p_token uuid, p jsonb) returns text
language plpgsql security definer set search_path = public as $$
declare r fair_reg; e events; c contacts; q jsonb; a jsonb; ans jsonb := '[]'; today date := (now() at time zone 'America/Denver')::date;
  f_org text := btrim(coalesce(p->>'org', '')); f_name text := btrim(coalesce(p->>'name', '')); f_email text := lower(btrim(coalesce(p->>'email', '')));
  f_web text := btrim(coalesce(p->>'website', '')); f_title text := btrim(coalesce(p->>'title', '')); f_phone text := btrim(coalesce(p->>'phone', ''));
  f_hiring text := btrim(coalesce(p->>'hiring', '')); f_reps int; cid uuid; note text; said text := ''; sem text; busy boolean;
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
    note := 'Registered for ' || e.title || ' (' || to_char(now() at time zone 'America/Denver', 'Mon DD, YYYY') || '), bringing ' || f_reps || '.'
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
  insert into fair_firms (event_id, org, website, name, title, email, phone, hiring, reps, answers, contact_id)
    values (e.id, f_org, f_web, f_name, f_title, f_email, f_phone, f_hiring, f_reps, ans, cid);
  return 'ok';
end $$;
revoke execute on function public.get_fair_reg(uuid), public.submit_fair_reg(uuid, jsonb), public.make_fair_reg() from public;
grant execute on function public.get_fair_reg(uuid), public.submit_fair_reg(uuid, jsonb) to anon, authenticated;

-- Contacts that came from a registration page are labeled.
alter table public.contacts drop constraint if exists contacts_source_check;
alter table public.contacts add constraint contacts_source_check check (source in ('officer', 'partner_form', 'fair_form'));
