-- Core schema for Universal Product Extractor
create extension if not exists pg_cron;
create extension if not exists pg_net with schema extensions;

create table if not exists public.site_profiles (
  domain text primary key,
  platform text not null default 'A medida / Otro',
  verified_urls integer not null default 0,
  ean_locations jsonb not null default '[]'::jsonb,
  hints jsonb not null default '{}'::jsonb,
  updated_at timestamptz not null default now()
);

create table if not exists public.product_extractions (
  id uuid primary key default gen_random_uuid(),
  url text not null unique,
  domain text not null,
  platform text,
  ean text,
  ean_verified boolean not null default false,
  name text,
  brand text,
  category text,
  subcategory text,
  image_url text,
  price numeric(14,4),
  currency text,
  status text not null default 'partial' check (status in ('complete','partial','failed')),
  confidence numeric(5,4) not null default 0,
  evidence jsonb not null default '{}'::jsonb,
  ai_used boolean not null default false,
  ai_model text,
  ai_input_tokens integer not null default 0,
  ai_output_tokens integer not null default 0,
  last_error text,
  fetched_at timestamptz not null default now(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create index if not exists product_extractions_domain_idx on public.product_extractions(domain);
create index if not exists product_extractions_ean_idx on public.product_extractions(ean) where ean is not null;
create index if not exists product_extractions_status_idx on public.product_extractions(status);
create index if not exists site_profiles_platform_idx on public.site_profiles(platform);

create table if not exists public.product_extraction_runs (
  id bigint generated always as identity primary key,
  url text not null,
  domain text not null,
  status text not null,
  platform text,
  ai_used boolean not null default false,
  ai_model text,
  ai_input_tokens integer not null default 0,
  ai_output_tokens integer not null default 0,
  duration_ms integer,
  error_code text,
  created_at timestamptz not null default now()
);
create index if not exists product_extraction_runs_created_idx on public.product_extraction_runs(created_at desc);
create index if not exists product_extraction_runs_domain_idx on public.product_extraction_runs(domain);

create table if not exists public.product_extraction_queue (
  id uuid primary key default gen_random_uuid(),
  url text not null unique,
  status text not null default 'pending' check (status in ('pending','processing','completed','failed')),
  attempts integer not null default 0,
  max_attempts integer not null default 5,
  next_attempt_at timestamptz not null default now(),
  locked_at timestamptz,
  last_error text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index if not exists product_extraction_queue_ready_idx
  on public.product_extraction_queue(status, next_attempt_at, created_at);

create or replace function public.claim_product_extraction_jobs(p_limit integer default 2)
returns setof public.product_extraction_queue
language plpgsql
security definer
set search_path = public
as $$
begin
  return query
  with picked as (
    select q.id from public.product_extraction_queue q
    where q.status = 'pending' and q.next_attempt_at <= now() and q.attempts < q.max_attempts
    order by q.created_at for update skip locked
    limit greatest(1, least(coalesce(p_limit,2),5))
  )
  update public.product_extraction_queue q
  set status='processing', attempts=q.attempts+1, locked_at=now(), updated_at=now()
  from picked where q.id=picked.id
  returning q.*;
end;
$$;

create or replace function public.verify_extractor_worker_token(p_token text)
returns boolean
language sql
security definer
set search_path = ''
as $$
  select coalesce(
    p_token is not null and p_token <> ''
    and exists (
      select 1 from vault.decrypted_secrets s
      where s.name='universal_product_extractor_worker'
        and s.decrypted_secret=p_token
    ), false
  );
$$;

alter table public.site_profiles enable row level security;
alter table public.product_extractions enable row level security;
alter table public.product_extraction_runs enable row level security;
alter table public.product_extraction_queue enable row level security;

revoke all on public.site_profiles, public.product_extractions, public.product_extraction_runs, public.product_extraction_queue from anon, authenticated;
grant all on public.site_profiles, public.product_extractions, public.product_extraction_runs, public.product_extraction_queue to service_role;
revoke all on function public.claim_product_extraction_jobs(integer) from public,anon,authenticated;
revoke all on function public.verify_extractor_worker_token(text) from public,anon,authenticated;
grant execute on function public.claim_product_extraction_jobs(integer) to service_role;
grant execute on function public.verify_extractor_worker_token(text) to service_role;
