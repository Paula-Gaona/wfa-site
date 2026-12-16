-- Speaker pages: a private link for each confirmed guest speaker or panelist. No account needed. They see the details of
-- the event and send their bio, headshot, dietary restrictions, slides, and so on. Only officers can see what they send.
-- Nothing a speaker sends shows on the event page until an officer clicks "Use on the event page".
-- Run once in Supabase -> SQL Editor, after 138. Safe to run again.

create table if not exists public.speaker_pages (
  token uuid primary key default gen_random_uuid(),          -- the private link
  event_id uuid not null references public.events(id) on delete cascade,
  person_id text not null,                                   -- the person's id on the event's guide
  due date,                                                  -- when the bio and headshot are due. Null = as soon as they can
  info jsonb not null default '{}'::jsonb,                   -- what they filled in
  headshot_path text not null default '',
  slides_path text not null default '',
  slides_name text not null default '',
  shown jsonb,                                               -- what an officer put on the event page, to spot later changes
  filled_at timestamptz,
  created_at timestamptz not null default now(),
  unique (event_id, person_id)
);
alter table public.speaker_pages enable row level security;
revoke all on public.speaker_pages from anon, authenticated;
grant select on public.speaker_pages to authenticated;
grant insert (event_id, person_id, due) on public.speaker_pages to authenticated;
grant update (due) on public.speaker_pages to authenticated;
grant select, insert, update, delete on public.speaker_pages to service_role;
drop policy if exists "officers read speaker pages" on public.speaker_pages;
create policy "officers read speaker pages" on public.speaker_pages for select to authenticated using (public.is_officer());
drop policy if exists "officers add speaker pages" on public.speaker_pages;
create policy "officers add speaker pages" on public.speaker_pages for insert to authenticated with check (public.is_officer());
drop policy if exists "officers edit speaker pages" on public.speaker_pages;
create policy "officers edit speaker pages" on public.speaker_pages for update to authenticated using (public.is_officer()) with check (public.is_officer());

-- The person on the event's guide, only while they're confirmed.
create or replace function public.speaker_person(p_event uuid, p_person text) returns jsonb
language sql stable security definer set search_path = public as $$
  select x from event_guides g, jsonb_array_elements(case when jsonb_typeof(g.data->'people') = 'array' then g.data->'people' else '[]'::jsonb end) x
  where g.event_id = p_event and x->>'id' = p_person and x->>'status' = 'confirmed' limit 1;
$$;
revoke execute on function public.speaker_person(uuid, text) from public, anon, authenticated;

-- ---------- Files ----------
-- speaker-files is private: headshots and slides as the speakers sent them. speaker-photos is public: only the headshots
-- an officer put on an event page.
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types) values
  ('speaker-files', 'speaker-files', false, 52428800, array['image/jpeg', 'application/pdf', 'application/vnd.ms-powerpoint', 'application/vnd.openxmlformats-officedocument.presentationml.presentation']),
  ('speaker-photos', 'speaker-photos', true, 5242880, array['image/jpeg'])
on conflict (id) do update set public = excluded.public, file_size_limit = excluded.file_size_limit, allowed_mime_types = excluded.allowed_mime_types;

-- A speaker can only add files to their own page's folder, until the event, and at most 20 of them.
create or replace function public.speaker_file_ok(p_name text) returns boolean
language plpgsql stable security definer set search_path = public as $$
declare f text := split_part(p_name, '/', 1);
begin
  if p_name !~ '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}/(headshot-[0-9a-f-]{36}\.jpg|slides-[0-9a-f-]{36}\.(pdf|ppt|pptx))$' then return false; end if;
  if not exists (select 1 from speaker_pages s join events e on e.id = s.event_id
    where s.token = f::uuid and e.date >= (now() at time zone 'America/Denver')::date and speaker_person(s.event_id, s.person_id) is not null) then return false; end if;
  return (select count(*) from storage.objects o where o.bucket_id = 'speaker-files' and o.name like f || '/%') < 20;
end $$;
revoke execute on function public.speaker_file_ok(text) from public;
grant execute on function public.speaker_file_ok(text) to anon, authenticated;

drop policy if exists "speakers send files" on storage.objects;
create policy "speakers send files" on storage.objects for insert to anon, authenticated
  with check (bucket_id = 'speaker-files' and public.speaker_file_ok(name));
drop policy if exists "officers read speaker files" on storage.objects;
create policy "officers read speaker files" on storage.objects for select to authenticated
  using (bucket_id in ('speaker-files', 'speaker-photos') and public.is_officer());
drop policy if exists "officers delete speaker files" on storage.objects;
create policy "officers delete speaker files" on storage.objects for delete to authenticated
  using (bucket_id in ('speaker-files', 'speaker-photos') and public.is_officer());
