-- WFA update: the class visit outreach list (Officer tools -> Class visits -> Instructors to ask, Offices and channels).
-- One shared list of the instructors and offices officers ask about class visits, replacing the outreach workbook.
-- An officer claims a row before reaching out; each row has a status, who's handling it, dates, and notes.
-- This also loads the fall 2026 workbook (instructors, student channels, department offices) with where each one stood.
-- Rows nobody had started on come in unclaimed, so any officer can take them.
-- Run once in Supabase -> SQL Editor. Safe to run again (rows already on the list are left alone).

create table if not exists public.visit_leads (
  id uuid primary key default gen_random_uuid(),
  kind text not null default 'instructor' check (kind in ('instructor', 'channel', 'office')),
  name text not null,
  email text not null default '',
  form_url text not null default '',           -- UVU directory message form, for people with no published email
  phone text not null default '',
  department text not null default '',
  courses text not null default '',
  sections text not null default '',
  online boolean not null default false,       -- teaches only online: ask for an announcement, not a visit
  reaches text not null default '',            -- channels: who it reaches
  ask text not null default '',                -- channels and offices: what to ask for
  status text not null default 'new' check (status in ('new', 'sent', 'follow_up', 'approved', 'scheduled', 'presented', 'declined')),
  owner text,                                  -- the officer's email; null = not claimed
  contacted_on date,
  follow_up date,
  notes text not null default '',
  source_url text not null default '',
  created_by text default public.jwt_email(),
  created_at timestamptz not null default now(),
  updated_by text,
  updated_at timestamptz not null default now()
);
create unique index if not exists visit_leads_name on public.visit_leads (lower(btrim(name)));
alter table public.visit_leads enable row level security;
drop policy if exists "officers manage visit leads" on public.visit_leads;
create policy "officers manage visit leads" on public.visit_leads for all using (public.is_officer()) with check (public.is_officer());
grant select, insert, update, delete on public.visit_leads to authenticated, service_role;

-- Claim an unclaimed row. Returns 'ok', or 'taken' if someone else got it first.
create or replace function public.claim_visit_lead(p_id uuid) returns text
language plpgsql security definer set search_path = public as $$
declare me text := public.jwt_email(); n int;
begin
  if not public.is_officer() then return 'officers'; end if;
  update visit_leads set owner = me, updated_by = me, updated_at = now() where id = p_id and owner is null;
  get diagnostics n = row_count;
  return case when n > 0 then 'ok' else 'taken' end;
end $$;
revoke execute on function public.claim_visit_lead(uuid) from public, anon;
grant execute on function public.claim_visit_lead(uuid) to authenticated;

-- Sections: each class section an instructor said we can visit (the days and time it meets). An officer claims a
-- section by picking one of its days, which makes the class visit. Other sections of the same instructor stay open.
create table if not exists public.visit_sections (
  id uuid primary key default gen_random_uuid(),
  lead_id uuid not null references public.visit_leads(id) on delete cascade,
  course text not null,                        -- 'MGMT 2340' (the section number is optional)
  num integer generated always as identity,    -- the site's own number for this section, shown as #12
  room text not null default '',
  days int[] not null default '{}',            -- 1 = Monday ... 5 = Friday
  start_time time not null,
  end_time time,
  from_date date,                              -- visits can happen from this day (null = any time)
  until_date date,                             -- last day for a visit
  notes text not null default '',
  visit_id uuid references public.class_visits(id) on delete set null,   -- the visit, once an officer claims it
  created_by text default public.jwt_email(),
  created_at timestamptz not null default now()
);
alter table public.visit_sections enable row level security;
drop policy if exists "officers manage visit sections" on public.visit_sections;
create policy "officers manage visit sections" on public.visit_sections for all using (public.is_officer()) with check (public.is_officer());
grant select, insert, update, delete on public.visit_sections to authenticated, service_role;

-- Claim a section for one of the days it meets. Returns 'ok', 'taken' (someone got it first), 'date' (not a day it
-- meets, or outside the instructor's dates), 'wait' (the instructor hasn't said yes yet), or 'gone'.
create or replace function public.claim_visit_section(p_id uuid, p_date date) returns text
language plpgsql security definer set search_path = public as $$
declare me text := public.jwt_email(); s visit_sections; prof text; st text; vid uuid;
begin
  if not public.is_officer() then return 'officers'; end if;
  select * into s from visit_sections where id = p_id for update;
  if s.id is null then return 'gone'; end if;
  if s.visit_id is not null then return 'taken'; end if;
  select name, status into prof, st from visit_leads where id = s.lead_id;
  if st not in ('approved', 'scheduled', 'presented') then return 'wait'; end if;
  if p_date is null or p_date < (now() at time zone 'America/Denver')::date or not (extract(isodow from p_date)::int = any(s.days))
     or (s.from_date is not null and p_date < s.from_date) or (s.until_date is not null and p_date > s.until_date) then return 'date'; end if;
  insert into class_visits (course, professor, room, date, start_time, end_time, notes, officer, created_by)
    values (left(s.course, 110) || ' (#' || s.num || ')', left(coalesce(prof, ''), 80), s.room, p_date, s.start_time, s.end_time, s.notes, me, me) returning id into vid;
  update visit_sections set visit_id = vid where id = p_id;
  -- Every section has an officer: the instructor is Scheduled.
  if not exists (select 1 from visit_sections where lead_id = s.lead_id and visit_id is null) then
    update visit_leads set status = 'scheduled', updated_by = me, updated_at = now() where id = s.lead_id and status in ('new', 'sent', 'follow_up', 'approved');
  end if;
  return 'ok';
end $$;
revoke execute on function public.claim_visit_section(uuid, date) from public, anon;
grant execute on function public.claim_visit_section(uuid, date) to authenticated;

-- Only presidents, vice presidents, advisors, and admins can put another officer on a class visit. Everyone else
-- can add themselves or leave it open. (Run from the SQL Editor, anything goes.)
create or replace function public.class_visit_officer_guard() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or public.is_leader() then return new; end if;
  if new.officer is not null and lower(new.officer) <> lower(coalesce(public.jwt_email(), ''))
     and (tg_op = 'INSERT' or new.officer is distinct from old.officer) then
    raise exception 'You can add yourself to a class visit or leave it open. Presidents and vice presidents can assign other officers.';
  end if;
  return new;
end $$;
drop trigger if exists class_visit_officer_guard on public.class_visits;
create trigger class_visit_officer_guard before insert or update on public.class_visits for each row execute function public.class_visit_officer_guard();

-- The fall 2026 workbook.

