-- SCRAPERCREATOR worker shard bootstrap v1.
-- Derived from the production migration sequence, with all cron scheduling and coordinator-only/global-state migrations excluded.
-- Apply only to newly-created empty worker projects. Do not apply to the coordinator.


-- ===== SOURCE 20261219064400_universal_product_extractor_core.sql =====
-- Core schema for Universal Product Extractor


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


-- ===== SOURCE 20261219064704_universal_extractor_ai_budget_and_recovery.sql =====
-- Token budget, crash recovery and scheduled queue worker
create table if not exists public.gemini_daily_budget (
  usage_date date primary key default current_date,
  input_tokens_reserved bigint not null default 0,
  output_tokens_reserved bigint not null default 0,
  requests_reserved integer not null default 0,
  updated_at timestamptz not null default now()
);

create or replace function public.reserve_gemini_daily_budget(
  p_input_tokens integer,
  p_output_tokens integer,
  p_daily_input_budget integer,
  p_daily_output_budget integer
) returns boolean
language plpgsql
security definer
set search_path = public
as $$
declare rows_updated integer;
begin
  if p_input_tokens <= 0 or p_output_tokens <= 0 or
     p_daily_input_budget <= 0 or p_daily_output_budget <= 0 then
    return false;
  end if;
  insert into public.gemini_daily_budget(
    usage_date,input_tokens_reserved,output_tokens_reserved,requests_reserved
  ) values (current_date,p_input_tokens,p_output_tokens,1)
  on conflict (usage_date) do update set
    input_tokens_reserved=gemini_daily_budget.input_tokens_reserved+excluded.input_tokens_reserved,
    output_tokens_reserved=gemini_daily_budget.output_tokens_reserved+excluded.output_tokens_reserved,
    requests_reserved=gemini_daily_budget.requests_reserved+1,
    updated_at=now()
  where gemini_daily_budget.input_tokens_reserved+excluded.input_tokens_reserved<=p_daily_input_budget
    and gemini_daily_budget.output_tokens_reserved+excluded.output_tokens_reserved<=p_daily_output_budget;
  get diagnostics rows_updated=row_count;
  return rows_updated>0;
end;
$$;

create or replace function public.claim_product_extraction_jobs(p_limit integer default 2)
returns setof public.product_extraction_queue
language plpgsql
security definer
set search_path = public
as $$
begin
  update public.product_extraction_queue
  set status='pending',locked_at=null,updated_at=now(),
      next_attempt_at=now()+interval '1 minute',
      last_error=coalesce(last_error,'worker_lease_expired')
  where status='processing' and locked_at<now()-interval '10 minutes';

  return query
  with picked as (
    select q.id from public.product_extraction_queue q
    where q.status='pending' and q.next_attempt_at<=now() and q.attempts<q.max_attempts
    order by q.created_at for update skip locked
    limit greatest(1,least(coalesce(p_limit,2),5))
  )
  update public.product_extraction_queue q
  set status='processing',attempts=q.attempts+1,locked_at=now(),updated_at=now()
  from picked where q.id=picked.id
  returning q.*;
end;
$$;

alter table public.gemini_daily_budget enable row level security;
revoke all on public.gemini_daily_budget from anon,authenticated;
grant all on public.gemini_daily_budget to service_role;
revoke all on function public.reserve_gemini_daily_budget(integer,integer,integer,integer) from public,anon,authenticated;
grant execute on function public.reserve_gemini_daily_budget(integer,integer,integer,integer) to service_role;

do $$
begin
  if not exists (
    select 1 from vault.decrypted_secrets
    where name='universal_product_extractor_worker'
  ) then
    perform vault.create_secret(
      encode(extensions.gen_random_bytes(32),'hex'),
      'universal_product_extractor_worker',
      'Private bearer token for the Universal Product Extractor scheduled worker'
    );
  end if;
end
$$;

-- Worker cron schedule intentionally omitted; coordinator owns dispatch.


-- ===== SOURCE 20261219064720_fix_gemini_daily_budget_reservation.sql =====
-- Idempotent correction matching the migration already applied to Supabase.

