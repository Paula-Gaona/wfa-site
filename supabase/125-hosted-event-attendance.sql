-- WFA update: attendance for events another organization runs can be added from here (the SQL Editor).
-- The site still has no check-in for those events; this only lets an admin load the host's check-in list
-- so members get their points. Also marks the members on the Real Estate Career Fair's door list (Dec 2, 2026).
-- Run once in Supabase -> SQL Editor. Safe to run again (for example after more of those students join).

create or replace function public.checkin_mode_guard() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then return new; end if;   -- run from the SQL Editor, not by someone on the site
  if exists (select 1 from events e where e.id = new.event_id and (e.reg_mode = 'link' or coalesce(e.host, '') <> '')) then
    raise exception 'This event is run by another organization, so there''s no WFA check-in.';
  end if;
  return new;
end $$;

-- Real Estate Career Fair: matches by UVID, so students who aren't members are skipped.
insert into public.attendance (event_id, email)
select 'c50cdaa9-2b68-467c-901d-82434f273bb1', m.email
from public.members m
where m.uvuid in ('10968251','11030615','10893003','11075265','10931858','11118157','11136127','11089558','10911865','10962316','11134615','11016365','10951118','10958498','11036773','10811387','10827968','10961802','11058790','10995914','10863402','11075707','10799931','10911990','10928154','11106860','10928499','10937772','10957846','11126776','10770263','10968863','11102195','10927021','10946933','11030678','10564077','10992605','10894849','11062178','10829061','11023957','10969441','10979003','10874677','10976792','10786316','11053776','10959132','10791324','10998503','10755585','10974041','10981891','10979351')
  and not exists (select 1 from public.attendance a where a.event_id = 'c50cdaa9-2b68-467c-901d-82434f273bb1' and lower(a.email) = lower(m.email));
