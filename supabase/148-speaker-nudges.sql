-- WFA update: automatic reminders for speakers and panelists. The working day after their bio and headshot were due, they
-- get one email listing what's still missing, with the officer running the event copied. Speakers (not panelists) who
-- haven't sent slides or ticked "I'm not using slides" get one gentle reminder after the slides date.
-- These two columns remember that each reminder went out, so it's only ever sent once.
-- Run once in Supabase -> SQL Editor, after 147. Safe to run again. Then deploy the auto-emails function.

alter table public.speaker_pages add column if not exists nudged_at timestamptz;
alter table public.speaker_pages add column if not exists slides_nudged_at timestamptz;

-- Check it worked: this should list both new columns.
select column_name from information_schema.columns
where table_schema = 'public' and table_name = 'speaker_pages' and column_name in ('nudged_at', 'slides_nudged_at');