insert into public.visit_leads (kind, name, email, form_url, phone, department, courses, sections, reaches, ask, status, owner, contacted_on, follow_up, notes, source_url, online) values
  ('instructor', 'Shalece Nuttall', '', 'https://www.uvu.edu/directory/message/?id=NEtCS3lLUWRsaXUwZ2hSY2RmMStidz09', '', 'Academic Advising - CHPS', 'IM 2600', 'Posted syllabi: IM 2600: 003. Confirm times and rooms.', '', '', 'new', null, null, null, '', '', false),
  ('instructor', 'Hasmik Sargsian', 'Hasmik.Sargsian@uvu.edu', 'https://www.uvu.edu/directory/message/?id=bUh4cXViZ2o4WWNLYVpXdnc2NGNDUT09', '', 'Career and Internship Center', 'MGMT 2400', 'Online: MGMT 2400 X06', '', '', 'new', 'landonbender17@gmail.com', null, null, '', '', true),
  ('instructor', 'Adam Welch', '', 'https://www.uvu.edu/directory/message/?id=dmpaem1ZUGE1c1pHdW1qQ0hiYy9GUT09', '801-863-8098', 'Marketing', 'MKTG 2390', '', '', '', 'new', null, null, null, '', '', false),
  ('instructor', 'Alyssa Devey Bailey', '10697131@uvu.edu', 'https://www.uvu.edu/directory/message/?id=T3prT1JkMmROZHUvNDc3Y0J1bkJyUT09', '801-863-5248', 'Marketing', 'MKTG 2200G', 'Online: MKTG 2200G X18', '', '', 'new', '11038449@uvu.edu', null, null, '', '', true),
  ('instructor', 'Amy Bettridge', 'amy.bettridge@uvu.edu', 'https://www.uvu.edu/directory/message/?id=dHgzc1d3MHdTcW5XcWJRZmxtVmFQQT09', '801-863-7571', 'Marketing', 'MKTG 2200G', 'Online: MKTG 2200G X06, MKTG 2200G X07', '', '', 'new', '11038449@uvu.edu', null, null, '', '', false),
  ('instructor', 'Chantelle Turner', '', 'https://www.uvu.edu/directory/message/?id=VTVCZHJQcUVXM2R6S2hMNGhPcDhCZz09', '801-863-8098', 'Marketing', 'MKTG 2390', 'Posted syllabi: MKTG 2390: 009, 013. Confirm times and rooms.', '', '', 'new', null, null, null, '', '', false),
  ('instructor', 'David Brewer', 'DBrewer@uvu.edu', 'https://www.uvu.edu/directory/message/?id=SlpEaTNzdTBpTlpaQ0xMaVpiWXFBQT09', '801-863-5504', 'Marketing', 'MKTG 2390', '', '', '', 'new', '10969441@uvu.edu', null, null, '', '', false),
  ('instructor', 'Echo Taylor', 'echo.taylor@uvu.edu', 'https://www.uvu.edu/directory/message/?id=QmhBdmdVTDU2cUVKRE8wN01KZ1dzdz09', '801-863-8098', 'Marketing', 'MKTG 2390', '', '', '', 'new', '10969441@uvu.edu', null, null, '', '', false),
  ('instructor', 'Emilee Johnson', '', 'https://www.uvu.edu/directory/message/?id=T2w3dk9URGs0U3pUeUhvTlJXNFNSdz09', '801-863-0921', 'Marketing', 'MKTG 2200G', 'Posted syllabi: MKTG 2200G: 005. Confirm times and rooms.', '', '', 'new', null, null, null, '', '', false),
  ('instructor', 'Felix Greger', 'Felix.Greger@uvu.edu', 'https://www.uvu.edu/directory/message/?id=UEh6V3VwM1I0cXEyYVlyUCs0SVhyUT09', '801-863-8098', 'Marketing', 'MKTG 2390', 'Online: MKTG 2390 X06, MKTG 2390 X07', '', '', 'new', '10969441@uvu.edu', null, null, '', '', true),
  ('instructor', 'Glen Thaxton', 'glen.thaxton@uvu.edu', 'https://www.uvu.edu/directory/message/?id=WVJsaTU1Q2JRNVpqcWlWQU13RDlmdz09', '801-863-4590', 'Marketing', 'MKTG 2390', 'Online: MKTG 2390 X05', '', '', 'new', '10969441@uvu.edu', null, null, '', '', false),
  ('instructor', 'Heather Kennedy', 'HKennedy@uvu.edu', 'https://www.uvu.edu/directory/message/?id=bGFnTDBaYXFpT05aVmx2MWhhOTdrQT09', '801-863-8098', 'Marketing', 'MKTG 2390', '', '', '', 'new', '10969441@uvu.edu', null, null, '', '', false),
  ('instructor', 'Ian Gillespie', 'IGillespie@uvu.edu', 'https://www.uvu.edu/directory/message/?id=L2d4VENMOG4zeFNVZ2JwRmI1U3ZpUT09', '801-863-8098', 'Marketing', 'MKTG 2390, MKTG 3600', 'Online: MKTG 2390 X15', '', '', 'new', '10969441@uvu.edu', null, null, '', '', false),
  ('instructor', 'Jared Nesbit', 'Jared.Nesbit@uvu.edu', 'https://www.uvu.edu/directory/message/?id=MysxRmpia2d6RG9WaXduOWxnQS93QT09', '801-863-8098', 'Marketing', 'MKTG 2200G', '', '', '', 'new', '11038449@uvu.edu', null, null, '', '', false),
  ('instructor', 'Jeffrey Sandberg', 'Jeffrey.Sandberg@uvu.edu', 'https://www.uvu.edu/directory/message/?id=ZnRuc081ckF3czBpTHVRU3lRN1NkUT09', '801-863-8098', 'Marketing', 'MKTG 2390', 'Online: MKTG 2390 X13, MKTG 2390 X14, MKTG 2390 X16', '', '', 'new', '10969441@uvu.edu', null, null, '', '', true),
  ('instructor', 'Kathy Berrett', 'KBerrett@uvu.edu', 'https://www.uvu.edu/directory/message/?id=bXR3U2I5dENqN0I4ZW51bXBKbWs5QT09', '801-863-8098', 'Marketing', 'MKTG 2390', 'Online: MKTG 2390 X03', '', '', 'new', '10969441@uvu.edu', null, null, '', '', true),
  ('instructor', 'Kennedy Ramsey', 'kennedy.ramsey@uvu.edu', 'https://www.uvu.edu/directory/message/?id=ZjVkMXRoT2J3MEFGTVdOaG00UjZtQT09', '801-863-8098', 'Marketing', 'MKTG 2200G', 'Online: MKTG 2200G X01, MKTG 2200G X19', '', '', 'new', '11038449@uvu.edu', null, null, '', '', true),
  ('instructor', 'Kimberli Lawson', 'klawson@uvu.edu', 'https://www.uvu.edu/directory/message/?id=aXBqTEd1aXZaeEFud0JQdlBwV1RJZz09', '801-863-5989', 'Marketing', 'MKTG 2200G', 'Online: MKTG 2200G X03, MKTG 2200G X04, MKTG 2200G X05, MKTG 2200G X15', '', '', 'new', '11038449@uvu.edu', null, null, '', '', false),
  ('instructor', 'Marj Hermansen', '', 'https://www.uvu.edu/directory/message/?id=dFZwY0xHWm1kaDlSR21CUVFJcHZOZz09', '801-863-8098', 'Marketing', 'MKTG 2200G', '', '', '', 'new', '11038449@uvu.edu', null, null, '', '', false),
  ('instructor', 'McKenna Runnells', '', 'https://www.uvu.edu/directory/message/?id=Q0toU0xmTjVDYm9UbjJUeHZnQnZiQT09', '801-863-8098', 'Marketing', 'MKTG 2390', '', '', '', 'new', null, null, null, '', '', false),
  ('instructor', 'Michelle McPherson', 'mmcpherson@uvu.edu', 'https://www.uvu.edu/directory/message/?id=SkVod1lKVzh2aEdkYkNseGlsYmphUT09', '801-863-5991', 'Marketing', 'MKTG 2200G', 'Online: MKTG 2200G X08, MKTG 2200G X09', '', '', 'new', '11038449@uvu.edu', null, null, '', '', false),
  ('instructor', 'Mike Steed', 'msteed@uvu.edu', 'https://www.uvu.edu/directory/message/?id=V0NHSG0veFAvdkFvMWFuN3FyZ01zZz09', '801-863-8098', 'Marketing', 'MKTG 2390, MKTG 3600', 'Online: MKTG 2390 X04, MKTG 3600 X06', '', '', 'new', '10969441@uvu.edu', null, null, '', '', true),
  ('instructor', 'Rebecca Clegg', 'Rebecca.Clegg@uvu.edu', 'https://www.uvu.edu/directory/message/?id=Rm5yL3pNV2RTL2RhelNJdW5ybzQxZz09', '801-863-8098', 'Marketing', 'MKTG 2200G', '', '', '', 'new', '11038449@uvu.edu', null, null, '', '', false),
  ('instructor', 'Reece DeMille', '', 'https://www.uvu.edu/directory/message/?id=WVA3K29ma05HdUdKK0o2RnVKeGw2dz09', '801-863-8098', 'Marketing', 'MKTG 2390', 'Online: MKTG 2390 X01, MKTG 2390 X02', '', '', 'new', '10969441@uvu.edu', null, null, '', '', false),
  ('instructor', 'Sheila Christensen', 'schristensen@uvu.edu', 'https://www.uvu.edu/directory/message/?id=MUNLbFBDUmlFSlliSXQrVDhHM2k5QT09', '801-863-8098', 'Marketing', 'MKTG 2200G', 'Online: MKTG 2200G X16, MKTG 2200G X17', '', '', 'new', '11038449@uvu.edu', null, null, '', '', true),
  ('instructor', 'Tim Garrick', '', 'https://www.uvu.edu/directory/message/?id=MTlrbFBrbGJwU25vQWQwenNTYUo5Zz09', '801-863-2686', 'Marketing', 'MKTG 2200G', '', '', '', 'new', null, null, null, '', '', false),
  ('instructor', 'Xanthe Farnworth', 'xanthe.farnworth@uvu.edu', 'https://www.uvu.edu/directory/message/?id=MFVYZUVjNTI2K2dwdkk1UVNwUmRQUT09', '801-863-8531', 'Marketing', 'MKTG 2200G', 'Online: MKTG 2200G X10, MKTG 2200G X11, MKTG 2200G X12', '', '', 'new', '11038449@uvu.edu', null, null, '', '', false),
  ('instructor', 'Ashlee Barker', 'barkeras@uvu.edu', 'https://www.uvu.edu/directory/message/?id=VXdLaTJocU5mSmtucHQzQkowcTI2QT09', '(801)8636570', 'Mathematical and Quantitative Reasoning', 'MGMT 2240', 'Online: MGMT 2240 X03, MGMT 2240 X04', '', '', 'new', 'landonbender17@gmail.com', null, null, '', '', true),
  ('instructor', 'Meagan Ricks', '', 'https://www.uvu.edu/directory/message/?id=cXRsTllrZk90UDVTd2xQNlZlTkNmZz09', '801-863-8134', 'Organizational Leadership', 'MKTG 2200G', '', '', '', 'new', null, null, null, '', '', false),
  ('instructor', 'Richard Morrey', '', 'https://www.uvu.edu/directory/message/?id=bUlYV3I2YmJ0UWg0V2NyVENHQ0VXZz09', '801-863-8134', 'Organizational Leadership', 'MGMT 2340', '', '', '', 'new', null, null, null, '', '', false),
  ('instructor', 'Russell Johnson', '', 'https://www.uvu.edu/directory/message/?id=V0xhUHd2Sk04STJvbHZSMWpZVzFUdz09', '801-863-8134', 'Organizational Leadership', 'MGMT 1010', 'Posted syllabi: MGMT 1010: 001, X01, X02, X03. X sections are likely online. Confirm.', '', '', 'new', null, null, null, '', '', false),
  ('instructor', 'Tabatha Davis', '', 'https://www.uvu.edu/directory/message/?id=ZXRKa25vOU9mMEZUL0U1cDlXVllKZz09', '801-863-8931', 'Organizational Leadership', 'MKTG 2390', '', '', '', 'new', null, null, null, '', '', false),
  ('instructor', 'Bunney Schmidt', 'schmidbu@uvu.edu', 'https://www.uvu.edu/directory/message/?id=VGpCck0yVHR4cjM5dXNkVjBRMnZoQT09', '801-863-8381', 'Accounting', 'ACC 2110', '', '', '', 'new', 'paula.gaona@uvu.edu', null, null, 'Fall 2026: Sent, handled by Patricia.', '', false),
  ('instructor', 'David Waite', 'dwaite@uvu.edu', 'https://www.uvu.edu/directory/message/?id=YnNlakRmbWZ4aHpPZGEzSDBMbGUxQT09', '801-863-4722', 'Accounting', 'ACC 2110', 'Posted syllabi: ACC 2110: X01-X03. X sections are likely online. Confirm.', '', '', 'sent', '10891098@uvu.edu', null, null, '', '', false),
  ('instructor', 'Griffin Walker', 'Griffin.Walker@uvu.edu', 'https://www.uvu.edu/directory/message/?id=L05VdVVZa3RjNlVvL1hYQ0Z5bXpDdz09', '801-863-8526', 'Accounting', 'ACC 2110', 'Online: ACC 2110 X07, ACC 2110 X08, ACC 2110 X09', '', '', 'new', 'paula.gaona@uvu.edu', null, null, 'Fall 2026: Sent, handled by Patricia.
Proffesor will make an annoucements.', '', false),
  ('instructor', 'Jeff Williams', 'jeff.williams@uvu.edu', 'https://www.uvu.edu/directory/message/?id=ZjM2ek0zdEVUWFM1MDZuTHUyVmlQQT09', '801-863-8202', 'Accounting', 'ACC 2110', 'Online: ACC 2110 X03, ACC 2110 X04, ACC 2110 X05, ACC 2110 X06', '', '', 'new', 'paula.gaona@uvu.edu', null, null, 'Allowed a class visit in Fall 2026. Not asked yet for spring.
Fall 2026: Sent, handled by Patricia.', '', false),
  ('instructor', 'Joel Helquist', '', 'https://www.uvu.edu/directory/message/?id=NUhTQUFpcTRMV3MxZy9IUUpNcUVmdz09', '801-863-8307', 'Accounting', 'ACC 2110', 'Online: ACC 2110 X10, ACC 2110 X11, ACC 2110 X12', '', '', 'new', 'paula.gaona@uvu.edu', null, null, 'Fall 2026: Sent, handled by Patricia.', '', true),
  ('instructor', 'Kyle Stubbs', '', 'https://www.uvu.edu/directory/message/?id=Z09aUUZkRnN2UjFKTkxPUVJiR2t1dz09', '801-863-7186', 'Accounting', 'ACC 2120', 'Posted syllabi: ACC 2120: 001, 002, X01, X02, X03. X sections are likely online. Confirm.', '', '', 'declined', '10891098@uvu.edu', null, null, 'Online classes. He will sent an annoucement.', '', false),
  ('instructor', 'Mike White', '', 'https://www.uvu.edu/directory/message/?id=YVhUalJWOS9Xdnh1ZmYranNHRDUxUT09', '801-863-8526', 'Accounting', 'ACC 2120', 'Posted syllabi: ACC 2120: 601. Confirm times and rooms.', '', '', 'new', null, null, null, 'Not found in the Outlook directory.', '', false),
  ('instructor', 'RJ Mattei', 'rmattei@uvu.edu', 'https://www.uvu.edu/directory/message/?id=WGlUTDBEZWE1SStRSGdXU040Y1kxQT09', '801-863-8526', 'Accounting', 'ACC 2110', 'Online: ACC 2110 X01, ACC 2110 X02', '', '', 'new', 'paula.gaona@uvu.edu', null, null, 'Fall 2026: Sent, handled by Patricia.', '', false),
  ('instructor', 'Sheri Thomas', '', 'https://www.uvu.edu/directory/message/?id=Z2x6dElqb1MwbnJvR0tvYUxJdnN4QT09', '801-863-8526', 'Accounting', 'ACC 2110, ACC 2120', 'Posted syllabi: ACC 2120: 003, 004. Confirm times and rooms.', '', '', 'scheduled', '10891098@uvu.edu', null, null, 'Asked to confirm room number. waiting for reply.
Visit: Nov 5, At 11:30 a.m. and 1:00p.m.. Room KB 458', '', false),
  ('instructor', 'Alex Brockbank', 'alex.brockbank@uvu.edu', 'https://www.uvu.edu/directory/message/?id=S0JXbGpVWkhvRXlkbzFEUkJFR0RvZz09', '(801) 863-8807', 'Finance and Economics', 'FIN 1060', 'Posted syllabi: FIN 1060: 001. Confirm times and rooms.', '', '', 'sent', '10891098@uvu.edu', null, null, '', '', false),
  ('instructor', 'Dr. Amir Kia', 'akia@uvu.edu', 'https://www.uvu.edu/directory/message/?id=ZWY4a1lSUUVJdkR4WElTOEZ6eEZSUT09', '(801) 863-8807', 'Finance and Economics', 'ECON 2010', 'Online: ECON 2010 X01, ECON 2010 X02, ECON 2010 X03', '', '', 'new', '11038449@uvu.edu', null, null, 'Fall 2026: Sent, handled by Patricia.', '', true),
  ('instructor', 'Dr. Gary Wixom', 'wixomga@uvu.edu', 'https://www.uvu.edu/directory/message/?id=UmE2UkhqV0xIZWs4ZlhWR1hDWXhHQT09', '(801) 863-8807', 'Finance and Economics', 'ECON 2010', 'Online: ECON 2010 X04, ECON 2010 X05', '', '', 'new', '11038449@uvu.edu', null, null, 'Fall 2026: Sent, handled by Patricia.
Asked if he would sent an annoucement. I gave him the website link and the QR code.', '', true),
  ('instructor', 'Dr. Laura Ricaldi', '', 'https://www.uvu.edu/directory/message/?id=NTVLT21SK1RWNjVGN0Y4VG92ejhqdz09', '(801) 863-8807', 'Finance and Economics', 'FIN 2210', '', '', '', 'sent', '10891098@uvu.edu', null, null, '', '', false),
  ('instructor', 'Dr. Maritza Sotomayor', '', 'https://www.uvu.edu/directory/message/?id=a0pCTExuczgwZThkYmtiakxtQ2l4Zz09', '(801) 863-8807', 'Finance and Economics', 'ECON 2020', 'Posted syllabi: ECON 2020: 001, X01, X02. X sections are likely online. Confirm.', '', '', 'presented', '10891098@uvu.edu', '2026-10-29', null, 'It went great. Every student scanned the QR code and Jaccon and I share our linkedin profiles.
Visit: Oct 29, At 11:30 a.m. Room KB 407', '', false),
  ('instructor', 'Dr. Rachel Bi', 'rachel.bi@uvu.edu', 'https://www.uvu.edu/directory/message/?id=ZlErTlhVeEQxcEt1SDlMZG8wVUdXdz09', '(801) 863-8807', 'Finance and Economics', 'FIN 3100', 'Online: FIN 3100 X08', '', '', 'new', 'paula.gaona@uvu.edu', null, null, 'Fall 2026: Sent, handled by Patricia.', '', true),
  ('instructor', 'JaNae Wilson', '', 'https://www.uvu.edu/directory/message/?id=Z0p5eG5qRDExbG5KUk1qQVJwSC8vUT09', '(801) 863-8807', 'Finance and Economics', 'FIN 2210', '', '', '', 'sent', '10891098@uvu.edu', null, null, '', '', false),
  ('instructor', 'John Pilkinton', 'John.Pilkinton@uvu.edu', 'https://www.uvu.edu/directory/message/?id=MmExM3FNTkxLeDIxbE9kS201c1hyUT09', '(801) 863-8807', 'Finance and Economics', 'ECON 2010, FIN 3100', 'Online: ECON 2010 X06, ECON 2010 X07, FIN 3100 X03', '', '', 'new', 'paula.gaona@uvu.edu', null, null, 'Fall 2026: Sent, handled by Patricia.', '', true),
  ('instructor', 'Keith Johnston', '', 'https://www.uvu.edu/directory/message/?id=d1c2YVZ2VmZVV3h0L3NRa2M2K0tJUT09', '(801) 863-8807', 'Finance and Economics', 'FIN 1060', '', '', '', 'sent', '10891098@uvu.edu', null, null, '', '', false),
  ('instructor', 'Larry Peterson', '', 'https://www.uvu.edu/directory/message/?id=UzJjTFRnTmRsTlNpRlQwLzBqcnBKZz09', '(801) 863-8807', 'Finance and Economics', 'FIN 1060', '', '', '', 'sent', '10891098@uvu.edu', null, null, '', '', false),
  ('instructor', 'Luke Dean', 'luke.dean@uvu.edu', 'https://www.uvu.edu/directory/message/?id=cHE3Vkt2SjJrTnJkSS9zV1NNRVc4QT09', '(801) 863-8807', 'Finance and Economics', 'FIN 1060, FIN 2210', '', '', '', 'sent', '10891098@uvu.edu', null, null, '', '', false),
  ('instructor', 'Mark Acor', 'mark.acor@uvu.edu', 'https://www.uvu.edu/directory/message/?id=TFFSWk5PZHF4bW54dkQ2bXljY1R6QT09', '(801) 863-8807', 'Finance and Economics', 'ECON 2010', '', '', '', 'new', '11038449@uvu.edu', null, null, 'Fall 2026: Sent, handled by Patricia.', '', false),
  ('instructor', 'Professor Andre Oliveira', '', 'https://www.uvu.edu/directory/message/?id=d01kYyttcUtSNFdGNjlqWFBjSWNIQT09', '(801) 863-8807', 'Finance and Economics', 'ECON 2010', 'Posted syllabi: ECON 2010: 002, X03, X08. X sections are likely online. Confirm.', '', '', 'sent', '10891098@uvu.edu', null, null, '', '', false),
  ('instructor', 'Robert Reay', '', 'https://www.uvu.edu/directory/message/?id=WXYvdmhkVDJwU1RQdnZaSU03MGVadz09', '(801) 863-8807', 'Finance and Economics', 'FIN 2210', '', '', '', 'sent', '10891098@uvu.edu', null, null, '', '', false),
  ('instructor', 'Ryan Law', 'ryan.law@uvu.edu', 'https://www.uvu.edu/directory/message/?id=RFlORWlPYWphOFlsZHdYSktkT3BlZz09', '(801) 863-8807', 'Finance and Economics', 'FIN 2210', '', '', '', 'sent', '10891098@uvu.edu', null, null, '', '', false),
  ('instructor', 'Scott Stratton', '', 'https://www.uvu.edu/directory/message/?id=c0RpeUhvQldnMHlhU01hSVNQNDVHUT09', '(801) 863-8807', 'Finance and Economics', 'FIN 1060, FIN 2210', '', '', '', 'sent', '10891098@uvu.edu', null, null, '', '', false),
  ('instructor', 'Shane Stewart', '', 'https://www.uvu.edu/directory/message/?id=S0RudUtzS2p4SHJ2dGU1SHc1NVNhQT09', '(801) 863-8807', 'Finance and Economics', 'FIN 2210', '', '', '', 'sent', '10891098@uvu.edu', null, null, '', '', false),
  ('instructor', 'Steven Wallen', '', 'https://www.uvu.edu/directory/message/?id=WGlNeG94VjUzRlpZNkw5b2FCZ3E3UT09', '(801) 863-8807', 'Finance and Economics', 'ECON 1010', '', '', '', 'sent', '10891098@uvu.edu', null, null, '', '', false),
  ('instructor', 'Stewart Campbell', '', 'https://www.uvu.edu/directory/message/?id=UnlSSmJiemJId3Fjck0wUExLMUU1UT09', '(801) 863-8807', 'Finance and Economics', 'FIN 2210', '', '', '', 'sent', '10891098@uvu.edu', null, null, '', '', false),
  ('instructor', 'Victor Fong', 'Victor.Fong@uvu.edu', 'https://www.uvu.edu/directory/message/?id=ZDdYaU5KUzhKQ3FtblFoYVlWVk91dz09', '(801) 863-8807', 'Finance and Economics', 'ECON 2010, FIN 3100', '', '', '', 'new', 'paula.gaona@uvu.edu', null, null, 'Fall 2026: Sent, handled by Patricia.', '', false),
  ('instructor', 'Daniel Hu', 'Daniel.Hu@uvu.edu', '', '', 'Not found in public directory', 'MGMT 2400', 'Online: MGMT 2400 X05', '', '', 'new', 'landonbender17@gmail.com', null, null, 'Fall 2026: Sent, handled by Patricia.', '', true),
  ('instructor', 'Nicole Swan', '', '', '', 'Not found in public directory', 'MKTG 2390', 'Posted syllabi: MKTG 2390: X10, X11. X sections are likely online. Confirm.', '', '', 'new', null, null, null, 'Not found in the Outlook directory.', '', false),
  ('instructor', 'Pauline Clauson', '', '', '', 'Not found in public directory', 'ENTR 2930R', 'Posted syllabi: ENTR 2930R: X01, X02. X sections are likely online. Confirm.', '', '', 'new', null, null, null, 'Not found in the Outlook directory.', '', false),
  ('instructor', 'Dr. Ruhul Kuddus', 'ruhul.kuddus@uvu.edu', 'https://www.uvu.edu/directory/message/?id=KzcrQ2kvcFpwY2NMaG9YZFBtSVc5QT09', '801-863-8511', 'Biology', 'BIOL 1610', '', '', '', 'new', null, null, null, '', '', false),
  ('instructor', 'Dr. Thomas Ogden', 'heath.ogden@uvu.edu', 'https://www.uvu.edu/directory/message/?id=M05RVGhuQXREWVhSempyMDFJSm44UT09', '801-863-8511', 'Biology', 'BIOL 1010', '', '', '', 'new', null, null, null, '', '', false),
  ('instructor', 'Margie Beucher', '', 'https://www.uvu.edu/directory/message/?id=K3lLNU4yL1gzMHAvMUZXNmlpUmtsQT09', '801-863-8511', 'Biology', 'BIOL 1010, BIOL 1610', '', '', '', 'new', null, null, null, '', '', false),
  ('instructor', 'Chad Ostler', '', 'https://www.uvu.edu/directory/message/?id=MDJ5aTdrNFZsVThXMHhEVUtucjZaUT09', '', 'First-Year Advising Center', 'HIST 2710', 'Posted syllabi: HIST 2710: 001, X01. X sections are likely online. Confirm.', '', '', 'new', null, null, null, '', '', false),
  ('instructor', 'Jim Moss', 'jim.moss@uvu.edu', 'https://www.uvu.edu/directory/message/?id=cysxKytjS1Y2WTBJR1V4TFJLNGdaQT09', '', 'Herbert Institute', 'POLS 1100', 'Posted syllabi: POLS 1100: 001. Confirm times and rooms.', '', '', 'new', null, null, null, '', '', false),
  ('instructor', 'Douglas Schiffman', '', 'https://www.uvu.edu/directory/message/?id=b3NGT3RvUEpYdERiQzRjTk9wbTk2QT09', '(801)8636570', 'Mathematical and Quantitative Reasoning', 'MATH 1050', 'Posted syllabi: MATH 1050: 601. Confirm times and rooms.', '', '', 'new', null, null, null, '', '', false),
  ('instructor', 'Dr. Hazel McKenna', 'Hazel.McKenna@uvu.edu', 'https://www.uvu.edu/directory/message/?id=SU45dkROT2thMERTUVVKSFRkYnQzQT09', '(801)8636570', 'Mathematical and Quantitative Reasoning', 'MAT 1035', '', '', '', 'new', null, null, null, '', '', false),
  ('instructor', 'Hyunjeong Lee', 'HLee@uvu.edu', 'https://www.uvu.edu/directory/message/?id=VHJHclNTVXlCTzVILzVPWDMxN09pZz09', '(801)8636570', 'Mathematical and Quantitative Reasoning', 'MAT 1030', '', '', '', 'new', null, null, null, '', '', false),
  ('instructor', 'Keith White', 'Keith.White@uvu.edu', 'https://www.uvu.edu/directory/message/?id=UXU5b1hJM3E3WjVHaU5nS29jR3FYdz09', '(801)8636570', 'Mathematical and Quantitative Reasoning', 'MAT 1035', '', '', '', 'new', null, null, null, '', '', false),
  ('instructor', 'Kuan-Chun Chen', 'KChen@uvu.edu', 'https://www.uvu.edu/directory/message/?id=MGQ0aStiV3NYbzVOZ3NaODFIdDNqUT09', '(801)8636570', 'Mathematical and Quantitative Reasoning', 'MAT 1030', '', '', '', 'new', null, null, null, '', '', false),
  ('instructor', 'Mr. Jon Anderson', 'ANDERSJP@uvu.edu', 'https://www.uvu.edu/directory/message/?id=Skh5YkNLem5iTFBrZy9TT0ZtbWdjZz09', '(801)8636570', 'Mathematical and Quantitative Reasoning', 'MAT 1030, MAT 1035', '', '', '', 'new', null, null, null, '', '', false),
  ('instructor', 'Roxanne Brinkerhoff', 'MBrinkerhoff@uvu.edu', 'https://www.uvu.edu/directory/message/?id=R3pIY09FUGkrUGN6N0NqUDNHRWtOQT09', '(801)8636570', 'Mathematical and Quantitative Reasoning', 'MAT 1030', '', '', '', 'new', null, null, null, '', '', false),
  ('instructor', 'Alexis Barrett', '', 'https://www.uvu.edu/directory/message/?id=Y0RuLzE4TXZQK1JjK1Q0enprT1B3Zz09', '801-863-7081', 'Mathematics', 'MATH 1050', 'Posted syllabi: MATH 1050: 028. Confirm times and rooms.', '', '', 'new', null, null, null, '', '', false),
  ('instructor', 'Christine Walker', 'Christine.Walker@uvu.edu', 'https://www.uvu.edu/directory/message/?id=YTl2NHNUSWY2NTRFOEU1ampRd2hQdz09', '801-863-7081', 'Mathematics', 'MATH 1050, MATH 1055', '', '', '', 'new', null, null, null, '', '', false),
  ('instructor', 'Dallas Smith', 'dallas.smith@uvu.edu', 'https://www.uvu.edu/directory/message/?id=Wkh1d2l5bUpXWldTdGI0Nk0yVnBQQT09', '801-863-7081', 'Mathematics', 'MATH 1050', '', '', '', 'new', null, null, null, '', '', false),
  ('instructor', 'Dr. Harish Bhatt', 'Harish.Bhatt@uvu.edu', 'https://www.uvu.edu/directory/message/?id=aG5aSGI3Y2x1ZkMxdnEvMFFUSGZ6QT09', '801-863-7081', 'Mathematics', 'MATH 1055', 'Posted syllabi: MATH 1055: X02. X sections are likely online. Confirm.', '', '', 'new', null, null, null, '', '', false),
  ('instructor', 'Dr. Inyoung Lee', 'inyoung.lee@uvu.edu', 'https://www.uvu.edu/directory/message/?id=bE83VFd0ZXVCUzJZZTU3TnhZdE9xUT09', '801-863-7081', 'Mathematics', 'STAT 2040', '', '', '', 'new', null, null, null, '', '', false),
  ('instructor', 'Dr. Michael Gundlach', 'michael.gundlach@uvu.edu', 'https://www.uvu.edu/directory/message/?id=Ykhid0pBcWN5RjBjS2Jta3R5ci9TUT09', '801-863-7081', 'Mathematics', 'MATH 1050', '', '', '', 'new', null, null, null, '', '', false),
  ('instructor', 'Dr. Patrick Ling', 'Patrick.Ling@uvu.edu', 'https://www.uvu.edu/directory/message/?id=K3hnWXgyWW1TQ1JURStmbUpDM1QzQT09', '801-863-7081', 'Mathematics', 'MATH 1055', '', '', '', 'new', null, null, null, '', '', false),
  ('instructor', 'Dr. Xiaoyi Ji', 'Xiaoyi.Ji@uvu.edu', 'https://www.uvu.edu/directory/message/?id=eHEyZXVQUWhXbEt0RmhEakRnTlRnQT09', '801-863-7081', 'Mathematics', 'STAT 1045', '', '', '', 'new', null, null, null, '', '', false),
  ('instructor', 'Erik Heiny', 'Erik.Heiny@uvu.edu', 'https://www.uvu.edu/directory/message/?id=MURpKzRwcHlHazB0SmdPRU5Tdkd2UT09', '801-863-7081', 'Mathematics', 'STAT 2040', 'Posted syllabi: STAT 2040: 001. Confirm times and rooms.', '', '', 'new', null, null, null, '', '', false),
  ('instructor', 'Gilles Bokolo', '', 'https://www.uvu.edu/directory/message/?id=dFZNN2s2RDl1aDRZKzhzM0F5b1d1UT09', '801-863-7081', 'Mathematics', 'MATH 1050', 'Posted syllabi: MATH 1050: 004. Confirm times and rooms.', '', '', 'new', null, null, null, '', '', false),
  ('instructor', 'KC Lee', 'LEEKC@uvu.edu', 'https://www.uvu.edu/directory/message/?id=SG5oM2RPSDdJZkU2Y1RaUXJzZk50QT09', '801-863-7081', 'Mathematics', 'STAT 2040', '', '', '', 'new', null, null, null, '', '', false),
  ('instructor', 'Lorraine Adams', '', 'https://www.uvu.edu/directory/message/?id=dGFESGhOWk1TWG5VZFgrYTJsSkUrdz09', '801-863-7081', 'Mathematics', 'MATH 1050', 'Posted syllabi: MATH 1050: 005, 015. Confirm times and rooms.', '', '', 'new', null, null, null, '', '', false),
  ('instructor', 'Matthew Potter', 'MPotter@uvu.edu', 'https://www.uvu.edu/directory/message/?id=YUI0cXhHclpFYkk2QmlYeDJuYVFHUT09', '801-863-7081', 'Mathematics', 'MATH 1050, MATH 1090', '', '', '', 'new', null, null, null, '', '', false),
  ('instructor', 'Melissa Quinn', '', 'https://www.uvu.edu/directory/message/?id=TS9aSjVhV29lUzBMMnF2VmlHN09JUT09', '801-863-7081', 'Mathematics', 'MATH 1050', 'Posted syllabi: MATH 1050: X02-X51. X sections are likely online. Confirm.', '', '', 'new', null, null, null, '', '', false),
  ('instructor', 'Mohammad Islam', 'MIslam@uvu.edu', 'https://www.uvu.edu/directory/message/?id=NWpLQ3ViaWZRRW1RNUduc2ZOeWJyQT09', '801-863-7081', 'Mathematics', 'MATH 1050, STAT 2040', 'Posted syllabi: MATH 1050: 022; STAT 2040: 003, 004. Confirm times and rooms.', '', '', 'new', null, null, null, '', '', false),
  ('instructor', 'Polina Ushinsky', '', 'https://www.uvu.edu/directory/message/?id=TEkyOVVtcDVYREVQWUZrU0tXRCtodz09', '801-863-7081', 'Mathematics', 'MATH 1050', 'Posted syllabi: MATH 1050: 701, X08. X sections are likely online. Confirm.', '', '', 'new', null, null, null, '', '', false),
  ('instructor', 'Shayne Vargo', '', 'https://www.uvu.edu/directory/message/?id=VUJrQjYvS2ZtN01VRzRvZkcwY1dGQT09', '801-863-7081', 'Mathematics', 'MATH 1050', 'Posted syllabi: MATH 1050: 008. Confirm times and rooms.', '', '', 'new', null, null, null, '', '', false),
  ('instructor', 'Violeta Vasilevska', 'Violeta.Vasilevska@uvu.edu', 'https://www.uvu.edu/directory/message/?id=T0VNeFR1ZUVPMDE5TzQwclpPK2E4UT09', '801-863-7081', 'Mathematics', 'MATH 1050', 'Posted syllabi: MATH 1050: 011. Confirm times and rooms.', '', '', 'new', null, null, null, '', '', false),
  ('instructor', 'Wendy Burgun', '', 'https://www.uvu.edu/directory/message/?id=eGRtY29CQ1BqWU1JRXVjempHUDFldz09', '801-863-7081', 'Mathematics', 'MATH 1050', 'Posted syllabi: MATH 1050: 010. Confirm times and rooms.', '', '', 'new', null, null, null, '', '', false),
  ('instructor', 'Ya Li', 'LIYA@uvu.edu', 'https://www.uvu.edu/directory/message/?id=NHdtSWdJdGM4TnZ3dng3Y0hraTRFdz09', '801-863-7081', 'Mathematics', 'MATH 1050', '', '', '', 'new', null, null, null, '', '', false),
  ('instructor', 'Dr. Kristina Oldroyd', '', 'https://www.uvu.edu/directory/message/?id=WDNYSlU5VzM1cVJaUFVzcHIrQ2Q4QT09', '801-863-6211', 'Psychology', 'PSY 1010', '', '', '', 'new', null, null, null, '', '', false),
  ('instructor', 'Kenneth Dahl', 'Ken.Dahl@uvu.edu', 'https://www.uvu.edu/directory/message/?id=M2M4aHRyZUNFT2RLN2Y1ZitZanhOdz09', '', 'Bus Intelligence & Data Platform', 'IM 2010', 'Posted syllabi: IM 2010: 002. Confirm times and rooms.', '', '', 'approved', 'purcelljax@gmail.com', '2026-10-23', '2026-10-27', 'Online class, sent over announcement details', '', false),
  ('instructor', 'Joseph Hellewell', 'Joseph.Hellewell@uvu.edu', 'https://www.uvu.edu/directory/message/?id=VVRBQys2YkRGUWdCQTY2MUIzUHFXZz09', '', 'Finance and Business Services', 'MGMT 2400', 'Posted syllabi: MGMT 2400: X11. X sections are likely online. Confirm.', '', '', 'sent', 'purcelljax@gmail.com', '2026-10-23', '2026-10-27', '', '', false),
  ('instructor', 'Brent Clark', 'Brent.Clark@uvu.edu', 'https://www.uvu.edu/directory/message/?id=VVlQMGFCbFZKTVhCL3gxZ2U3TnF3UT09', '(801) 863-8182', 'Information Systems and Technology', 'FIN 1060', '', '', '', 'sent', 'purcelljax@gmail.com', '2026-10-23', null, '', '', false),
  ('instructor', 'Cynthia Krebs', 'Cynthia.Krebs@uvu.edu', 'https://www.uvu.edu/directory/message/?id=TjV2ZTRDZmRRakFDMEJtank4S1BTdz09', '801-863-8281', 'Information Systems and Technology', 'IM 2010', 'Posted syllabi: IM 2010: 005, X01, X02. X sections are likely online. Confirm.', '', '', 'scheduled', 'purcelljax@gmail.com', '2026-10-23', null, 'monday/wed 1-2:30. We can have the last 10-15 min of the class
Visit: Oct 28, 2:00pm- CS615, visitor: Sebastian', '', false),
  ('instructor', 'DeDe Smith', 'SMITHDO@uvu.edu', 'https://www.uvu.edu/directory/message/?id=TlRYR1FhaytPM29XSWNkVnRzNTJtQT09', '801-863-6875', 'Information Systems and Technology', 'IM 2010, IM 2600', 'Posted syllabi: IM 2010: X04; IM 2600: 001, 004, X02, X04. X sections are likely online. Confirm.', '', '', 'sent', 'purcelljax@gmail.com', '2026-10-23', null, '', '', false),
  ('instructor', 'Elise Ford', 'Elise.Ford@uvu.edu', 'https://www.uvu.edu/directory/message/?id=ZUlSSExFa1VZeEY3RnF3aHhpWFc5QT09', '(801) 863-8182', 'Information Systems and Technology', 'FIN 1060', '', '', '', 'sent', 'purcelljax@gmail.com', '2026-10-23', null, '', '', false),
  ('instructor', 'Jan Bentley', 'jan.bentley@uvu.edu', 'https://www.uvu.edu/directory/message/?id=R09nK09uekpmcEhsRDExVXpuUk1Pdz09', '801-863-6362', 'Information Systems and Technology', 'IM 2600', 'Posted syllabi: IM 2600: X01, X03, X06. X sections are likely online. Confirm.', '', '', 'follow_up', 'purcelljax@gmail.com', '2026-10-23', null, 'Sent online announcment, waiting to hear back if shell post it', '', false),
  ('instructor', 'Josie Reynaud', 'Josie.Reynaud@uvu.edu', 'https://www.uvu.edu/directory/message/?id=ZHJHeVJ5eU9VMnJscnhTY2l1UUxDUT09', '(801) 863-8182', 'Information Systems and Technology', 'IM 2010', 'Posted syllabi: IM 2010: 601. Confirm times and rooms.', '', '', 'approved', 'purcelljax@gmail.com', '2026-10-23', null, 'Online Class, will send announcement', '', false),
  ('instructor', 'Mariah Foerster', '10787596@uvu.edu', 'https://www.uvu.edu/directory/message/?id=NGg2NGc1cFlJVGVTMXJSbkxPTWhKZz09', '(801) 863-8182', 'Information Systems and Technology', 'IM 2600', 'Posted syllabi: IM 2600: 008, 010. Confirm times and rooms.', '', '', 'sent', 'purcelljax@gmail.com', null, null, '', '', false),
  ('instructor', 'Sharon Codner', '10007948@uvu.edu', 'https://www.uvu.edu/directory/message/?id=dGZZenVsYklZQk9aNklkWG1vUGxQQT09', '(801) 863-8182', 'Information Systems and Technology', 'IM 2010', 'Posted syllabi: IM 2010: X03. X sections are likely online. Confirm.', '', '', 'sent', 'purcelljax@gmail.com', null, null, '', '', false),
  ('instructor', 'Shauna Whittekiend', 'Shauna.Whittekiend@uvu.edu', 'https://www.uvu.edu/directory/message/?id=dThkaGE0VE91UlFOSCt6UzVSWjh3UT09', '(801) 863-8182', 'Information Systems and Technology', 'FIN 1060, IM 2600', '', '', '', 'sent', 'purcelljax@gmail.com', '2026-10-27', null, '', '', false),
  ('instructor', 'Travis Umpleby', 'TUmpleby@uvu.edu', 'https://www.uvu.edu/directory/message/?id=Nm5SSEh4b3Q5MUU4dlU3WU1hY3Y3QT09', '(801) 863-8182', 'Information Systems and Technology', 'IM 2010', 'Posted syllabi: IM 2010: 004. Confirm times and rooms.', '', '', 'scheduled', 'purcelljax@gmail.com', '2026-10-27', null, 'Visit: Oct 29, Online class- sent me the link. Need to figure out the time for it', '', false),
  ('instructor', 'Andrew Moleff', 'Andrew.Moleff@uvu.edu', 'https://www.uvu.edu/directory/message/?id=d05yUStCaFJONWlxNjVEOFVRNTA3UT09', '801-863-8121', 'Strategic Management and Operations', 'MGMT 2400', 'Online: MGMT 2400 X11, MGMT 2400 X12', '', '', 'new', 'landonbender17@gmail.com', null, null, 'Fall 2026: Sent, handled by Jax, reached out Oct 27.', '', true),
  ('instructor', 'Ash Rowland', 'Ash.Rowland@uvu.edu', 'https://www.uvu.edu/directory/message/?id=SmRLNHU3d20zeGZMM1k1UnBCQ2VaQT09', '801-863-8121', 'Strategic Management and Operations', 'MGMT 2340', 'Online: MGMT 2340 X10', '', '', 'new', '11038449@uvu.edu', null, null, 'Fall 2026: Sent, handled by Jax, reached out Oct 27.', '', false),
  ('instructor', 'Carolyn Hamilton', 'Carolyn.Hamilton@uvu.edu', 'https://www.uvu.edu/directory/message/?id=MWdGc1NSbG9tSWtlNGR3ZHJyMUJHZz09', '801-863-8801', 'Strategic Management and Operations', 'MGMT 2240, MGMT 2400', 'Online: MGMT 2240 X01, MGMT 2400 X01, MGMT 2400 X02', '', '', 'new', 'paula.gaona@uvu.edu', null, null, 'Fall 2026: Approved, handled by Jax, reached out Oct 27.
Waiting to hear back for the times and room numbers. Said we could take some time at the begining of any of her classes', '', false),
  ('instructor', 'David Benson', 'David.Benson@uvu.edu', 'https://www.uvu.edu/directory/message/?id=K1dyM2kvMXFlMkVtQnVMRzF1Q1U4Zz09', '801-863-5596', 'Strategic Management and Operations', 'MGMT 2400', '', '', '', 'approved', 'paula.gaona@uvu.edu', null, null, 'Spring 2027: said yes to officer visits (Paula is his TA).
Fall 2026: Sent, handled by Jax, reached out Oct 27.', '', false),
  ('instructor', 'David Jimenez', 'David.Jimenez@uvu.edu', 'https://www.uvu.edu/directory/message/?id=ajdmb1ZhSFZkQ1JaQTlBWW14Si9jQT09', '801-863-8121', 'Strategic Management and Operations', 'MGMT 2950R', 'Online: MGMT 2950R X01, MGMT 2950R X02', '', '', 'new', 'paula.gaona@uvu.edu', null, null, 'Fall 2026: Sent, handled by Jax, reached out Oct 27.', '', true),
  ('instructor', 'Emmanuel Amartey', 'Emmanuel.Amartey@uvu.edu', 'https://www.uvu.edu/directory/message/?id=TWgrSEcyVk1qbDF6VlJXdjNDMkErQT09', '801-863-8121', 'Strategic Management and Operations', 'MGMT 2340', 'Online: MGMT 2340 X08', '', '', 'new', '11038449@uvu.edu', null, null, 'Fall 2026: Scheduled, handled by Jax, reached out Oct 27.
Visit: Oct 29, section 3-kb 302@8:30am/section 7- cb406 1pm', '', false),
  ('instructor', 'Gregory Smith', 'Greg.Smith@uvu.edu', 'https://www.uvu.edu/directory/message/?id=Vk1QSEUvQnFhY2QrYWtnUS8rZFlxUT09', '801-863-5387', 'Strategic Management and Operations', 'MGMT 2400', 'Online: MGMT 2400 X13', '', '', 'new', 'landonbender17@gmail.com', null, null, 'Fall 2026: Sent, handled by Jax.', '', true),
  ('instructor', 'Jacque Westover', 'Jacque.Westover@uvu.edu', 'https://www.uvu.edu/directory/message/?id=K2xoMXlBZGduRFkvV0NLWFpqODNaUT09', '801-863-5593', 'Strategic Management and Operations', 'MGMT 2240, MGMT 2340', '', '', '', 'new', 'paula.gaona@uvu.edu', null, null, 'Fall 2026: Sent, handled by Jax.', '', false),
  ('instructor', 'Joseph Turley', 'Joseph.Turley@uvu.edu', 'https://www.uvu.edu/directory/message/?id=UWVmeHdLMnNvSEdmdlgvQWl5SUVEQT09', '801-863-8121', 'Strategic Management and Operations', 'MGMT 2340', 'Online: MGMT 2340 X09', '', '', 'new', '11038449@uvu.edu', null, null, 'Fall 2026: Approved, handled by Jax.
Waiting to hear back for the times and room numbers. Said we could take some time at the begining of any of her classes', '', false),
  ('instructor', 'Kaitlyn Sorensen', 'Kaitlyn.Sorensen@uvu.edu', 'https://www.uvu.edu/directory/message/?id=S05MU0F1NjREbjFJOXE3WkhQMi9vdz09', '801-863-8121', 'Strategic Management and Operations', 'ENTR 2500', '', '', '', 'sent', 'purcelljax@gmail.com', null, null, '', '', false),
  ('instructor', 'Lynn Adams', 'ADAMSLY@uvu.edu', 'https://www.uvu.edu/directory/message/?id=bkkwUlpjV0E3UDc0bzByS3V4Z1RFUT09', '801-863-6483', 'Strategic Management and Operations', 'MGMT 2240', 'Online: MGMT 2240 X02, MGMT 2240 X05, MGMT 2240 X06', '', '', 'new', 'landonbender17@gmail.com', null, null, 'Fall 2026: Follow-up needed, handled by Jax.
Said all classes are online, need to follow up and see if theyll post something for us', '', false),
  ('instructor', 'Mark Seastrand', 'MSeastrand@uvu.edu', 'https://www.uvu.edu/directory/message/?id=TmplaGxmcGRIV24vdCtkdS9HRFhTZz09', '801-863-7823', 'Strategic Management and Operations', 'ENTR 2930R', '', '', '', 'new', 'bostark23@gmail.com', null, null, 'Fall 2026: Sent, handled by Jax.', '', false),
  ('instructor', 'Mike Jay', '11105941@uvu.edu', 'https://www.uvu.edu/directory/message/?id=WHM5VVNyakxKd3p1WGZ0WmR1TEd4dz09', '801-863-3214', 'Strategic Management and Operations', 'MGMT 2400', 'Online: MGMT 2400 X09', '', '', 'new', 'landonbender17@gmail.com', null, null, 'Fall 2026: Approved, handled by Jax.
Need to make a video to post to his class', '', true),
  ('instructor', 'Moh El Saidi', 'Mohammed.El-Saidi@uvu.edu', 'https://www.uvu.edu/directory/message/?id=dTlja2lpWnFGYVdmcXNmZ1UwRkJtZz09', '801-863-5371', 'Strategic Management and Operations', 'MGMT 2340', 'Online: MGMT 2340 X01, MGMT 2340 X02, MGMT 2340 X03, MGMT 2340 X04', '', '', 'new', '11038449@uvu.edu', null, null, 'Fall 2026: Follow-up needed, handled by Jax.
Said all classes are online, need to follow up and see if theyll post something for us', '', true),
  ('instructor', 'Ray Davis', 'Ray.Davis@uvu.edu', 'https://www.uvu.edu/directory/message/?id=WnRQUENHSWJMa1ZFbndHd0J0NWFvZz09', '801-863-8121', 'Strategic Management and Operations', 'MGMT 2400', 'Posted syllabi: MGMT 2400: X07, X08. X sections are likely online. Confirm.', '', '', 'sent', 'purcelljax@gmail.com', null, null, '', '', false),
  ('instructor', 'Sam Lentz', 'Sam.Lentz@uvu.edu', 'https://www.uvu.edu/directory/message/?id=d2VxeFNQdGVyNXFYVnRMd245N3VpQT09', '801-863-8121', 'Strategic Management and Operations', 'MGMT 2400', 'Online: MGMT 2400 X08', '', '', 'new', 'landonbender17@gmail.com', null, null, 'Fall 2026: Presented, handled by Jax.
Online announcment', '', true),
  ('instructor', 'Vance Gough', 'vance.gough@uvu.edu', 'https://www.uvu.edu/directory/message/?id=TFJGcmdGTE5OR2EyaDJ2akJ6bUVHdz09', '801-863-8422', 'Strategic Management and Operations', 'ENTR 2500', '', '', '', 'presented', 'purcelljax@gmail.com', null, null, 'Online announcment', '', false),
  ('instructor', 'Yang Huo', 'HUOYA@uvu.edu', 'https://www.uvu.edu/directory/message/?id=blJJUHN4R2Q0MnhBZFNkYmRXcE9Udz09', '801-863-8121', 'Strategic Management and Operations', 'MGMT 2340, MGMT 2400', 'Online: MGMT 2340 X05, MGMT 2340 X06, MGMT 2340 X07, MGMT 2400 X03, MGMT 2400 X04', '', '', 'new', 'landonbender17@gmail.com', null, null, 'Fall 2026: Sent, handled by Jax.', '', true),
  ('instructor', 'Zach Wilde', 'Zachary.Wilde@uvu.edu', 'https://www.uvu.edu/directory/message/?id=M2pGa0xCMkRTdnA2WThxdnVoZ0tlQT09', '801-863-8121', 'Strategic Management and Operations', 'MGMT 2340', 'Online: MGMT 2340 X11', '', '', 'new', '11038449@uvu.edu', null, null, 'Fall 2026: Sent, handled by Jax.', '', false),
  ('instructor', 'Tom Macdonald', 'TMacdonald@uvu.edu', 'https://www.uvu.edu/directory/message/?id=Q0JxdjNObUdPVW11MXZyamk3ZGUyUT09', '801-863-5425', 'Woodbury School of Business', 'MGMT 2950R', '', '', '', 'new', 'paula.gaona@uvu.edu', null, null, 'Fall 2026: Sent, handled by Jax.', '', false),
  ('instructor', 'Ted Richards', 'ted.richards@uvu.edu', 'https://www.uvu.edu/directory/message/?id=OE14M1RoTWhQY1plTW1MNG5BT3U3QT09', '', 'Ctr Constitution Studies Operations', 'POLS 1000', 'Posted syllabi: POLS 1000: 004. Confirm times and rooms.', '', '', 'presented', '10980796@uvu.edu', '2026-10-26', null, '15-20 Students presented to
Visit: Oct 28, 12:00PM CB104, visitor: Sebastian', '', false),
  ('instructor', 'Verlan Lewis', 'vlewis@uvu.edu', 'https://www.uvu.edu/directory/message/?id=S3k2QUdYUUhsWEFqZU1tRXJ3Z1h2QT09', '', 'Ctr Constitution Studies Operations', 'POLS 1100', 'Posted syllabi: POLS 1100: 006. Confirm times and rooms.', '', '', 'presented', '10980796@uvu.edu', '2026-10-26', null, 'Visit: Nov 13, 12pm CB 412, visitor: Sebastian', '', false),
  ('instructor', 'Andrew Adams', 'Andrew.Adams@uvu.edu', 'https://www.uvu.edu/directory/message/?id=Yysrd1Y0cFp4enVzM2lGR0lqaGY1QT09', '801-863-8790', 'English', 'ENGL 2010', '008, 026, 030, 046', '', '', 'sent', '10980796@uvu.edu', '2026-11-11', null, '', '', false),
  ('instructor', 'Dr. Chitralekha Duttagupta', 'Chitralekha.Duttagupta@uvu.edu', 'https://www.uvu.edu/directory/message/?id=Zm5QbUZzTWlyUlNkb1NIdGJHcE5TQT09', '801-863-8790', 'English', 'ENGL 1005, ENGL 1010', '', '', '', 'sent', '10980796@uvu.edu', '2026-11-11', null, '', '', false),
  ('instructor', 'Dr. Tyler Chadwick', 'Tyler.Chadwick@uvu.edu', 'https://www.uvu.edu/directory/message/?id=VnRGY2E2R25IbWFudFdXTEltSGFndz09', '801-863-8790', 'English', 'ENGL 1010', '', '', '', 'sent', '10980796@uvu.edu', '2026-11-11', null, '', '', false),
  ('instructor', 'Heather Tolen', 'Heather.Tolen@uvu.edu', 'https://www.uvu.edu/directory/message/?id=NENvYno0Snk1bnBBbitLU3ZBQStVUT09', '801-863-8790', 'English', 'ENGL 1010', '', '', '', 'sent', '10980796@uvu.edu', '2026-11-11', null, '', '', false),
  ('instructor', 'Kirstin Bone', 'Kirstin.Bone@uvu.edu', 'https://www.uvu.edu/directory/message/?id=NkJ0K3A5dlY3V25LTmNxM3dDRnkzdz09', '801-863-8790', 'English', 'ENGL 1010', '', '', '', 'sent', '10980796@uvu.edu', '2026-11-11', null, '', '', false),
  ('instructor', 'Todd Goddard', 'Todd.Goddard@uvu.edu', 'https://www.uvu.edu/directory/message/?id=SFJyR3gyei9DKytZS01DNStYZkpsUT09', '801-863-8790', 'English', 'ENGL 1010', '', '', '', 'approved', '10980796@uvu.edu', '2026-10-26', null, 'Fall 2026 classes online/asynchronous. Professor open to future classroom visit. Requested Canvas announcement for current students', '', false),
  ('instructor', 'Dr. Kristin Youngbull', 'KYoungbull@uvu.edu', 'https://www.uvu.edu/directory/message/?id=ZW1XV3IrdHp0NFVDVjJXQ1B2Rmg2QT09', '801-863-8487', 'History', 'HIST 1700', '', '', '', 'approved', '10980796@uvu.edu', '2026-10-26', null, 'Agreed to share flyer', '', false),
  ('instructor', 'Emily Willis', 'EWillis@uvu.edu', 'https://www.uvu.edu/directory/message/?id=YVlEQk5uRlhza1hudk5BTHF1U3Z3dz09', '801-863-8487', 'History', 'POLS 1100', 'Posted syllabi: POLS 1100: 151-W51. Confirm times and rooms.', '', '', 'sent', '10980796@uvu.edu', '2026-11-11', null, '', '', false),
  ('instructor', 'Greg Jackson', 'GJackson@uvu.edu', 'https://www.uvu.edu/directory/message/?id=Q0w0eG00bzA2TlNyS3dVN1R2NFBNQT09', '801-863-5580', 'History', 'HIST 1700', '', '', '', 'scheduled', '10980796@uvu.edu', '2026-10-26', null, 'Paula & Braden
Visit: Nov 17, 8:30Am & 10:00Am CB 204', '', false),
  ('instructor', 'John Christensen', 'John.Christensen@uvu.edu', 'https://www.uvu.edu/directory/message/?id=V21sd3hsWjFPd2lqc1dnRVRSeFVmZz09', '801-863-8487', 'History', 'HIST 1700, HIST 1740', 'Posted syllabi: HIST 1700: 001, 014, 018, X17; HIST 1740: 002. X sections are likely online. Confirm.', '', '', 'sent', '10980796@uvu.edu', '2026-11-11', null, '', '', false),
  ('instructor', 'Kim Jackson', 'Kimberly.Jackson@uvu.edu', 'https://www.uvu.edu/directory/message/?id=MGU3YmxjTUNGR3p2ektjTVZjSzZDdz09', '801-863-8487', 'History', 'HIST 2710', 'Posted syllabi: HIST 2710: 002, 003. Confirm times and rooms.', '', '', 'sent', '10980796@uvu.edu', '2026-11-11', null, '', '', false),
  ('instructor', 'Lyn Bennett', 'LBennett@uvu.edu', 'https://www.uvu.edu/directory/message/?id=Vmk0MXhDNVZFNzF2WENxSElWOW9MQT09', '801-863-8487', 'History', 'HIST 1700, HIST 1700H, HIST 2700', 'Posted syllabi: HIST 2700: X01, X02. X sections are likely online. Confirm.', '', '', 'sent', '10980796@uvu.edu', '2026-11-11', null, 'Professor confirmed her classes are asynchronous/online, so no in-person visit is possible. Reply prepared November 12 requesting a Canvas announcement with WFA''s direct signup link. Awaiting response.', '', false),
  ('instructor', 'Scott Birrell', '10424094@uvu.edu', 'https://www.uvu.edu/directory/message/?id=M0hKSG9Rai9iSjVCOHViR29ieisxZz09', '801-863-8487', 'History', 'HIST 1700', 'Posted syllabi: HIST 1700: 003, 006. Confirm times and rooms.', '', '', 'sent', '10980796@uvu.edu', '2026-11-11', null, '', '', false),
  ('instructor', 'Sean Corrigan', 'Sean.Corrigan@uvu.edu', 'https://www.uvu.edu/directory/message/?id=QWI0Q1hMV3MrY1BKSHVXRGh3VzBOUT09', '801-863-8487', 'History', 'HIST 1740', 'Posted syllabi: HIST 1740: 001. Confirm times and rooms.', '', '', 'sent', '10980796@uvu.edu', '2026-11-11', null, '', '', false),
  ('instructor', 'David Connelly', 'DConnelly@uvu.edu', 'https://www.uvu.edu/directory/message/?id=Wm9jK2Y4bXIwSEFCZXV6Q2lER2U4Zz09', '801-863-6832', 'History/Political Science', 'POLS 1100', '', '', '', 'presented', '10980796@uvu.edu', '2026-10-26', null, '30ish Students presented to
Visit: Oct 28, 1:00Pm Pope Science 202, visitor: Sebastian', '', false),
  ('instructor', 'Jamie Nelson', '10561823@uvu.edu', 'https://www.uvu.edu/directory/message/?id=OFNLK0w3VFNKRERyNUVZOWIzVFB6UT09', '801-863-8487', 'History/Political Science', 'POLS 1100', 'Posted syllabi: POLS 1100: 004-602. Confirm times and rooms.', '', '', 'sent', '10980796@uvu.edu', '2026-11-11', null, '', '', false),
  ('instructor', 'Michael Goode', 'MGoode@uvu.edu', 'https://www.uvu.edu/directory/message/?id=aC9ZQzJPRTdTazIxR0o3ekYxYndadz09', '801-863-6358', 'History/Political Science', 'HIST 2700', 'Posted syllabi: HIST 2700: 001, 002. Confirm times and rooms.', '', '', 'sent', '10980796@uvu.edu', '2026-11-11', null, '', '', false),
  ('instructor', 'Rick Griffin', 'RGriffin@uvu.edu', 'https://www.uvu.edu/directory/message/?id=d0hOUVFpWFhEdTVBeCtCejViR0t0QT09', '801-863-8370', 'History/Political Science', 'POLS 1000', '', '', '', 'sent', '10980796@uvu.edu', '2026-11-11', null, '', '', false),
  ('instructor', 'Chris Weigel', 'weigelch@uvu.edu', 'https://www.uvu.edu/directory/message/?id=MmlDbVN5R2JiMk8xNmJTUVZyc1lyUT09', '801-863-8352', 'Philosophy & Humanities', 'PHIL 2050', '', '', '', 'declined', '10980796@uvu.edu', '2026-11-11', null, 'Professor Weigel responded November 12 confirming he does not teach the PHIL 2050 class referenced in the outreach. Instructor/course assignment needs correction. No further follow-up required.', '', false),
  ('instructor', 'Dr. Ryan Harte', 'RHarte@uvu.edu', 'https://www.uvu.edu/directory/message/?id=V3EybUEvdWVpQkZwWE1rOEZxbXVuUT09', '801-863-8352', 'Philosophy & Humanities', 'PHIL 1620', '', '', '', 'sent', '10980796@uvu.edu', '2026-11-11', null, '', '', false),
  ('instructor', 'Eric Stencil', 'Eric.Stencil@uvu.edu', 'https://www.uvu.edu/directory/message/?id=RzBYcG1jNkhpWUo0c0Q2N2RIMEl2QT09', '801-863-5489', 'Philosophy & Humanities', 'PHIL 2050G', '', '', '', 'sent', '10980796@uvu.edu', '2026-11-11', null, 'Professor responded November 12 confirming PHIL 2050G is fully online. No in-person presentation possible. Reply prepared requesting a Canvas announcement with WFA''s direct signup link. Awaiting response.', '', false),
  ('instructor', 'Iaan Reynolds', 'Iaan.Reynolds@uvu.edu', 'https://www.uvu.edu/directory/message/?id=SjZiZGRJUzVNRHY0d3cyZkVFdGo4dz09', '801-863-8352', 'Philosophy & Humanities', 'PHIL 1000', '', '', '', 'sent', '10980796@uvu.edu', '2026-11-11', null, '', '', false),
  ('instructor', 'Jeff Nielsen', 'NIELSJEF@uvu.edu', 'https://www.uvu.edu/directory/message/?id=NFpGZ0c0cktPZ0srcjRBcHE2SHM1Zz09', '801-863-8038', 'Philosophy & Humanities', 'PHIL 2050G', '', '', '', 'sent', '10980796@uvu.edu', '2026-11-11', null, '', '', false),
  ('instructor', 'Jorgen Hansen', 'Jorgen.Hansen@uvu.edu', 'https://www.uvu.edu/directory/message/?id=SnBHTUpPVmxpcFR4QVFCYnh3OGRsUT09', '801-863-5673', 'Philosophy & Humanities', 'PHIL 2050G', '', '', '', 'sent', '10980796@uvu.edu', '2026-11-11', null, '', '', false),
  ('instructor', 'Professor Karen Mizell', 'Karen.Mizell@uvu.edu', 'https://www.uvu.edu/directory/message/?id=dDRGbzk3Zm85OElTS1hNRzFGelA1QT09', '801-863-8352', 'Philosophy & Humanities', 'PHIL 1000', '', '', '', 'follow_up', '10980796@uvu.edu', '2026-10-26', null, 'Agreed to Canvas announcement; potential Ethics Minor collaboration.', '', false),
  ('instructor', 'Baktybek Abdrisaev', 'ABDRISBA@uvu.edu', 'https://www.uvu.edu/directory/message/?id=NHBnUWN3NWMyWEtKU0JDSDJUVUIwQT09', '801-863-8351', 'Political Science', 'POLS 1000', '', '', '', 'approved', '10980796@uvu.edu', '2026-11-11', null, 'Professor confirmed POLS 1000 is online and agreed to share WFA''s website through a Canvas announcement on Monday, November 16. Offered to copy Sebastian on the announcement. Direct signup link provided. Awaiting confirmation of posting.', '', false),
  ('instructor', 'Candice Pierucci', 'Candice.Pierucci@uvu.edu', 'https://www.uvu.edu/directory/message/?id=eWRlZFJsdzZ5TlZROVNybFZSTDQ0QT09', '801-863-8487', 'Political Science', 'POLS 1100', 'Posted syllabi: POLS 1100: 011. Confirm times and rooms.', '', '', 'sent', '10980796@uvu.edu', '2026-11-11', null, '', '', false),
  ('instructor', 'Dusty Jansen', 'DJansen@uvu.edu', 'https://www.uvu.edu/directory/message/?id=YlNFNmRsUXhUSnFJeEl5bVpoeHJ5dz09', '801-863-5662', 'Political Science', 'POLS 1000', '', '', '', 'sent', '10980796@uvu.edu', '2026-11-11', null, '', '', false),
  ('instructor', 'Richard Cho', 'richard.cho@uvu.edu', 'https://www.uvu.edu/directory/message/?id=LzdwT3Rqb2oyYlNYNTNkNlVwYlVBQT09', '801-863-5663', 'Political Science', 'POLS 1100', 'Posted syllabi: POLS 1100: 002, 601. Confirm times and rooms.', '', '', 'sent', '10980796@uvu.edu', '2026-11-11', null, '', '', false),
  ('instructor', 'Savannah Johnston', 'sjohnston@uvu.edu', 'https://www.uvu.edu/directory/message/?id=ZE9VYW1WaHkvQjJ2MG1CRzB2cUxLQT09', '801-863-4521', 'Political Science', 'POLS 1000', '', '', '', 'scheduled', '10980796@uvu.edu', '2026-10-26', null, 'Need visitor
Visit: Nov 3, 2:30PM CB 104, visitor: Jax - confirm availability', '', false),
  ('instructor', 'Steven Sylvester', 'SSylvester@uvu.edu', 'https://www.uvu.edu/directory/message/?id=dGsvTmc4MzBBWUhtY2ZYTVlMbURDZz09', '801-863-5769', 'Political Science', 'POLS 1100', 'Posted syllabi: POLS 1100: 151-W51, X01-X51. X sections are likely online. Confirm.', '', '', 'approved', '10980796@uvu.edu', '2026-10-26', null, 'POLS 1100 online only. Professor agreed to share WFA information through Canvas. Flyer, website, and ready-to-post announcement prepared for distribution.', '', false),
  ('instructor', 'Byron Stepherson', '11147581@uvu.edu', '', '', 'English', 'ENGL 1010', 'X13', '', '', 'approved', '10980796@uvu.edu', '2026-10-26', null, 'Agreed to Canvas announcement; flyer to be sent.', '', false),
  ('instructor', 'Christal Campa', 'CCampa@uvu.edu', '', '', 'English', 'ENGL 1010, ENGL 2010', '1010: X16-X26; 2010: X16, X26', '', '', 'sent', '10980796@uvu.edu', '2026-11-11', null, '', '', false),
  ('instructor', 'Zachary Largey', 'LARGEZAC@uvu.edu', '', '', 'English', 'ENGL 2010', '001-031', '', '', 'approved', '10980796@uvu.edu', '2026-10-26', null, 'Professor approved WFA classroom visit and prefers the week of Nov. 2–6. Requested class meeting days, times, and room location to coordinate presentation.', '', false),
  ('instructor', 'Terrianne Webster', 'Terrianne.Webster@uvu.edu', '', '', 'English', 'ENGL 2010', '002, 012', '', '', 'sent', '10980796@uvu.edu', '2026-11-11', null, '', '', false),
  ('instructor', 'David Fairchild', 'DFairchild@uvu.edu', '', '', 'English', 'ENGL 2010', '003, 009, 044', '', '', 'approved', '10980796@uvu.edu', '2026-11-11', null, 'Professor Fairchild declined an in-person classroom visit but offered to share WFA''s website link with students. Thank-you reply prepared November 11 with direct signup link. Awaiting confirmation that the link has been shared.', '', false),
  ('instructor', 'Eileen Wyckhuyse', 'EWyckhuyse@uvu.edu', '', '', 'English', 'ENGL 2010', '004, 014, 036', '', '', 'presented', '10980796@uvu.edu', '2026-10-26', null, 'Braden Will do the 10AM, Jax Will do  8:00Am & 8:30Am
Visit: Nov 3, 8:10Am & 8:30Am CB202 & 10:00Am LA 233, visitor: Jax - confirm availability', '', false),
  ('instructor', 'Sally Johnson', 'Sally.Johnson@uvu.edu', '', '', 'English', 'ENGL 2010', '005', '', '', 'sent', '10980796@uvu.edu', '2026-11-11', null, '', '', false),
  ('instructor', 'Justin Duckwitz', 'Justin.Duckwitz@uvu.edu', '', '', 'English', 'ENGL 2010', '006', '', '', 'presented', '10980796@uvu.edu', '2026-10-26', null, '20 ish Students presented to
Visit: Oct 29, 8AM WB107, visitor: Sebastian', '', false),
  ('instructor', 'Rick Fish', 'FISHRI@uvu.edu', '', '', 'English', 'ENGL 2010', '010, 049', '', '', 'sent', '10980796@uvu.edu', '2026-11-11', null, '', '', false),
  ('instructor', 'Mariah Nix', 'Mariah.Nix@uvu.edu', '', '', 'English', 'ENGL 2010', '011, X14, 027', '', '', 'presented', '10980796@uvu.edu', '2026-11-11', null, 'Professor offered ENGL 2010 classroom visits on November 13 or 16 at 8:40 AM (GT 621) or 9:40 AM (KB 462). Canvas announcement also offered if scheduling is not possible. Awaiting WFA officer availability and confirmation.
Visit: Nov 16, 8:40 AM (GT 621) or 9:40 AM (KB 462), visitor: Sebastian', '', false),
  ('instructor', 'Chris Nuttall', 'Chris.Nuttall@uvu.edu', '', '', 'English', 'ENGL 2010', '015, 042', '', '', 'sent', '10980796@uvu.edu', '2026-11-11', null, '', '', false),
  ('instructor', 'Angie Carter', 'CARTERAN@uvu.edu', '', '', 'English', 'ENGL 2010', '016-037, 017-038', '', '', 'follow_up', '10980796@uvu.edu', '2026-10-26', null, 'In-person visit declined due to limited instructional time in hybrid classes. Professor offered to check with department chair about permission to share a WFA announcement.', '', false),
  ('instructor', 'Cozi Hendrickson', 'CoziH@uvu.edu', '', '', 'English', 'ENGL 2010', '018, 076', '', '', 'presented', '10980796@uvu.edu', '2026-10-26', null, 'Bryson @ 8:30Am & Seb&Bryson @ 1Pm
Visit: Nov 5, 8:30Am Woodbury 121 & 1Pm CS 411, visitor: Sebastian', '', false),
  ('instructor', 'Jerry Petersen', 'JerryP@uvu.edu', '', '', 'English', 'ENGL 2010', '019, 087', '', '', 'sent', '10980796@uvu.edu', '2026-11-11', null, '', '', false),
  ('instructor', 'Tamara Pace Thomson', 'TamaraT@uvu.edu', '', '', 'English', 'ENGL 2010', '022, 028, 043, 058', '', '', 'sent', '10980796@uvu.edu', '2026-11-11', null, '', '', false),
  ('instructor', 'Susanne Cammack', '', 'Not Found', '', 'English', 'ENGL 2010', '024, 029', '', '', 'new', null, null, null, 'Not found in the Outlook directory.', '', false),
  ('instructor', 'Catherine Lui', 'CatherineL@uvu.edu', '', '', 'English', 'ENGL 2010', '025, 048, 060, X13', '', '', 'declined', '10980796@uvu.edu', '2026-10-26', null, 'Professor declined classroom visit due to timing. Thanked her for responding and left the door open for future collaboration.', '', false),
  ('instructor', 'Dana Comi', 'DComi@uvu.edu', '', '', 'English', 'ENGL 2010', '032', '', '', 'sent', '10980796@uvu.edu', '2026-11-11', null, '', '', false),
  ('instructor', 'Tim Duffy', 'Timothy.Duffy@uvu.edu', '', '', 'English', 'ENGL 2010', '033, 047', '', '', 'sent', '10980796@uvu.edu', '2026-11-11', null, '', '', false),
  ('instructor', 'Fish Burton', 'FishB@uvu.edu', '', '', 'English', 'ENGL 2010', '039, 039-093, 053, 084, 093', '', '', 'sent', '10980796@uvu.edu', '2026-11-11', null, '', '', false),
  ('instructor', 'Thomas Sorensen', 'Thomas.Sorensen@uvu.edu', '', '', 'English', 'ENGL 2010', '040, 054', '', '', 'sent', '10980796@uvu.edu', '2026-11-11', null, '', '', false),
  ('instructor', 'Mindee Dorske', 'Mindee.Dorske@uvu.edu', '', '', 'English', 'ENGL 2010', '051', '', '', 'sent', '10980796@uvu.edu', '2026-11-11', null, '', '', false),
  ('instructor', 'John Goshert', 'GOSHERJO@uvu.edu', '', '', 'English', 'ENGL 2010', '052, 035', '', '', 'sent', '10980796@uvu.edu', '2026-11-11', null, '', '', false),
  ('instructor', 'Terry Turner', 'Terry.Turner@uvu.edu', '', '', 'English', 'ENGL 2010', '056', '', '', 'sent', '10980796@uvu.edu', '2026-11-11', null, '', '', false),
  ('instructor', 'Marie Knowlton-Davis', 'MKnowlton-Davis@uvu.edu', '', '', 'English', 'ENGL 2010', '057', '', '', 'sent', '10980796@uvu.edu', '2026-11-11', null, '', '', false),
  ('instructor', 'Nathan Gale', 'NGale@uvu.edu', '', '', 'English', 'ENGL 2010', '061, X01, X02', '', '', 'sent', '10980796@uvu.edu', '2026-11-11', null, '', '', false),
  ('instructor', 'Heidi Sadler', 'Heidi.Sadler@uvu.edu', '', '', 'English', 'ENGL 2010', '064, 078, 090, X09', '', '', 'scheduled', '10980796@uvu.edu', '2026-10-26', null, 'Seb & Paula
Visit: Nov 18, 1;30, 2:30 & 4 CB207', '', false),
  ('instructor', 'Daniel Roberts', 'ROBERTDA@uvu.edu', '', '', 'English', 'ENGL 2010', '066, 080', '', '', 'sent', '10980796@uvu.edu', '2026-11-11', null, '', '', false),
  ('instructor', 'Michael Henriksen', 'Michael.Henriksen@uvu.edu', '', '', 'English', 'ENGL 2010', '068', '', '', 'scheduled', '10980796@uvu.edu', '2026-10-26', null, 'Visit: Nov 16, 1:00Pm Gunther 518, visitor: Braden', '', false),
  ('instructor', 'Casey Allen', 'ALLENCA@uvu.edu', '', '', 'English', 'ENGL 2010', '071', '', '', 'sent', '10980796@uvu.edu', '2026-11-11', null, '', '', false),
  ('instructor', 'Justin Reed', 'REEDJM@uvu.edu', '', '', 'English', 'ENGL 2010', '072', '', '', 'presented', '10980796@uvu.edu', '2026-10-26', null, 'WFA classroom presentation scheduled for Tuesday, Nov. 3 at 1:00 PM in LA 233.
Visit: Nov 3, 1:00Pm LA233, visitor: Sebastian', '', false),
  ('instructor', 'Matthew Bishop', 'Matthew.Bishop@uvu.edu', '', '', 'English', 'ENGL 2010', '079, 079-602, 091, 602', '', '', 'sent', '10980796@uvu.edu', '2026-11-11', null, '', '', false),
  ('instructor', 'Ruen-chuan Ma', 'RMa@uvu.edu', '', '', 'English', 'ENGL 2010', '085, 094', '', '', 'declined', '10980796@uvu.edu', '2026-11-11', null, '', '', false),
  ('instructor', 'Heather Jorgensen', 'Heather.Jorgensen@uvu.edu', '', '', 'English', 'ENGL 2010', '603', '', '', 'sent', '10980796@uvu.edu', '2026-11-11', null, '', '', false),
  ('instructor', 'Luci Sullivan', 'Luci.Sullivan@uvu.edu', '', '', 'English', 'ENGL 2010', '605', '', '', 'sent', '10980796@uvu.edu', '2026-11-11', null, '', '', false),
  ('instructor', 'Nicholas Bredie', 'NBredie@uvu.edu', '', '', 'English', 'ENGL 2010', 'X03, X04', '', '', 'follow_up', '10980796@uvu.edu', '2026-11-11', null, 'Professor confirmed ENGL 2010 sections X03 and X04 meet online. No in-person visit possible. Reply prepared November 11 requesting permission to share WFA''s direct signup link through Canvas. Awaiting confirmation.', '', false),
  ('instructor', 'Morgan Rose-Marie', 'MorganR@uvu.edu', '', '', 'English', 'ENGL 2010', 'X05, X06', '', '', 'sent', '10980796@uvu.edu', '2026-11-11', null, '', '', false),
  ('instructor', 'Stephen Fullmer', '', 'Not Found', '', 'English', 'ENGL 2010', 'X07', '', '', 'new', null, null, null, 'Not found in the Outlook directory.', '', false),
  ('instructor', 'Alyssa Alexander', 'Alyssa.Alexander@uvu.edu', '', '', 'English', 'ENGL 2010', 'X10, X23', '', '', 'sent', '10980796@uvu.edu', '2026-11-11', null, '', '', false),
  ('instructor', 'Grant Bangerter', 'BANGERGR@uvu.edu', '', '', 'English', 'ENGL 2010', 'X11, X12, X29', '', '', 'sent', '10980796@uvu.edu', '2026-11-11', null, '', '', false),
  ('instructor', 'Lorena Lesue', 'LLesue@uvu.edu', '', '', 'English', 'ENGL 2010', 'X15-X32', '', '', 'sent', '10980796@uvu.edu', '2026-11-11', null, '', '', false),
  ('instructor', 'Kade Parry', 'Kade.Parry@uvu.edu', '', '', 'English', 'ENGL 2010', 'X17, X18, X33', '', '', 'approved', '10980796@uvu.edu', '2026-10-26', null, 'ENGL classes are online. Professor agreed to share WFA flyer with students through an online course announcement.', '', false),
  ('instructor', 'Marjorie Ralph', 'Marjorie.Ralph@uvu.edu', '', '', 'English', 'ENGL 2010', 'X19, X20', '', '', 'sent', '10980796@uvu.edu', '2026-11-11', null, '', '', false),
  ('instructor', 'Amy Roper', 'Amy.Roper@uvu.edu', '', '', 'English', 'ENGL 2010', 'X21, X22, X35', '', '', 'sent', '10980796@uvu.edu', '2026-11-11', null, '', '', false),
  ('instructor', 'Elizabeth Hokanson', 'Elizabeth.Hokanson@uvu.edu', '', '', 'English', 'ENGL 2010', 'X24, X25, X31', '', '', 'sent', '10980796@uvu.edu', '2026-11-11', null, '', '', false),
  ('instructor', 'Kenechi Uzor', 'KenechiU@uvu.edu', '', '', 'English', 'ENGL 2010', 'X26, X26-X28, X27, X28', '', '', 'sent', '10980796@uvu.edu', '2026-11-11', null, '', '', false),
  ('instructor', 'Christopher Bigelow', '', 'Not Found', '', 'English', 'ENGL 2010', 'X30', '', '', 'new', null, null, null, 'Not found in the Outlook directory.', '', false),
  ('instructor', 'Zion Valencic', 'Zion.Valencic@uvu.edu', '', '', 'English', 'ENGL 2010', 'X34', '', '', 'follow_up', '10980796@uvu.edu', '2026-10-26', null, 'ENGL 2010 is online only. No in-person visit possible. Requested permission to share WFA flyer and website through Canvas; awaiting response.', '', false),
  ('instructor', 'Nicci McNeff', '', 'Not Found', '', 'English', 'ENGL 2010', 'X34', '', '', 'new', null, null, null, 'Not found in the Outlook directory.', '', false),
  ('instructor', 'Amanda Cherrington', 'Amanda.Cherrington@uvu.edu', '', '', 'English', 'ENGL 2010', 'X51', '', '', 'sent', '10980796@uvu.edu', '2026-11-11', null, '', '', false),
  ('instructor', 'Benjamin Cummings', 'benjamin.cummings@uvu.edu', 'https://www.uvu.edu/directory/message/?id=WXZYUDZONzdoZmJ1QlErcHM2ZTNWQT09', '(801) 863-8807', 'Finance and Economics', 'FIN 3100', 'Online: FIN 3100 X02', '', '', 'new', 'paula.gaona@uvu.edu', null, null, '', 'https://www.uvu.edu/directory/employee/?id=WXZYUDZONzdoZmJ1QlErcHM2ZTNWQT09', true),
  ('instructor', 'Jennifer Adams', '', 'https://www.uvu.edu/directory/message/?id=RjU5U0VWMXZHZ2pGai9WMEZrOWRqZz09', '(801) 863-8807', 'Finance and Economics', 'ECON 2010', 'Online: ECON 2010 X08, ECON 2010 X09', '', '', 'new', '11038449@uvu.edu', null, null, '', 'https://www.uvu.edu/directory/employee/?id=RjU5U0VWMXZHZ2pGai9WMEZrOWRqZz09', true),
  ('instructor', 'Dr. Allan Wong', 'kalun.wong@uvu.edu', 'https://www.uvu.edu/directory/message/?id=RURQN1dwSjBxdFNhODJxaDZuNytDdz09', '(801)8636570', 'Mathematical and Quantitative Reasoning', 'MAT 1030 (Summer 2026); MAT 1030 (Summer 2025); MAT 1035 (Summer 2025); MAT 1030 (Spring 2025)', '', '', '', 'new', null, null, null, '', 'https://www.uvu.edu/directory/employee/?id=RURQN1dwSjBxdFNhODJxaDZuNytDdz09', false),
  ('instructor', 'Dr. Scott Lewis', 'LEWISSC@uvu.edu', 'https://www.uvu.edu/directory/message/?id=R3hTLzV1dUlFZ0x0SVpJQjh2RGMydz09', '801-863-7081', 'Mathematics', 'MATH 1050 (Summer 2026)', '', '', '', 'new', null, null, null, '', 'https://www.uvu.edu/directory/employee/?id=R3hTLzV1dUlFZ0x0SVpJQjh2RGMydz09', false),
  ('instructor', 'Dr. Shannon Mussett', 'shannon.mussett@uvu.edu', 'https://www.uvu.edu/directory/message/?id=RzZ1L2JVV3Qyc0lCWjdaYStYcStIdz09', '801-863-8352', 'Philosophy & Humanities', 'PHIL 2050G (Summer 2026)', '', '', '', 'new', null, null, null, '', 'https://www.uvu.edu/directory/employee/?id=RzZ1L2JVV3Qyc0lCWjdaYStYcStIdz09', false),
  ('instructor', 'Evelyn Porter', 'PORTEREV@uvu.edu', 'https://www.uvu.edu/directory/message/?id=a3owQ0l2VGRqK2EwN0Y2QWhDdjRlUT09', '(801)8636570', 'Mathematical and Quantitative Reasoning', 'MAT 1030 (Spring 2026)', '', '', '', 'new', null, null, null, '', 'https://www.uvu.edu/directory/employee/?id=a3owQ0l2VGRqK2EwN0Y2QWhDdjRlUT09', false),
  ('instructor', 'Jessica Smith', 'jessica.smith@uvu.edu', 'https://www.uvu.edu/directory/message/?id=Nm4xaGJIQVl4VGVPYURHY2Q3Rkx5UT09', '801-863-7081', 'Mathematics', 'MATH 1050 (Spring 2026)', '', '', '', 'new', null, null, null, '', 'https://www.uvu.edu/directory/employee/?id=Nm4xaGJIQVl4VGVPYURHY2Q3Rkx5UT09', false),
  ('instructor', 'Juliann Fritz', '', 'https://www.uvu.edu/directory/message/?id=eEZlQmZzTjczNXVYUE5raC8rUFlKUT09', '801-863-8452', 'Communication', 'COMM 1020 (Fall 2025); COMM 1500 (Summer 2025)', '', '', '', 'new', null, null, null, '', 'https://www.uvu.edu/directory/employee/?id=eEZlQmZzTjczNXVYUE5raC8rUFlKUT09', false),
  ('instructor', 'Machiel Van Frankenhuijsen', 'VANFRAMA@uvu.edu', 'https://www.uvu.edu/directory/message/?id=K09udWpOQ00vRmQ3dkkyOVlWQVEyZz09', '801-863-7081', 'Mathematics', 'MATH 1050 (Spring 2026)', '', '', '', 'new', null, null, null, '', 'https://www.uvu.edu/directory/employee/?id=K09udWpOQ00vRmQ3dkkyOVlWQVEyZz09', false),
  ('instructor', 'Mr. Max Aeschbacher', 'MaxA@uvu.edu', 'https://www.uvu.edu/directory/message/?id=WXZxRGpibFRuT1hNNjM1bjlVT1N6UT09', '(801)8636570', 'Mathematical and Quantitative Reasoning', 'MAT 1035 (Spring 2025)', '', '', '', 'new', null, null, null, '', 'https://www.uvu.edu/directory/employee/?id=WXZxRGpibFRuT1hNNjM1bjlVT1N6UT09', false),
  ('instructor', 'Professor Leo Chang', 'KChang@uvu.edu', 'https://www.uvu.edu/directory/message/?id=YlJSV2JwcUd6WHk0K2hHbU1mMWJtZz09', '(801)8636570', 'Mathematical and Quantitative Reasoning', 'MAT 1030 (Fall 2025); MAT 1035 (Fall 2025); MAT 1030 (Spring 2025); MAT 1035 (Spring 2025)', '', '', '', 'new', null, null, null, '', 'https://www.uvu.edu/directory/employee/?id=YlJSV2JwcUd6WHk0K2hHbU1mMWJtZz09', false),
  ('instructor', 'Susan Hoelzer', 'SHoelzer@uvu.edu', 'https://www.uvu.edu/directory/message/?id=Zi9tUnkvUEtOaG1ZN2l2TklsZzlVQT09', '(801)8636570', 'Mathematical and Quantitative Reasoning', 'MAT 1030 (Spring 2026); MAT 1035 (Spring 2026); MATH 1050 (Fall 2025); STAT 1040 (Fall 2025)', '', '', '', 'new', null, null, null, '', 'https://www.uvu.edu/directory/employee/?id=Zi9tUnkvUEtOaG1ZN2l2TklsZzlVQT09', false),
  ('instructor', 'Amanda Lavelle', '', 'https://www.uvu.edu/directory/message/?id=VjFZUVkxRXNoVTY4MVMzU2tTanlGdz09', '801-863-8511', 'Biology', 'BIOL 1610 (Spring 2026); BIOL 1610 (Fall 2025); BIOL 1610 (Spring 2025)', '', '', '', 'new', null, null, null, '', 'https://www.uvu.edu/directory/employee/?id=VjFZUVkxRXNoVTY4MVMzU2tTanlGdz09', false),
  ('channel', 'Woodbury first-year advisors', 'firstyear@uvu.edu', '', '', '', '', '', 'Business students with fewer than 30 credits', 'Mention WFA in advising emails or first-year newsletters', 'approved', '10980796@uvu.edu', null, null, 'Agreed to share WFA information', 'https://www.uvu.edu/woodbury/advising/advisors.html', false),
  ('channel', 'Woodbury Academic Advising', 'wb_advisors@uvu.edu', '', '', '', '', '', 'All declared and pre-business students', 'Share the signup QR code at advising and in mass emails', 'sent', '10980796@uvu.edu', null, null, 'Initial outreach sent Oct. 22; requested QR code distribution through advising and mass emails', 'https://www.uvu.edu/woodbury/advising/', false),
  ('channel', 'Money Success Center (Ryan Law, Director)', 'mmrc@uvu.edu', '', '801-863-5388', '', '', '', 'Students using financial coaching. Ryan Law also teaches FIN 2210', 'Co-host a personal finance night or post a flyer in KB 108', 'sent', '10980796@uvu.edu', null, null, 'Emailed Oct. 22; proposed joint personal finance event and requested permission to display WFA flyer in KB 108', 'https://www.uvu.edu/woodbury/money-success-center/about.html', false),
  ('channel', 'First-Year Experience', 'firstyearexperience@uvu.edu', '', '801-863-5491', '', '', '', 'All new UVU students', 'Ask about orientation tables and first-year event calendars', 'sent', '10980796@uvu.edu', null, null, 'Emailed Oct. 22; requested first-year event calendar, orientation participation, and tabling opportunities', 'https://www.uvu.edu/firstyear/', false),
  ('channel', 'New Student Orientation', 'orientation@uvu.edu', '', '801-863-5491', '', '', '', 'Incoming students before spring semester', 'Ask for a club fair slot at spring orientation', 'sent', '10980796@uvu.edu', null, null, 'Emailed Oct. 22; requested WFA promotion through first-year advising emails and newsletters', 'https://www.uvu.edu/firstyear/contact-us.html', false),
  ('channel', 'Chad Ostler, First Year Advisor', '', '', '', '', '', '', 'First-year advisees. He also teaches HIST 2710 sections 001 and X01', 'One contact covers a class visit and advisee outreach', 'sent', '10980796@uvu.edu', null, null, 'Messaged Oct. 22; requested first-year advisee outreach and 2–3 minute classroom visits for HIST 2710 sections 001 and X01', 'https://www.uvu.edu/directory/employee/?id=MDJ5aTdrNFZsVThXMHhEVUtucjZaUT09', false),
  ('channel', 'UVU Accounting Society advisors (Marty Van Wagoner, Noah Myers)', 'martyv@uvu.edu; Noah.Myers@uvu.edu', '', '', '', '', '', 'Accounting students, many in ACC 2110 and 2120', 'Joint event or cross-promotion with a sister club', 'sent', '10980796@uvu.edu', null, null, 'Professor Van Wagoner has previously advised WFA on organizational planning and finances. Coordinated with Paula Gaona, who identified Accounting Society event cross-promotion as a potential near-term opportunity. Joint networking events may be explored later. Paula is handling outreach to David Waite regarding introductory accounting classes.', 'https://www.uvu.edu/woodbury/accounting/uvu-accounting-society/index.html', false),
  ('channel', 'Hasmik Sargsian, Career & Internship Center', '', '', '', '', '', '', 'Students looking for internships. She teaches MGMT 2400 section X02', 'Ask for internship-prep event cross-promotion', 'approved', '10980796@uvu.edu', null, null, 'Messaged Oct. 22; requested internship event cross-promotion and MGMT 2400 classroom visit', 'https://www.uvu.edu/directory/employee/?id=bUh4cXViZ2o4WWNLYVpXdnc2NGNDUT09', false),
  ('office', 'Architecture and Engineering Design', 'mcase@uvu.edu', '', '(801) 863-8363', '', 'EGDT', '', '', 'Ask for the current instructor list or a warm introduction', 'new', null, null, null, 'Routing contact only; not a verified instructor assignment.', 'https://www.uvu.edu/aed/index.html', false),
  ('office', 'Art and Design', 'owensst@uvu.edu', '', '(801) 863-8341', '', 'ART, ARTH', '', '', 'Ask for the current instructor list or a warm introduction', 'new', null, null, null, 'Routing contact only; not a verified instructor assignment.', 'https://www.uvu.edu/artdesign/index.html', false),
  ('office', 'Biology', 'korstaal@uvu.edu', '', '801-863-8511', '', 'BIOL, BOT, BTEC', '', '', 'Ask for the current instructor list or a warm introduction', 'new', null, null, null, 'Routing contact only; not a verified instructor assignment.', 'https://www.uvu.edu/college-of-science/biology/', false),
  ('office', 'Chemistry', 'hancocke@uvu.edu', '', '', '', 'CHEM', '', '', 'Ask for the current instructor list or a warm introduction', 'new', null, null, null, 'Routing contact only; not a verified instructor assignment.', 'https://www.uvu.edu/college-of-science/chemistry/about/', false),
  ('office', 'Communication', 'erik.koller@uvu.edu', '', '(801) 863-8452', '', 'COMM', '', '', 'Ask for the current instructor list or a warm introduction', 'new', null, null, null, 'Routing contact only; not a verified instructor assignment.', 'https://www.uvu.edu/comm/faculty.html', false),
  ('office', 'Criminal Justice', 'criminaljustice@uvu.edu', '', '(801) 863-7230', '', 'CJ', '', '', 'Ask for the current instructor list or a warm introduction', 'new', null, null, null, 'Routing contact only; not a verified instructor assignment.', 'https://www.uvu.edu/criminaljustice/', false),
  ('office', 'Cybersecurity', 'levich@uvu.edu', '', '(801) 863-8182', '', 'CYBR', '', '', 'Ask for the current instructor list or a warm introduction', 'new', null, null, null, 'Routing contact only; not a verified instructor assignment.', 'https://www.uvu.edu/cybersecurity/', false),
  ('office', 'Dance', 'uvudance@uvu.edu', '', '(801) 863-8610', '', 'DANC', '', '', 'Ask for the current instructor list or a warm introduction', 'new', null, null, null, 'Routing contact only; not a verified instructor assignment.', 'https://www.uvu.edu/dance/', false),
  ('office', 'Earth Science', 'christinas@uvu.edu', '', '801-863-8000', '', 'GEO, GEOG, METO, ENVT', '', '', 'Ask for the current instructor list or a warm introduction', 'new', null, null, null, 'Routing contact only; not a verified instructor assignment.', 'https://www.uvu.edu/college-of-science/earth-science/', false),
  ('office', 'Emergency Services', 'emsa@uvu.edu', '', '(801) 863-7753', '', 'ES', '', '', 'Ask for the current instructor list or a warm introduction', 'new', null, null, null, 'Routing contact only; not a verified instructor assignment.', 'https://www.uvu.edu/es/about.html', false),
  ('office', 'English', 'english@uvu.edu', '', '(801) 863-8790', '', 'ENGL, CINE', '', '', 'Ask for the current instructor list or a warm introduction', 'new', null, null, null, 'Routing contact only; not a verified instructor assignment.', 'https://www.uvu.edu/english/', false),
  ('office', 'Exercise Science', 'esor@uvu.edu', '', '', '', 'EXSC', '', '', 'Ask for the current instructor list or a warm introduction', 'new', null, null, null, 'Routing contact only; not a verified instructor assignment.', 'https://www.uvu.edu/college-of-science/exercise-science/about/', false),
  ('office', 'Finance and Economics', 'woodbury@uvu.edu', '', '(801) 863-8807', '', 'FIN, ECON', '', '', 'Ask for the current instructor list or a warm introduction', 'new', null, null, null, 'Routing contact only; not a verified instructor assignment.', 'https://www.uvu.edu/woodbury/finance-economics/', false),
  ('office', 'History and Political Science', 'histpols@uvu.edu', '', '(801) 863-8487', '', 'HIST, POLS, AMST', '', '', 'Ask for the current instructor list or a warm introduction', 'new', null, null, null, 'Routing contact only; not a verified instructor assignment.', 'https://www.uvu.edu/hps/staff.html', false),
  ('office', 'Honors Program', 'honorsprogram@uvu.edu', '', '', '', 'HONR', '', '', 'Ask for the current instructor list or a warm introduction', 'new', null, null, null, 'Routing contact only; not a verified instructor assignment.', 'https://www.uvu.edu/honors/honors_leadership.html', false),
  ('office', 'Languages and Cultures', '', '', '(801) 863-8518', '', 'ASL, CHIN, FREN, GER, GRK, JPNS, LATN, PORT, RUS, SPAN', '', '', 'Ask for the current instructor list or a warm introduction', 'new', null, null, null, 'Routing contact only; not a verified instructor assignment.', 'https://www.uvu.edu/lang/', false),
  ('office', 'Math and Quantitative Reasoning', 'dmassistant@uvu.edu', '', '', '', 'MAT', '', '', 'Ask for the current instructor list or a warm introduction', 'new', null, null, null, 'Routing contact only; not a verified instructor assignment.', 'https://www.uvu.edu/college-of-science/dev-math/about/', false),
  ('office', 'Mathematics', 'dallin.mansfield@uvu.edu', '', '', '', 'MATH, STAT', '', '', 'Ask for the current instructor list or a warm introduction', 'new', null, null, null, 'Routing contact only; not a verified instructor assignment.', 'https://www.uvu.edu/college-of-science/mathematics/about/index.html', false),
  ('office', 'Music', 'uvumusic@uvu.edu', '', '(801) 863-8534', '', 'MUSC', '', '', 'Ask for the current instructor list or a warm introduction', 'new', null, null, null, 'Routing contact only; not a verified instructor assignment.', 'https://www.uvu.edu/music/index.html', false),
  ('office', 'Nutrition', 'healthsciences@uvu.edu', '', '(801) 863-4596', '', 'NUTR', '', '', 'Ask for the current instructor list or a warm introduction', 'new', null, null, null, 'Routing contact only; not a verified instructor assignment.', 'https://www.uvu.edu/chps/health-sciences/nutrition.html', false),
  ('office', 'Organizational Leadership', 'orgl@uvu.edu', '', '(801) 863-8134', '', 'MGMT', '', '', 'Ask for the current instructor list or a warm introduction', 'new', null, null, null, 'Routing contact only; not a verified instructor assignment.', 'https://www.uvu.edu/woodbury/organizational-leadership/', false),
  ('office', 'Philosophy and Humanities', 'savannah.marker@uvu.edu', '', '', '', 'PHIL, HUM, PJST', '', '', 'Ask for the current instructor list or a warm introduction', 'new', null, null, null, 'Routing contact only; not a verified instructor assignment.', 'https://www.uvu.edu/philhum/index.html', false),
  ('office', 'Physics', 'arichins@uvu.edu', '', '801-863-8000', '', 'PHYS, PHSC, ASTR', '', '', 'Ask for the current instructor list or a warm introduction', 'new', null, null, null, 'Routing contact only; not a verified instructor assignment.', 'https://www.uvu.edu/college-of-science/physics/index.html', false),
  ('office', 'Psychology and Counseling', 'psych_counseling@uvu.edu', '', '(801) 863-6211', '', 'PSY', '', '', 'Ask for the current instructor list or a warm introduction', 'new', null, null, null, 'Routing contact only; not a verified instructor assignment.', 'https://www.uvu.edu/chss/psychology-counseling/', false),
  ('office', 'Public Health', 'publichealth@uvu.edu', '', '(801) 863-5265', '', 'HLTH, HLSC', '', '', 'Ask for the current instructor list or a warm introduction', 'new', null, null, null, 'Routing contact only; not a verified instructor assignment.', 'https://www.uvu.edu/publichealth/about/', false),
  ('office', 'Social and Behavioral Sciences', 'sbc.department@uvu.edu', '', '(801) 863-4869', '', 'ANTH, FAMS, SOC', '', '', 'Ask for the current instructor list or a warm introduction', 'new', null, null, null, 'Routing contact only; not a verified instructor assignment.', 'https://www.uvu.edu/besc/staff.html', false),
  ('office', 'Student Leadership and Success Studies', 'slssdept@uvu.edu', '', '(801) 863-8834', '', 'SLSS', '', '', 'Ask for the current instructor list or a warm introduction', 'new', null, null, null, 'Routing contact only; not a verified instructor assignment.', 'https://www.uvu.edu/slss/', false),
  ('office', 'Technology Management', 'tmm@uvu.edu', '', '(801) 863-6136', '', 'TECH', '', '', 'Ask for the current instructor list or a warm introduction', 'new', null, null, null, 'Routing contact only; not a verified instructor assignment.', 'https://www.uvu.edu/tm/', false),
  ('office', 'Theatre', 'uvutheatre@uvu.edu', '', '(801) 863-6939', '', 'THEA', '', '', 'Ask for the current instructor list or a warm introduction', 'new', null, null, null, 'Routing contact only; not a verified instructor assignment.', 'https://www.uvu.edu/theatre/faculty/index.html', false),
  ('office', 'Woodbury School of Business', 'woodbury@uvu.edu', '', '801-863-8032', '', 'ENTR', '', '', 'Ask for the current instructor list or a warm introduction', 'new', null, null, null, 'Routing contact only; not a verified instructor assignment.', 'https://www.uvu.edu/woodbury/', false),
  ('office', 'Accounting', 'accounting@uvu.edu', '', '(801) 863-8526', '', 'ACC', '', '', 'Ask for the current instructor list or a warm introduction', 'new', null, null, null, 'Department office email from department page. Chair: Kari Olsen.', 'https://www.uvu.edu/woodbury/accounting/', false),
  ('office', 'Strategic Management and Operations', 'Tauna.Walrath@uvu.edu', '', '(801) 863-8121', '', 'MGMT 2400', 'Online: MGMT 2400 X07', '', 'Ask for the current instructor list or a warm introduction', 'new', 'landonbender17@gmail.com', null, null, 'Department contact on department page (Bertauna "Tauna" Walrath, Admin Support III). Chair: Phillip Witt.', 'https://www.uvu.edu/woodbury/strategic-management/', false),
  ('office', 'Marketing', 'heather.harris@uvu.edu', '', '(801) 863-8098', '', 'MKTG 2200G, MKTG 2390', '', '', 'Ask for the current instructor list or a warm introduction', 'new', null, null, null, 'Department contact on department page (Heather Harris, Admin Support III). Chair: Mitchel Murdock. Has the most adjuncts on this list.', 'https://www.uvu.edu/woodbury/marketing/', false),
  ('office', 'Information Systems and Technology', '', '', '(801) 863-8182', '', 'IM 2010, IM 2600', '', '', 'Ask for the current instructor list or a warm introduction', 'new', null, null, null, 'No public email found. Admin: Cheryl Levi. Chair: Matthew North. Call or use message form.', 'https://www.uvu.edu/directory/department/?id=28600', false),
  ('office', 'Center for Constitutional Studies', 'constitution@uvu.edu', '', '', '', 'POLS 1000, POLS 1100', '', '', 'Ask for the current instructor list or a warm introduction', 'new', null, null, null, 'Several American Heritage and American National Government instructors sit here. Staff emails are published.', 'https://www.uvu.edu/ccs/people/index.html', false),
  ('instructor', 'Shay McGill', 'Shay.McGill@uvu.edu', '', '', 'Woodbury School of Business', 'MGMT 2340, FIN 3100', 'Online: FIN 3100 X07', '', '', 'new', 'paula.gaona@uvu.edu', null, null, '', '', false),
  ('instructor', 'Jeff Peterson', 'jeff.peterson@uvu.edu', '', '', 'Woodbury School of Business', 'MGMT 3000', '', '', '', 'new', 'bostark23@gmail.com', null, null, '', '', false),
  ('instructor', 'Justine Lee', 'Justine.Lee@uvu.edu', '', '', 'Woodbury School of Business', 'MGMT 3000', '', '', '', 'new', 'bostark23@gmail.com', null, null, '', '', false),
  ('instructor', 'Jonathon Wood', 'JonathonW@uvu.edu', '', '', 'Woodbury School of Business', 'MGMT 3000', '', '', '', 'new', 'bostark23@gmail.com', null, null, '', '', false),
  ('instructor', 'Ruthann Cunningham', 'ruthann.cunningham@uvu.edu', '', '', 'Woodbury School of Business', 'MGMT 3000', '', '', '', 'new', 'bostark23@gmail.com', null, null, '', '', false),
  ('instructor', 'Damon Larsen', '', '', '', 'Woodbury School of Business', 'MGMT 3000', 'Online: MGMT 3000 X16', '', '', 'new', 'bostark23@gmail.com', null, null, '', '', false),
  ('instructor', 'Maureen Andrade', 'maureen.andrade@uvu.edu', '', '', 'Woodbury School of Business', 'MGMT 3000', 'Online: MGMT 3000 X01, MGMT 3000 X02, MGMT 3000 X17', '', '', 'new', 'bostark23@gmail.com', null, null, '', '', true),
  ('instructor', 'Jared Chapman', 'jared.chapman@uvu.edu', '', '', 'Woodbury School of Business', 'MGMT 3000', 'Online: MGMT 3000 X03, MGMT 3000 X04, MGMT 3000 X05, MGMT 3000 X06', '', '', 'new', 'bostark23@gmail.com', null, null, '', '', true),
  ('instructor', 'Dana Oaks', 'Dana.Oaks@uvu.edu', '', '', 'Woodbury School of Business', 'MGMT 3000', 'Online: MGMT 3000 X07, MGMT 3000 X08', '', '', 'new', 'bostark23@gmail.com', null, null, '', '', true),
  ('instructor', 'Angela Jackson', 'AngelaS@uvu.edu', '', '', 'Woodbury School of Business', 'MGMT 3000', 'Online: MGMT 3000 X09, MGMT 3000 X10, MGMT 3000 X11', '', '', 'new', 'bostark23@gmail.com', null, null, '', '', true),
  ('instructor', 'Jared Harding', '10946032@uvu.edu', '', '', 'Woodbury School of Business', 'MGMT 3000', 'Online: MGMT 3000 X12, MGMT 3000 X13', '', '', 'new', 'bostark23@gmail.com', null, null, '', '', true),
  ('instructor', 'Cesar Castro Villagran', 'CesarC@uvu.edu', '', '', 'Woodbury School of Business', 'MGMT 3000', 'Online: MGMT 3000 X14, MGMT 3000 X15', '', '', 'new', 'bostark23@gmail.com', null, null, '', '', true),
  ('instructor', 'Silvia Clark', 'Silvia.Clark@uvu.edu', '', '', 'Woodbury School of Business', 'MGMT 3000', 'Online: MGMT 3000 X18', '', '', 'new', 'bostark23@gmail.com', null, null, '', '', true),
  ('instructor', 'Jon Westover', 'jonathan.westover@uvu.edu', '', '', 'Woodbury School of Business', 'MGMT 3000', 'Online: MGMT 3000 X19', '', '', 'new', 'bostark23@gmail.com', null, null, '', '', true),
  ('instructor', 'Alicia Hatfield', 'AHatfield@uvu.edu', '', '', 'Woodbury School of Business', 'MGMT 3450', 'Online: MGMT 3450 X07, MGMT 3450 X08', '', '', 'new', '11038449@uvu.edu', null, null, '', '', false),
  ('instructor', 'Phillip Witt', 'phillip.witt@uvu.edu', '', '', 'Woodbury School of Business', 'MGMT 3450', 'Online: MGMT 3450 X03', '', '', 'new', '11038449@uvu.edu', null, null, '', '', false),
  ('instructor', 'Cenk Caliskan', 'cenk.caliskan@uvu.edu', '', '', 'Woodbury School of Business', 'MGMT 3450', 'Online: MGMT 3450 X01, MGMT 3450 X02', '', '', 'new', '11038449@uvu.edu', null, null, '', '', true),
  ('instructor', 'Mohsen Hamidi', 'mohsen.hamidi@uvu.edu', '', '', 'Woodbury School of Business', 'MGMT 3450', 'Online: MGMT 3450 X04, MGMT 3450 X05, MGMT 3450 X06', '', '', 'new', '11038449@uvu.edu', null, null, '', '', true),
  ('instructor', 'Patrick Milligan', 'patrick.milligan@uvu.edu', '', '', 'Woodbury School of Business', 'MGMT 4860', 'Online: MGMT 4860 X08', '', '', 'new', 'bostark23@gmail.com', null, null, '', '', false),
  ('instructor', 'Jim Phipps', 'jphipps@uvu.edu', '', '', 'Woodbury School of Business', 'MGMT 4860', '', '', '', 'new', 'bostark23@gmail.com', null, null, '', '', false),
  ('instructor', 'Jason Hill', 'jason.hill@uvu.edu', '', '', 'Woodbury School of Business', 'MGMT 4860', '', '', '', 'new', 'bostark23@gmail.com', null, null, '', '', false),
  ('instructor', 'Tammy Parker', 'tammy.huffman@uvu.edu', '', '', 'Woodbury School of Business', 'MGMT 4860', 'Online: MGMT 4860 X01, MGMT 4860 X02, MGMT 4860 X03', '', '', 'new', 'bostark23@gmail.com', null, null, '', '', true),
  ('instructor', 'Douglas Miller', 'Douglas.Miller@uvu.edu', '', '', 'Woodbury School of Business', 'MGMT 4860', 'Online: MGMT 4860 X04, MGMT 4860 X05, MGMT 4860 X06, MGMT 4860 X07, MGMT 4860 X09', '', '', 'new', 'bostark23@gmail.com', null, null, '', '', true),
  ('instructor', 'Andre Oliveira', 'aoliveira@uvu.edu', '', '', 'Woodbury School of Business', 'ECON 2010', '', '', '', 'new', '11038449@uvu.edu', null, null, '', '', false),
  ('instructor', 'Polly Clauson', 'polly.clauson@uvu.edu', '', '', 'Woodbury School of Business', 'ENTR 2930R', 'Online: ENTR 2930R X01, ENTR 2930R X02', '', '', 'new', 'bostark23@gmail.com', null, null, '', '', true),
  ('instructor', 'Cary Wasden', 'cary.wasden@uvu.edu', '', '', 'Woodbury School of Business', 'FIN 3100', '', '', '', 'new', 'paula.gaona@uvu.edu', null, null, '', '', false),
  ('instructor', 'Mohammad Hasan', 'MHasan@uvu.edu', '', '', 'Woodbury School of Business', 'FIN 3100', '', '', '', 'new', 'paula.gaona@uvu.edu', null, null, '', '', false),
  ('instructor', 'Mark Cherrington', 'mark.cherrington@uvu.edu', '', '', 'Woodbury School of Business', 'FIN 3100', '', '', '', 'new', 'paula.gaona@uvu.edu', null, null, '', '', false),
  ('instructor', 'Chong Meng', 'Chong.Meng@uvu.edu', '', '', 'Woodbury School of Business', 'FIN 3100', 'Online: FIN 3100 X01, FIN 3100 X06', '', '', 'new', 'paula.gaona@uvu.edu', null, null, '', '', true),
  ('instructor', 'Xu Sun', 'xsun@uvu.edu', '', '', 'Woodbury School of Business', 'FIN 3100', 'Online: FIN 3100 X04', '', '', 'new', 'paula.gaona@uvu.edu', null, null, '', '', true),
  ('instructor', 'Charles Mace', 'CMace@uvu.edu', '', '', 'Woodbury School of Business', 'MKTG 1890', 'Online: MKTG 1890 X01, MKTG 1890 X02, MKTG 1890 X03', '', '', 'new', 'landonbender17@gmail.com', null, null, '', '', false),
  ('instructor', 'Carrie Rogers', 'Carrie.Rogers@uvu.edu', '', '', 'Woodbury School of Business', 'MKTG 1890', '', '', '', 'new', 'landonbender17@gmail.com', null, null, '', '', false),
  ('instructor', 'Sam Hallman', '11036222@uvu.edu', '', '', 'Woodbury School of Business', 'MKTG 1890', 'Online: MKTG 1890 X04', '', '', 'new', 'landonbender17@gmail.com', null, null, '', '', false),
  ('instructor', 'Niki Swan', 'nswan@uvu.edu', '', '', 'Woodbury School of Business', 'MKTG 1890', 'Online: MKTG 1890 X05', '', '', 'new', 'landonbender17@gmail.com', null, null, '', '', true),
  ('instructor', 'Adam Frisbee', 'Adam.Frisbee@uvu.edu', '', '', 'Woodbury School of Business', 'MKTG 1890', 'Online: MKTG 1890 X06, MKTG 1890 X07', '', '', 'new', 'landonbender17@gmail.com', null, null, '', '', true),
  ('instructor', 'Lisa Johnson', 'Lisa.Johnson@uvu.edu', '', '', 'Woodbury School of Business', 'MKTG 2200G', '', '', '', 'new', '11038449@uvu.edu', null, null, '', '', false),
  ('instructor', 'Angie Sargent', '', '', '', 'Woodbury School of Business', 'MKTG 2200G', 'Online: MKTG 2200G H09 (time to be announced)', '', '', 'new', '11038449@uvu.edu', null, null, '', '', true),
  ('instructor', 'Benjamin Ford', '10600145@uvu.edu', '', '', 'Woodbury School of Business', 'MKTG 2200G', 'Online: MKTG 2200G J99 (time to be announced)', '', '', 'new', '11038449@uvu.edu', null, null, '', '', true),
  ('instructor', 'Rachel Messenger', 'rachel.messenger@uvu.edu', '', '', 'Woodbury School of Business', 'MKTG 2200G', 'Online: MKTG 2200G X02', '', '', 'new', '11038449@uvu.edu', null, null, '', '', true),
  ('instructor', 'Andrea Calaway', 'andreac@uvu.edu', '', '', 'Woodbury School of Business', 'MKTG 2200G', 'Online: MKTG 2200G X13', '', '', 'new', '11038449@uvu.edu', null, null, '', '', true),
  ('instructor', 'Ben Wilson', 'Ben.Wilson@uvu.edu', '', '', 'Woodbury School of Business', 'MKTG 2200G', 'Online: MKTG 2200G X14', '', '', 'new', '11038449@uvu.edu', null, null, '', '', true),
  ('instructor', 'Iris Kleinfelder', 'Iris.Kleinfelder@uvu.edu', '', '', 'Woodbury School of Business', 'MKTG 2390', 'Online: MKTG 2390 X09, MKTG 2390 X10, MKTG 2390 X11', '', '', 'new', '10969441@uvu.edu', null, null, '', '', true),
  ('instructor', 'Ginger Hack', 'Ginger.Hack@uvu.edu', '', '', 'Woodbury School of Business', 'MKTG 2390', 'Online: MKTG 2390 X12', '', '', 'new', '10969441@uvu.edu', null, null, '', '', true),
  ('instructor', 'Adria Mankute', 'AMankute@uvu.edu', '', '', 'Woodbury School of Business', 'MKTG 3600', 'Online: MKTG 3600 X04', '', '', 'new', '10969441@uvu.edu', null, null, '', '', false),
  ('instructor', 'Ryan Schill', 'rschill@uvu.edu', '', '', 'Woodbury School of Business', 'MKTG 3600', '', '', '', 'new', '10969441@uvu.edu', null, null, '', '', false),
  ('instructor', 'Bret Skousen', 'bret.skousen@uvu.edu', '', '', 'Woodbury School of Business', 'MKTG 3600', 'Online: MKTG 3600 X01', '', '', 'new', '10969441@uvu.edu', null, null, '', '', false),
  ('instructor', 'Jordan Brandon', 'Jordan.Brandon@uvu.edu', '', '', 'Woodbury School of Business', 'MKTG 3600', '', '', '', 'new', '10969441@uvu.edu', null, null, '', '', false),
  ('instructor', 'Mei Kuang', 'Yunmei.Kuang@uvu.edu', '', '', 'Woodbury School of Business', 'MKTG 3600', 'Online: MKTG 3600 X02, MKTG 3600 X03, MKTG 3600 X09', '', '', 'new', '10969441@uvu.edu', null, null, '', '', false),
  ('instructor', 'Jamie Linville', 'Jamie.Linville@uvu.edu', '', '', 'Woodbury School of Business', 'MKTG 3600', 'Online: MKTG 3600 X05', '', '', 'new', '10969441@uvu.edu', null, null, '', '', false),
  ('instructor', 'Brigham Griffin', 'brighamg@uvu.edu', '', '', 'Woodbury School of Business', 'MKTG 3600', 'Online: MKTG 3600 X07', '', '', 'new', '10969441@uvu.edu', null, null, '', '', true),
  ('instructor', 'Russ Warner', 'rwarner@uvu.edu', '', '', 'Woodbury School of Business', 'MKTG 3600', 'Online: MKTG 3600 X08', '', '', 'new', '10969441@uvu.edu', null, null, '', '', true)
on conflict do nothing;

-- Spring 2027: every section with a set time, on its instructor's row. Officers can claim one once the instructor says yes.
insert into public.visit_sections (lead_id, course, days, start_time, end_time, notes)
select l.id, v.course, v.days::int[], v.st::time, v.en::time, v.notes from (values
  ('RJ Mattei', 'ACC 2110, section 001', '{2,4}', '07:00', '08:15', 'Principles of Accounting I · CRN 36538'),
  ('RJ Mattei', 'ACC 2110, section 002', '{2,4}', '08:30', '09:45', 'Principles of Accounting I · CRN 37527'),
  ('Bunney Schmidt', 'ACC 2110, section 003', '{1,3,5}', '09:00', '09:50', 'Principles of Accounting I · CRN 35045'),
  ('Bunney Schmidt', 'ACC 2110, section 004', '{1,3,5}', '10:00', '10:50', 'Principles of Accounting I · CRN 35046'),
  ('RJ Mattei', 'ACC 2110, section 005', '{2,4}', '10:00', '11:15', 'Principles of Accounting I · CRN 35047'),
  ('Bunney Schmidt', 'ACC 2110, section 006', '{1,3,5}', '11:00', '11:50', 'Principles of Accounting I · CRN 35048'),
  ('RJ Mattei', 'ACC 2110, section 007', '{2,4}', '11:30', '12:45', 'Principles of Accounting I · CRN 37528'),
  ('Jeff Williams', 'ACC 2110, section 008', '{2,4}', '13:00', '14:15', 'Principles of Accounting I · CRN 38965'),
  ('Griffin Walker', 'ACC 2110, section 009', '{1,3}', '16:00', '17:15', 'Principles of Accounting I · CRN 35051'),
  ('Jeff Williams', 'ACC 2110, section 010', '{2,4}', '14:30', '15:45', 'Principles of Accounting I · CRN 40682'),
  ('Griffin Walker', 'ACC 2110, section 601', '{1,3}', '17:30', '18:45', 'Principles of Accounting I · CRN 35052'),
  ('Carolyn Hamilton', 'MGMT 2240, section 001', '{2,4}', '08:30', '09:45', 'Business Quantitative Analysis · CRN 21389'),
  ('Jacque Westover', 'MGMT 2240, section 002', '{1,3}', '11:00', '11:50', 'Business Quantitative Analysis · CRN 23351 · part in person, part online'),
  ('Carolyn Hamilton', 'MGMT 2240, section 003', '{2,4}', '10:00', '11:15', 'Business Quantitative Analysis · CRN 27243'),
  ('Jacque Westover', 'MGMT 2240, section 004', '{1,3}', '13:00', '14:15', 'Business Quantitative Analysis · CRN 27641'),
  ('Lynn Adams', 'MGMT 2240, section 005', '{2,4}', '08:30', '09:45', 'Business Quantitative Analysis · CRN 42299'),
  ('Jacque Westover', 'MGMT 2340, section 001', '{1,3}', '10:00', '10:50', 'Business Statistics I · CRN 21390 · part in person, part online'),
  ('Emmanuel Amartey', 'MGMT 2340, section 002', '{2,4}', '08:30', '09:45', 'Business Statistics I · CRN 12255'),
  ('Emmanuel Amartey', 'MGMT 2340, section 003', '{2,4}', '10:00', '11:15', 'Business Statistics I · CRN 22014'),
  ('Shay McGill', 'MGMT 2340, section 004', '{1,3}', '13:00', '14:15', 'Business Statistics I · CRN 41691'),
  ('Zach Wilde', 'MGMT 2340, section 005', '{2,4}', '13:00', '14:15', 'Business Statistics I · CRN 41692'),
  ('Joseph Turley', 'MGMT 2340, section 006', '{1,3}', '10:00', '10:50', 'Business Statistics I · CRN 41693 · part in person, part online'),
  ('Zach Wilde', 'MGMT 2340, section 007', '{2,4}', '14:30', '15:45', 'Business Statistics I · CRN 41694'),
  ('Joseph Turley', 'MGMT 2340, section 008', '{1,3}', '11:00', '11:50', 'Business Statistics I · CRN 41903 · part in person, part online'),
  ('Jacque Westover', 'MGMT 2340, section 009', '{1,3}', '09:00', '09:50', 'Business Statistics I · CRN 41914 · part in person, part online'),
  ('Shay McGill', 'MGMT 2340, section 010', '{1,3}', '10:00', '10:50', 'Business Statistics I · CRN 41915 · part in person, part online'),
  ('Ash Rowland', 'MGMT 2340, section 601', '{2}', '17:30', '20:00', 'Business Statistics I · CRN 41695'),
  ('David Benson', 'MGMT 2400, section 001', '{2,4}', '10:00', '11:15', 'Data Analytics for Business · CRN 35448'),
  ('David Benson', 'MGMT 2400, section 002', '{2,4}', '11:30', '12:45', 'Data Analytics for Business · CRN 35449'),
  ('Strategic Management and Operations', 'MGMT 2400, section 003', '{1,3}', '13:00', '14:15', 'Data Analytics for Business · CRN 35450'),
  ('Strategic Management and Operations', 'MGMT 2400, section 004', '{1,3}', '14:30', '15:45', 'Data Analytics for Business · CRN 35451'),
  ('David Benson', 'MGMT 2400, section 005', '{2,4}', '14:30', '15:45', 'Data Analytics for Business · CRN 39240'),
  ('David Benson', 'MGMT 2400, section 006', '{2,4}', '13:00', '14:15', 'Data Analytics for Business · CRN 39720'),
  ('Tom Macdonald', 'MGMT 2950R, section 001', '{4}', '11:30', '12:20', 'Executive Lecture Series · CRN 39043 · with Mason Kennard'),
  ('Jeff Peterson', 'MGMT 3000, section 001', '{2}', '10:00', '11:15', 'Organizational Behavior · CRN 36399 · part in person, part online'),
  ('Jeff Peterson', 'MGMT 3000, section 002', '{4}', '10:00', '11:15', 'Organizational Behavior · CRN 21997 · part in person, part online'),
  ('Justine Lee', 'MGMT 3000, section 003', '{1}', '14:30', '15:45', 'Organizational Behavior · CRN 12278 · part in person, part online'),
  ('Justine Lee', 'MGMT 3000, section 004', '{3}', '14:30', '15:45', 'Organizational Behavior · CRN 33136 · part in person, part online'),
  ('Jonathon Wood', 'MGMT 3000, section 005', '{1}', '16:00', '17:15', 'Organizational Behavior · CRN 37389 · part in person, part online'),
  ('Jonathon Wood', 'MGMT 3000, section 006', '{3}', '16:00', '17:15', 'Organizational Behavior · CRN 38496 · part in person, part online'),
  ('Ruthann Cunningham', 'MGMT 3000, section 007', '{2}', '14:30', '15:45', 'Organizational Behavior · CRN 40590 · part in person, part online'),
  ('Jeff Peterson', 'MGMT 3000, section 008', '{2}', '16:00', '17:15', 'Organizational Behavior · CRN 41901 · part in person, part online'),
  ('Jeff Peterson', 'MGMT 3000, section 009', '{4}', '16:00', '17:15', 'Organizational Behavior · CRN 41902 · part in person, part online'),
  ('Damon Larsen', 'MGMT 3000, section 601', '{2}', '17:30', '18:45', 'Organizational Behavior · CRN 21111 · part in person, part online'),
  ('Damon Larsen', 'MGMT 3000, section 602', '{4}', '17:30', '18:45', 'Organizational Behavior · CRN 34750 · part in person, part online'),
  ('Alicia Hatfield', 'MGMT 3450, section 001', '{2}', '11:30', '12:45', 'Operations Management · CRN 15464 · part in person, part online'),
  ('Alicia Hatfield', 'MGMT 3450, section 002', '{2}', '13:00', '14:15', 'Operations Management · CRN 23352 · part in person, part online'),
  ('Phillip Witt', 'MGMT 3450, section 003', '{2}', '10:00', '11:15', 'Operations Management · CRN 30728 · part in person, part online'),
  ('Patrick Milligan', 'MGMT 4860, section 001', '{2,4}', '10:00', '11:15', 'Business Strategy Formulation and Implementation · CRN 26531'),
  ('Patrick Milligan', 'MGMT 4860, section 002', '{2,4}', '11:30', '12:45', 'Business Strategy Formulation and Implementation · CRN 26184'),
  ('Jim Phipps', 'MGMT 4860, section 003', '{1,3}', '13:00', '14:15', 'Business Strategy Formulation and Implementation · CRN 31829'),
  ('Jim Phipps', 'MGMT 4860, section 004', '{1,3}', '14:30', '15:45', 'Business Strategy Formulation and Implementation · CRN 38625'),
  ('Patrick Milligan', 'MGMT 4860, section 005', '{2,4}', '14:30', '15:45', 'Business Strategy Formulation and Implementation · CRN 40530'),
  ('Jim Phipps', 'MGMT 4860, section 006', '{1,3}', '12:00', '12:50', 'Business Strategy Formulation and Implementation · CRN 42300 · part in person, part online'),
  ('Jason Hill', 'MGMT 4860, section 601', '{3}', '17:30', '18:45', 'Business Strategy Formulation and Implementation · CRN 29453 · part in person, part online'),
  ('Mark Acor', 'ECON 2010, section 001', '{1,3}', '10:00', '10:50', 'Principles of Economics I · CRN 12135 · part in person, part online'),
  ('Andre Oliveira', 'ECON 2010, section 002', '{2,4}', '11:30', '12:45', 'Principles of Economics I · CRN 27992'),
  ('Mark Acor', 'ECON 2010, section 003', '{2,4}', '14:30', '15:45', 'Principles of Economics I · CRN 40347'),
  ('Mark Acor', 'ECON 2010, section 004', '{2,4}', '16:00', '17:15', 'Principles of Economics I · CRN 22024'),
  ('Victor Fong', 'ECON 2010, section 601', '{5}', '17:30', '20:00', 'Principles of Economics I · CRN 17869'),
  ('Mark Seastrand', 'ENTR 2930R, section 001', '{2}', '11:30', '12:20', 'Entrepreneurship Lecture Series · CRN 12476 · with Mason Kennard'),
  ('Cary Wasden', 'FIN 3100, section 001', '{1,3}', '07:30', '08:45', 'Principles of Finance · CRN 21432'),
  ('Mohammad Hasan', 'FIN 3100, section 002', '{2,4}', '11:30', '12:45', 'Principles of Finance · CRN 29061'),
  ('Mark Cherrington', 'FIN 3100, section 003', '{2,4}', '14:30', '15:45', 'Principles of Finance · CRN 18473'),
  ('Victor Fong', 'FIN 3100, section 601', '{1}', '17:30', '20:00', 'Principles of Finance · CRN 18474'),
  ('Charles Mace', 'MKTG 1890, section 001', '{1}', '10:00', '10:50', 'Introduction to Careers in Business · CRN 34919'),
  ('Charles Mace', 'MKTG 1890, section 002', '{3}', '10:00', '10:50', 'Introduction to Careers in Business · CRN 34920'),
  ('Carrie Rogers', 'MKTG 1890, section 003', '{1}', '14:00', '14:50', 'Introduction to Careers in Business · CRN 34921'),
  ('Carrie Rogers', 'MKTG 1890, section 004', '{3}', '14:00', '14:50', 'Introduction to Careers in Business · CRN 34922'),
  ('Sam Hallman', 'MKTG 1890, section 601', '{3}', '17:30', '18:20', 'Introduction to Careers in Business · CRN 34924'),
  ('Kimberli Lawson', 'MKTG 2200G, section 001', '{1,3}', '08:00', '08:50', 'Written Business Communication · CRN 35079 · part in person, part online'),
  ('Amy Bettridge', 'MKTG 2200G, section 002', '{2}', '08:30', '09:45', 'Written Business Communication · CRN 27033 · part in person, part online'),
  ('Amy Bettridge', 'MKTG 2200G, section 003', '{4}', '08:30', '09:45', 'Written Business Communication · CRN 35080 · part in person, part online'),
  ('Kimberli Lawson', 'MKTG 2200G, section 004', '{1,3}', '09:00', '09:50', 'Written Business Communication · CRN 27034 · part in person, part online'),
  ('Kimberli Lawson', 'MKTG 2200G, section 005', '{1,3}', '10:00', '10:50', 'Written Business Communication · CRN 37571 · part in person, part online'),
  ('Xanthe Farnworth', 'MKTG 2200G, section 006', '{1,3}', '10:00', '10:50', 'Written Business Communication · CRN 27035 · part in person, part online'),
  ('Michelle McPherson', 'MKTG 2200G, section 007', '{2}', '10:00', '11:15', 'Written Business Communication · CRN 27047 · part in person, part online'),
  ('Michelle McPherson', 'MKTG 2200G, section 008', '{4}', '10:00', '11:15', 'Written Business Communication · CRN 27036 · part in person, part online'),
  ('Amy Bettridge', 'MKTG 2200G, section 009', '{2}', '10:00', '11:15', 'Written Business Communication · CRN 37053 · part in person, part online'),
  ('Amy Bettridge', 'MKTG 2200G, section 010', '{4}', '10:00', '11:15', 'Written Business Communication · CRN 35081 · part in person, part online'),
  ('Xanthe Farnworth', 'MKTG 2200G, section 011', '{1,3}', '11:00', '11:50', 'Written Business Communication · CRN 35082 · part in person, part online'),
  ('Michelle McPherson', 'MKTG 2200G, section 012', '{2}', '11:30', '12:45', 'Written Business Communication · CRN 27038 · part in person, part online'),
  ('Michelle McPherson', 'MKTG 2200G, section 013', '{4}', '11:30', '12:45', 'Written Business Communication · CRN 27048 · part in person, part online'),
  ('Xanthe Farnworth', 'MKTG 2200G, section 014', '{1,3}', '12:00', '12:50', 'Written Business Communication · CRN 27039 · part in person, part online'),
  ('Rebecca Clegg', 'MKTG 2200G, section 015', '{1,3}', '13:00', '13:50', 'Written Business Communication · CRN 27045 · part in person, part online'),
  ('Rebecca Clegg', 'MKTG 2200G, section 016', '{2}', '13:00', '14:15', 'Written Business Communication · CRN 37572 · part in person, part online'),
  ('Jared Nesbit', 'MKTG 2200G, section 017', '{1}', '14:30', '15:45', 'Written Business Communication · CRN 27041 · part in person, part online'),
  ('Lisa Johnson', 'MKTG 2200G, section 018', '{2}', '14:30', '15:45', 'Written Business Communication · CRN 27042 · part in person, part online'),
  ('Marj Hermansen', 'MKTG 2200G, section 601', '{1}', '17:30', '18:45', 'Written Business Communication · CRN 27050 · part in person, part online'),
  ('Marj Hermansen', 'MKTG 2200G, section 602', '{2}', '17:30', '18:45', 'Written Business Communication · CRN 39432 · part in person, part online'),
  ('David Brewer', 'MKTG 2390, section 002', '{2}', '08:30', '09:45', 'Professional Business Presentations · CRN 34929 · part in person, part online'),
  ('David Brewer', 'MKTG 2390, section 003', '{4}', '08:30', '09:45', 'Professional Business Presentations · CRN 27060 · part in person, part online'),
  ('Echo Taylor', 'MKTG 2390, section 007', '{2,4}', '10:00', '11:15', 'Professional Business Presentations · CRN 27062'),
  ('Glen Thaxton', 'MKTG 2390, section 008', '{1,3}', '11:00', '11:50', 'Professional Business Presentations · CRN 29805 · part in person, part online'),
  ('Glen Thaxton', 'MKTG 2390, section 009', '{2,4}', '11:30', '12:45', 'Professional Business Presentations · CRN 29806'),
  ('Echo Taylor', 'MKTG 2390, section 010', '{2,4}', '11:30', '12:45', 'Professional Business Presentations · CRN 31574'),
  ('Ian Gillespie', 'MKTG 2390, section 011', '{1,3}', '12:00', '12:50', 'Professional Business Presentations · CRN 34931 · part in person, part online'),
  ('Glen Thaxton', 'MKTG 2390, section 012', '{2,4}', '13:00', '14:15', 'Professional Business Presentations · CRN 29807'),
  ('Echo Taylor', 'MKTG 2390, section 013', '{2,4}', '13:00', '14:15', 'Professional Business Presentations · CRN 28089'),
  ('Heather Kennedy', 'MKTG 2390, section 014', '{2}', '16:00', '17:15', 'Professional Business Presentations · CRN 36444 · part in person, part online'),
  ('Reece DeMille', 'MKTG 2390, section 601', '{2}', '17:30', '18:45', 'Professional Business Presentations · CRN 27070 · part in person, part online'),
  ('Adria Mankute', 'MKTG 3600, section 001', '{1,3}', '09:00', '09:50', 'Principles of Marketing · CRN 22630 · part in person, part online'),
  ('Adria Mankute', 'MKTG 3600, section 002', '{1,3}', '10:00', '10:50', 'Principles of Marketing · CRN 12333 · part in person, part online'),
  ('Ryan Schill', 'MKTG 3600, section 003', '{2}', '10:00', '11:15', 'Principles of Marketing · CRN 12342 · part in person, part online'),
  ('Ryan Schill', 'MKTG 3600, section 004', '{2}', '13:00', '14:15', 'Principles of Marketing · CRN 26369 · part in person, part online'),
  ('Ryan Schill', 'MKTG 3600, section 005', '{2}', '14:30', '15:45', 'Principles of Marketing · CRN 27257 · part in person, part online'),
  ('Bret Skousen', 'MKTG 3600, section 006', '{4}', '10:00', '11:15', 'Principles of Marketing · CRN 36966 · part in person, part online'),
  ('Bret Skousen', 'MKTG 3600, section 007', '{4}', '13:00', '14:15', 'Principles of Marketing · CRN 36877 · part in person, part online'),
  ('Ian Gillespie', 'MKTG 3600, section 008', '{1,3}', '11:00', '11:50', 'Principles of Marketing · CRN 40828 · part in person, part online'),
  ('Jordan Brandon', 'MKTG 3600, section 009', '{4}', '11:30', '12:45', 'Principles of Marketing · CRN 40853 · part in person, part online'),
  ('Mei Kuang', 'MKTG 3600, section 010', '{2}', '10:00', '11:15', 'Principles of Marketing · CRN 41602 · part in person, part online'),
  ('Jamie Linville', 'MKTG 3600, section 011', '{2}', '13:00', '14:15', 'Principles of Marketing · CRN 41603 · part in person, part online')
) v(name, course, days, st, en, notes) join public.visit_leads l on lower(btrim(l.name)) = lower(v.name)
where not exists (select 1 from public.visit_sections x where x.lead_id = l.id and x.course = v.course);