create or replace function public.reserve_gemini_daily_budget(
  p_input_tokens integer,
  p_output_tokens integer,
  p_daily_input_budget integer,
  p_daily_output_budget integer
) returns boolean
language plpgsql
security definer
set search_path = public
as $$
declare rows_updated integer;
begin
  if p_input_tokens <= 0 or p_output_tokens <= 0 or
     p_daily_input_budget <= 0 or p_daily_output_budget <= 0 then
    return false;
  end if;
  insert into public.gemini_daily_budget(
    usage_date,input_tokens_reserved,output_tokens_reserved,requests_reserved
  ) values (current_date,p_input_tokens,p_output_tokens,1)
  on conflict (usage_date) do update set
    input_tokens_reserved=gemini_daily_budget.input_tokens_reserved+excluded.input_tokens_reserved,
    output_tokens_reserved=gemini_daily_budget.output_tokens_reserved+excluded.output_tokens_reserved,
    requests_reserved=gemini_daily_budget.requests_reserved+1,
    updated_at=now()
  where gemini_daily_budget.input_tokens_reserved+excluded.input_tokens_reserved<=p_daily_input_budget
    and gemini_daily_budget.output_tokens_reserved+excluded.output_tokens_reserved<=p_daily_output_budget;
  get diagnostics rows_updated=row_count;
  return rows_updated>0;
end;
$$;


-- ===== SOURCE 20261219065118_site_profile_observations.sql =====
create or replace function public.record_site_profile_observation(
  p_domain text,
  p_platform text,
  p_evidence jsonb
) returns boolean
language plpgsql
security definer
set search_path = public
as $$
declare
  evidence_locations jsonb;
  has_verified_ean boolean;
begin
  if p_domain is null or p_domain = '' then return false; end if;
  select coalesce(jsonb_agg(distinct value->>'method'), '[]'::jsonb)
    into evidence_locations
  from jsonb_each(coalesce(p_evidence, '{}'::jsonb))
  where value ? 'method';

  has_verified_ean := coalesce(p_evidence ? 'ean', false);

  insert into public.site_profiles(
    domain, platform, verified_urls, ean_locations, hints, updated_at
  ) values (
    lower(p_domain),
    coalesce(nullif(p_platform, ''), 'A medida / Otro'),
    case when has_verified_ean then 1 else 0 end,
    evidence_locations,
    jsonb_build_object(
      'last_fields_observed', coalesce(p_evidence, '{}'::jsonb),
      'last_observed_at', now()
    ),
    now()
  )
  on conflict(domain) do update set
    platform = case
      when excluded.platform <> 'A medida / Otro' then excluded.platform
      else site_profiles.platform
    end,
    verified_urls = site_profiles.verified_urls + excluded.verified_urls,
    ean_locations = (
      select coalesce(jsonb_agg(to_jsonb(v) order by v), '[]'::jsonb)
      from (
        select distinct value as v
        from jsonb_array_elements_text(site_profiles.ean_locations || excluded.ean_locations)
      ) locations
    ),
    hints = site_profiles.hints || excluded.hints,
    updated_at = now();

  return true;
end;
$$;

revoke all on function public.record_site_profile_observation(text,text,jsonb) from public, anon, authenticated;
grant execute on function public.record_site_profile_observation(text,text,jsonb) to service_role;


