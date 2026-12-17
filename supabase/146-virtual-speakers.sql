-- WFA update: speakers at virtual events. Their private page now has the link to join the call.
-- Run once in Supabase -> SQL Editor, after 143. Safe to run again.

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
    'title', e.title, 'date', e.date, 'start', e.start_time, 'end', e.end_time, 'loc', e.loc, 'virtual', e.is_virtual,
    'join_url', case when e.is_virtual and e.date >= today then (select l.url from event_links l where l.event_id = e.id) end, 'cat', e.cat, 'dress', e.dress_code, 'dress_note', e.dress_note,
    'first', p->>'first', 'name', btrim(concat_ws(' ', nullif(p->>'first', ''), nullif(p->>'last', ''))), 'job', p->>'title', 'company', p->>'company',
    'topics', g->'topics', 'outline', g->'outline', 'hostqs', g->'hostqs', 'talk', g->'talk', 'target', g->'target', 'sched', g->'sched', 'n', jsonb_array_length(ok),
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

-- Should show: true
select pg_get_functiondef('public.get_speaker_page(uuid)'::regprocedure) like '%join_url%' as ready;
