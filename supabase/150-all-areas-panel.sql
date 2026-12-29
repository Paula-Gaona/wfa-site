-- WFA update: a panel can be marked "Covers every area of finance" (like a Careers in Finance panel).
-- My roadmap points members who aren't sure which career they want to the next event that has it.
-- Paste into Supabase -> SQL Editor -> New query, then Run. Safe to run again.

alter table public.events add column if not exists all_areas boolean not null default false;
notify pgrst, 'reload schema';

-- Check: should show one row with all_areas_ready = true.
select exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'events' and column_name = 'all_areas') as all_areas_ready;
