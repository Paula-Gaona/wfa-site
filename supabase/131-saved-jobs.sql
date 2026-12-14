-- Saved jobs: each account keeps its own list of openings from the Jobs page. Nobody else can read it, officers and
-- admins included. A saved row goes away with its listing when the listing is deleted.
-- Run once in Supabase -> SQL Editor. Safe to run again.

create table if not exists public.saved_jobs (
  email text not null default public.jwt_email(),
  job_id uuid not null references public.job_postings(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (email, job_id)
);
alter table public.saved_jobs enable row level security;

drop policy if exists "own saved jobs: read" on public.saved_jobs;
create policy "own saved jobs: read" on public.saved_jobs for select to authenticated using (email = public.jwt_email());
drop policy if exists "own saved jobs: add" on public.saved_jobs;
create policy "own saved jobs: add" on public.saved_jobs for insert to authenticated with check (email = public.jwt_email());
drop policy if exists "own saved jobs: remove" on public.saved_jobs;
create policy "own saved jobs: remove" on public.saved_jobs for delete to authenticated using (email = public.jwt_email());

grant select, insert, delete on public.saved_jobs to authenticated;