drop policy if exists "officers add speaker photos" on storage.objects;
create policy "officers add speaker photos" on storage.objects for insert to authenticated
  with check (bucket_id = 'speaker-photos' and public.is_officer());

-- ---------- The speaker's side ----------
-- Everything their page shows. Students' starred questions are included from a week before the event.
create or replace function public.get_speaker_page(p_token uuid) returns json
language plpgsql stable security definer set search_path = public as $$
declare s speaker_pages; e events; p jsonb; g jsonb; ok jsonb; nm text; lead text; today date := (now() at time zone 'America/Denver')::date;
begin
  select * into s from speaker_pages where token = p_token;
  if s.token is null then return null; end if;
  p := speaker_person(s.event_id, s.person_id);
  if p is null then return null; end if;
  select * into e from events where id = s.event_id;
  select data into g from event_guides where event_id = s.event_id;
  -- Everyone who's confirmed, in speaking order.
  select coalesce(jsonb_agg(x->>'id' order by n), '[]'::jsonb) into ok
    from jsonb_array_elements(g->'people') with ordinality t(x, n) where x->>'status' = 'confirmed';
  nm := lower(btrim(concat_ws(' ', nullif(p->>'first', ''), nullif(p->>'last', ''))));
  lead := lower(coalesce(g->>'lead', ''));
  return json_build_object(
    'title', e.title, 'date', e.date, 'start', e.start_time, 'end', e.end_time, 'loc', e.loc, 'cat', e.cat, 'dress', e.dress_code, 'dress_note', e.dress_note,
    'first', p->>'first', 'name', btrim(concat_ws(' ', nullif(p->>'first', ''), nullif(p->>'last', ''))), 'job', p->>'title', 'company', p->>'company',
    'talk', g->'talk', 'target', g->'target', 'sched', g->'sched', 'n', jsonb_array_length(ok),
    'pos', (select n from jsonb_array_elements_text(ok) with ordinality t(x, n) where x = s.person_id limit 1),
    'due', s.due, 'info', s.info, 'headshot', s.headshot_path <> '', 'slides', s.slides_name, 'can_edit', e.date >= today,
    'contact', (select json_build_object('name', coalesce(nullif(btrim(concat_ws(' ', m.first, m.last)), ''), o.name), 'email', lead)
      from officer_profiles o left join members m on m.email = o.email where o.email = lead),
    'questions', case when e.date - today <= 7 then (select coalesce(json_agg(q.question order by q.created_at), '[]') from event_questions q
      where q.event_id = e.id and q.starred and (jsonb_array_length(ok) < 2 or cardinality(q.speakers) = 0
        or exists (select 1 from unnest(q.speakers) u where lower(btrim(u)) = nm))) end);
end $$;
revoke execute on function public.get_speaker_page(uuid) from public;
grant execute on function public.get_speaker_page(uuid) to anon, authenticated;

-- Saves what they've filled in so far. Everything is optional, so they can send some now and the rest later.
-- headshot and slides are the paths of files they just uploaded; '' removes one, and leaving it out keeps what's there.
create or replace function public.save_speaker_page(p_token uuid, p jsonb) returns text
language plpgsql security definer set search_path = public as $$
declare s speaker_pages; h text; sl text; nm text; link text; deck text;
begin
  select * into s from speaker_pages where token = p_token for update;
  if s.token is null or speaker_person(s.event_id, s.person_id) is null then return 'err:gone'; end if;
  if not exists (select 1 from events where id = s.event_id and date >= (now() at time zone 'America/Denver')::date) then return 'err:over'; end if;
  if p is null or jsonb_typeof(p) <> 'object' then return 'err:bad'; end if;
  nm := left(btrim(regexp_replace(coalesce(p->>'name', ''), '\s+', ' ', 'g')), 120);
  if nm = '' then return 'err:name'; end if;
  link := btrim(coalesce(p->>'linkedin', '')); if link <> '' and (char_length(link) > 300 or link !~* '^https?://[^\s]+$') then return 'err:link'; end if;
  deck := btrim(coalesce(p->>'slides_link', '')); if deck <> '' and (char_length(deck) > 1000 or deck !~* '^https?://[^\s]+$') then return 'err:link'; end if;
  h := case when p ? 'headshot' then coalesce(p->>'headshot', '') else s.headshot_path end;
  sl := case when p ? 'slides' then coalesce(p->>'slides', '') else s.slides_path end;
  if h <> s.headshot_path and h <> '' and (h not like p_token::text || '/headshot-%' or not exists (select 1 from storage.objects where bucket_id = 'speaker-files' and name = h)) then return 'err:file'; end if;
  if sl <> s.slides_path and sl <> '' and (sl not like p_token::text || '/slides-%' or not exists (select 1 from storage.objects where bucket_id = 'speaker-files' and name = sl)) then return 'err:file'; end if;
  update speaker_pages set headshot_path = h, slides_path = sl,
    slides_name = case when sl = '' then '' when p ? 'slides' then left(btrim(coalesce(p->>'slides_name', 'Slides')), 200) else slides_name end,
    info = jsonb_build_object('name', nm, 'title', left(btrim(coalesce(p->>'title', '')), 100), 'company', left(btrim(coalesce(p->>'company', '')), 100),
      'bio', left(btrim(coalesce(p->>'bio', '')), 1500), 'linkedin', link, 'linkedin_ok', case when p->>'linkedin_ok' in ('yes', 'no') then p->>'linkedin_ok' else '' end,
      'needs', left(btrim(coalesce(p->>'needs', '')), 600), 'needs_none', coalesce(p->>'needs_none', '') = 'true',
      'photos', case when p->>'photos' in ('yes', 'no') then p->>'photos' else '' end, 'record', case when p->>'record' in ('yes', 'no') then p->>'record' else '' end,
      'topic', left(btrim(coalesce(p->>'topic', '')), 600), 'slides_link', deck, 'slides_none', coalesce(p->>'slides_none', '') = 'true',
      'room', left(btrim(coalesce(p->>'room', '')), 600)),
    filled_at = now() where token = p_token;
  return 'ok';
