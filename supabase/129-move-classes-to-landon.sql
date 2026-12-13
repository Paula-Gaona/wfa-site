-- Even out the spring class visit load: MGMT 3450 and ECON 2010 move from Liliams to Landon.
-- Only rows Liliams still holds are moved, so nothing claimed by someone else changes.
update public.visit_leads set owner = 'landonbender17@gmail.com', updated_at = now()
where owner = '11038449@uvu.edu'
  and lower(btrim(name)) in ('cenk caliskan', 'mohsen hamidi', 'alicia hatfield', 'phillip witt', 'jennifer adams', 'andre oliveira');
