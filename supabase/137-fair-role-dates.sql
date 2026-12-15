-- Career fair registration: each role says whether it's ongoing or has set dates (like "May to August 2027"). This replaces
-- the question about when the firm hires, so hiring_when and hiring_dates (135) aren't used by the form anymore.
-- Run once in Supabase -> SQL Editor, after 136. Safe to run again.

-- The roles, cleaned up: [{title, type, length: 'ongoing' | 'dates' | '', dates, link}]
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
        'link', case when char_length(j->>'link') <= 500 and j->>'link' ~* '^https?://[^\s]+$' then j->>'link' else '' end));
    end if;
  end loop;
  return res;
end $$;

-- The roles line of the contact's note. A role without this answer reads the same as it did before.
create or replace function public.fair_jobs_note(p jsonb) returns text
language sql immutable set search_path = public as $$
  select coalesce((select E'\nRoles: ' || string_agg((x->>'title') || ' (' || (x->>'type')
      || case x->>'length' when 'ongoing' then ', ongoing' when 'dates' then ', ' || (x->>'dates') else '' end || ')', ', ' order by n)
    from jsonb_array_elements(p) with ordinality t(x, n)), '');
$$;
