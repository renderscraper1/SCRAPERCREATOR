-- Durable, factual project continuity for SCRAPERCREATOR.
-- This stores operational context only; never private reasoning or credentials.

create schema if not exists private authorization postgres;
revoke all on schema private from public, anon, authenticated;
grant usage on schema private to service_role;

create table if not exists private.project_memory (
  project_key text primary key,
  schema_version integer not null default 1 check (schema_version >= 1),
  summary text not null,
  architecture jsonb not null default '{}'::jsonb,
  current_state jsonb not null default '{}'::jsonb,
  decisions jsonb not null default '[]'::jsonb,
  next_steps jsonb not null default '[]'::jsonb,
  guardrails jsonb not null default '[]'::jsonb,
  verified_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

alter table private.project_memory enable row level security;
revoke all on private.project_memory from public, anon, authenticated;
grant select, insert, update, delete on private.project_memory to service_role;

create table if not exists private.project_work_log (
  id bigint generated always as identity primary key,
  event_at timestamptz not null default now(),
  event_type text not null check (
    event_type in ('audit','decision','implementation','verification','incident','metric_snapshot')
  ),
  title text not null,
  details jsonb not null default '{}'::jsonb,
  verification_status text not null default 'unverified' check (
    verification_status in ('unverified','verified','failed','not_applicable')
  ),
  related_files text[] not null default '{}'::text[],
  related_migrations text[] not null default '{}'::text[],
  deployment_versions jsonb not null default '{}'::jsonb
);

create index if not exists project_work_log_event_at_idx
  on private.project_work_log (event_at desc);
create index if not exists project_work_log_event_type_idx
  on private.project_work_log (event_type, event_at desc);

alter table private.project_work_log enable row level security;
revoke all on private.project_work_log from public, anon, authenticated;
grant select, insert, update, delete on private.project_work_log to service_role;

comment on schema private is
  'Private operational data; not exposed through the Supabase Data API by default.';
comment on table private.project_memory is
  'Durable, factual project brief for continuity across ChatGPT sessions. Does not store private reasoning or secrets.';
comment on table private.project_work_log is
  'Operational audit trail for decisions, changes, test results, and verified project snapshots.';