-- ===== SOURCE 20261219071500_site_catalog_discovery.sql =====
-- Site catalog discovery: category filtering, pagination and product URL discovery.
create table if not exists public.site_crawl_jobs (
  domain text primary key,
  start_url text not null,
  status text not null default 'pending'
    check (status in ('pending','processing','completed','blocked','failed')),
  attempts integer not null default 0,
  max_attempts integer not null default 4,
  next_attempt_at timestamptz not null default now(),
  locked_at timestamptz,
  pages_scanned integer not null default 0,
  categories_found integer not null default 0,
  product_urls_found integer not null default 0,
  last_error text,
  last_scanned_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table if not exists public.site_categories (
  id uuid primary key default gen_random_uuid(),
  domain text not null,
  canonical_url text not null,
  name text not null,
  parent_url text,
  pagination_strategy jsonb not null default '{}'::jsonb,
  pages_seen integer not null default 0,
  product_urls_discovered integer not null default 0,
  confidence numeric(5,4) not null default 0,
  signals jsonb not null default '{}'::jsonb,
  first_seen_at timestamptz not null default now(),
  last_crawled_at timestamptz,
  updated_at timestamptz not null default now(),
  unique(domain, canonical_url)
);
create index if not exists site_categories_domain_idx
  on public.site_categories(domain);

create table if not exists public.site_category_pages (
  id uuid primary key default gen_random_uuid(),
  domain text not null,
  category_url text not null,
  page_url text not null,
  normalized_url text not null,
  page_number integer not null default 1,
  category_id uuid references public.site_categories(id) on delete set null,
  status text not null default 'pending'
    check (status in ('pending','processing','completed','ignored','failed')),
  attempts integer not null default 0,
  max_attempts integer not null default 4,
  next_attempt_at timestamptz not null default now(),
  locked_at timestamptz,
  last_error text,
  discovered_from text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique(domain, normalized_url)
);
create index if not exists site_category_pages_ready_idx
  on public.site_category_pages(status, next_attempt_at, created_at);
create index if not exists site_category_pages_category_idx
  on public.site_category_pages(category_id, page_number);

create table if not exists public.site_crawl_candidates (
  id uuid primary key default gen_random_uuid(),
  domain text not null,
  url text not null,
  normalized_url text not null,
  title text,
  discovered_from text,
  candidate_type text not null default 'unknown'
    check (candidate_type in ('category','product','promo','utility','unknown','pagination')),
  status text not null default 'pending'
    check (status in ('pending','accepted','rejected','duplicate','queued')),
  score numeric(5,4) not null default 0,
  reason text,
  evidence jsonb not null default '{}'::jsonb,
  first_seen_at timestamptz not null default now(),
  last_seen_at timestamptz not null default now(),
  unique(domain, normalized_url)
);
create index if not exists site_crawl_candidates_domain_idx
  on public.site_crawl_candidates(domain, status);

create or replace function public.claim_site_crawl_jobs(p_limit integer default 1)
returns setof public.site_crawl_jobs
language plpgsql
security definer
set search_path = public
as $$
begin
  return query
  with picked as (
    select j.domain
    from public.site_crawl_jobs j
    where (
      (j.status = 'pending' and j.next_attempt_at <= now())
      or (j.status = 'processing' and j.locked_at < now() - interval '20 minutes')
    )
    and j.attempts < j.max_attempts
    order by j.next_attempt_at, j.created_at
    for update skip locked
    limit greatest(1, least(coalesce(p_limit,1),3))
  )
  update public.site_crawl_jobs j
  set status='processing', attempts=j.attempts+1, locked_at=now(), updated_at=now()
  from picked where j.domain=picked.domain
  returning j.*;
end;
$$;

create or replace function public.claim_site_category_pages(p_limit integer default 2)
returns setof public.site_category_pages
language plpgsql
security definer
set search_path = public
as $$
begin
  return query
  with picked as (
    select p.id
    from public.site_category_pages p
    where (
      (p.status = 'pending' and p.next_attempt_at <= now())
      or (p.status = 'processing' and p.locked_at < now() - interval '15 minutes')
    )
    and p.attempts < p.max_attempts
    order by p.next_attempt_at, p.created_at
    for update skip locked
    limit greatest(1, least(coalesce(p_limit,2),5))
  )
  update public.site_category_pages p
  set status='processing', attempts=p.attempts+1, locked_at=now(), updated_at=now()
  from picked where p.id=picked.id
  returning p.*;
end;
$$;

insert into public.site_crawl_jobs(domain, start_url)
select
  lower(regexp_replace(trim(domain), '^www\.', '')),
  'https://' || lower(regexp_replace(trim(domain), '^www\.', '')) || '/'
from public.site_profiles
where domain is not null and trim(domain) <> ''
on conflict(domain) do nothing;

alter table public.site_crawl_jobs enable row level security;
alter table public.site_categories enable row level security;
alter table public.site_category_pages enable row level security;
alter table public.site_crawl_candidates enable row level security;

revoke all on public.site_crawl_jobs, public.site_categories, public.site_category_pages, public.site_crawl_candidates from anon, authenticated;
grant all on public.site_crawl_jobs, public.site_categories, public.site_category_pages, public.site_crawl_candidates to service_role;

revoke all on function public.claim_site_crawl_jobs(integer) from public, anon, authenticated;
revoke all on function public.claim_site_category_pages(integer) from public, anon, authenticated;
grant execute on function public.claim_site_crawl_jobs(integer) to service_role;
grant execute on function public.claim_site_category_pages(integer) to service_role;


-- ===== SOURCE 20261219073500_site_catalog_profiles.sql =====
-- Persist per-domain public catalog adapters and learned listing behavior.
create table if not exists public.site_catalog_profiles (
  domain text primary key,
  platform text not null default 'unknown',
  adapter text not null default 'html',
  api_verified boolean not null default false,
  api_strategy jsonb not null default '{}'::jsonb,
  pagination_strategy jsonb not null default '{}'::jsonb,
  categories_discovered integer not null default 0,
  product_urls_discovered integer not null default 0,
  confidence numeric(5,4) not null default 0,
  evidence jsonb not null default '{}'::jsonb,
  last_tested_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create index if not exists site_catalog_profiles_adapter_idx
  on public.site_catalog_profiles(adapter, api_verified);

alter table public.site_catalog_profiles enable row level security;
revoke all on public.site_catalog_profiles from anon, authenticated;
grant all on public.site_catalog_profiles to service_role;
