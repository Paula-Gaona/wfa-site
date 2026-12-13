-- Leadership's own wording for the class visit outreach emails. A row replaces the built-in text for that template;
-- no row means the built-in text is used. Officers read; presidents, vice presidents, advisors, and admins change.
create table if not exists public.visit_templates (
  key text primary key check (key in ('early', 'later', 'other', 'online')),
  subject text not null default '',
  body text not null default '',
  updated_by text,
  updated_at timestamptz not null default now()
);
alter table public.visit_templates enable row level security;
drop policy if exists "officers read visit templates" on public.visit_templates;
create policy "officers read visit templates" on public.visit_templates for select using (public.is_officer());
drop policy if exists "leaders add visit templates" on public.visit_templates;
create policy "leaders add visit templates" on public.visit_templates for insert with check (public.is_leader());
drop policy if exists "leaders change visit templates" on public.visit_templates;
create policy "leaders change visit templates" on public.visit_templates for update using (public.is_leader()) with check (public.is_leader());
drop policy if exists "leaders remove visit templates" on public.visit_templates;
create policy "leaders remove visit templates" on public.visit_templates for delete using (public.is_leader());
grant select, insert, update, delete on public.visit_templates to authenticated, service_role;
