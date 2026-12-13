-- Even out the spring class visit load by moving whole classes.
-- Each update only moves rows the current officer still holds, so nothing claimed by someone else changes.

-- MGMT 3450: Liliams to Landon
update public.visit_leads set owner = 'landonbender17@gmail.com', updated_at = now()
where owner = '11038449@uvu.edu' and lower(btrim(name)) in ('cenk caliskan', 'mohsen hamidi', 'alicia hatfield', 'phillip witt');

-- MGMT 4860: Aaron to Landon
update public.visit_leads set owner = 'landonbender17@gmail.com', updated_at = now()
where owner = 'bostark23@gmail.com' and lower(btrim(name)) in ('jason hill', 'douglas miller', 'patrick milligan', 'tammy parker', 'jim phipps');

-- ECON 2010: Liliams to Aaron
update public.visit_leads set owner = 'bostark23@gmail.com', updated_at = now()
where owner = '11038449@uvu.edu' and lower(btrim(name)) in ('jennifer adams', 'andre oliveira');