end $$;
revoke execute on function public.save_speaker_page(uuid, jsonb) from public;
grant execute on function public.save_speaker_page(uuid, jsonb) to anon, authenticated;

-- ---------- Officers: put their name, title, company, bio, and headshot on the event page ----------
create or replace function public.show_speaker_page(p_token uuid, p_photo text) returns text
language plpgsql security definer set search_path = public as $$
declare s speaker_pages; p jsonb; was text; nm text; sp jsonb;
begin
  if not public.is_officer() then return 'err:notofficer'; end if;
  select * into s from speaker_pages where token = p_token for update;
  if s.token is null then return 'err:gone'; end if;
  p := speaker_person(s.event_id, s.person_id);
  if p is null then return 'err:gone'; end if;
  nm := coalesce(s.info->>'name', ''); if nm = '' then return 'err:empty'; end if;
  if coalesce(p_photo, '') <> '' and p_photo !~ '^https://[^/\s]+/storage/v1/object/public/speaker-photos/[0-9a-f-]{36}\.jpg$' then return 'err:photo'; end if;
  was := btrim(concat_ws(' ', nullif(p->>'first', ''), nullif(p->>'last', '')));
  if guide_sync_speakers(s.event_id) <> 'ok' then return 'err:state'; end if;   -- makes sure they're on the event
  -- Their entry on the event, with the new name, bio, and photo. Anything they left blank stays as it was.
  select coalesce(jsonb_agg(case when x->>'name' = was
      then (x - 'photo') || jsonb_build_object('name', nm, 'title', coalesce(nullif(s.info->>'title', ''), x->>'title', ''), 'company', coalesce(nullif(s.info->>'company', ''), x->>'company', ''), 'bio', coalesce(nullif(s.info->>'bio', ''), x->>'bio', '')) || case when coalesce(p_photo, '') <> '' then jsonb_build_object('photo', p_photo) else '{}'::jsonb end
      else x end order by n), '[]'::jsonb) into sp
    from events e, jsonb_array_elements(e.speakers) with ordinality t(x, n) where e.id = s.event_id;
  update events set speakers = sp where id = s.event_id;
  -- The guide's list, so emails, the flyer, and the name cards match.
  update event_guides g set data = jsonb_set(g.data, '{people}', (select jsonb_agg(case when x->>'id' = s.person_id
      then x || jsonb_build_object('title', coalesce(nullif(s.info->>'title', ''), x->>'title', ''), 'company', coalesce(nullif(s.info->>'company', ''), x->>'company', ''))
        || case when was = nm then '{}'::jsonb else jsonb_build_object('first', split_part(nm, ' ', 1), 'last', btrim(substr(nm, length(split_part(nm, ' ', 1)) + 1))) end else x end order by n)
      from jsonb_array_elements(g.data->'people') with ordinality t(x, n))), updated_at = now() where g.event_id = s.event_id;
  -- Questions already sent to them stay theirs.
  if was <> nm then update event_questions set speakers = array_replace(speakers, was, nm) where event_id = s.event_id and was = any(speakers); end if;
  update speaker_pages set shown = jsonb_build_object('name', nm, 'title', s.info->>'title', 'company', s.info->>'company', 'bio', s.info->>'bio', 'headshot', s.headshot_path, 'photo', coalesce(p_photo, '')) where token = p_token;
  return 'ok';
end $$;
revoke execute on function public.show_speaker_page(uuid, text) from public, anon;
grant execute on function public.show_speaker_page(uuid, text) to authenticated;
