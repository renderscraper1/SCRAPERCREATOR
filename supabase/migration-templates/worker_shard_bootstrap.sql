-- SCRAPERCREATOR worker shard bootstrap v1.
-- Derived from the production migration sequence, with all cron scheduling and coordinator-only/global-state migrations excluded.
-- Apply only to newly-created empty worker projects. Do not apply to the coordinator.
CREATE SCHEMA IF NOT EXISTS extensions;
CREATE EXTENSION IF NOT EXISTS pgcrypto WITH SCHEMA extensions;
CREATE SCHEMA IF NOT EXISTS private;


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
  cluster_category_context jsonb,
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

CREATE TABLE IF NOT EXISTS private.worker_auth_tokens (
  token_hash text PRIMARY KEY CHECK (token_hash ~ '^[0-9a-f]{64}$'),
  token_name text NOT NULL DEFAULT 'extractor_worker',
  is_active boolean NOT NULL DEFAULT true,
  created_at timestamptz NOT NULL DEFAULT now(),
  last_used_at timestamptz
);
ALTER TABLE private.worker_auth_tokens ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON private.worker_auth_tokens FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON private.worker_auth_tokens TO service_role;

CREATE OR REPLACE FUNCTION public.verify_extractor_worker_token(p_token text)
RETURNS boolean
LANGUAGE sql
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT COALESCE(
    p_token IS NOT NULL AND p_token <> ''
    AND EXISTS (
      SELECT 1 FROM private.worker_auth_tokens t
      WHERE t.is_active
        AND t.token_hash = encode(extensions.digest(convert_to(p_token,'UTF8'),'sha256'),'hex')
    ),
    false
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

-- Worker auth is provisioned by the coordinator as a SHA-256 token hash; no Vault secret is generated here.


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

-- ===== SOURCE 20261219074500_product_enrichment_queue.sql =====
-- Separate deterministic product extraction from delayed AI enrichment.
create table if not exists public.product_enrichment_queue (
  id uuid primary key default gen_random_uuid(),
  url text not null unique references public.product_extractions(url) on update cascade on delete cascade,
  domain text not null,
  page_excerpt text not null default '',
  missing_fields jsonb not null default '[]'::jsonb,
  status text not null default 'pending'
    check (status in ('pending','processing','completed','failed')),
  attempts integer not null default 0,
  max_attempts integer not null default 8,
  next_attempt_at timestamptz not null default now(),
  locked_at timestamptz,
  last_error text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index if not exists product_enrichment_queue_ready_idx
  on public.product_enrichment_queue(status,next_attempt_at,created_at);

create or replace function public.claim_product_enrichment_jobs(p_limit integer default 1)
returns setof public.product_enrichment_queue
language plpgsql
security definer
set search_path = public
as $$
begin
  return query
  with picked as (
    select q.id
    from public.product_enrichment_queue q
    where (
      (q.status='pending' and q.next_attempt_at<=now())
      or (q.status='processing' and q.locked_at<now()-interval '20 minutes')
    )
    and q.attempts<q.max_attempts
    order by q.next_attempt_at,q.created_at
    for update skip locked
    limit greatest(1,least(coalesce(p_limit,1),3))
  )
  update public.product_enrichment_queue q
  set status='processing',attempts=q.attempts+1,locked_at=now(),updated_at=now()
  from picked where q.id=picked.id
  returning q.*;
end;
$$;

alter table public.product_enrichment_queue enable row level security;
revoke all on public.product_enrichment_queue from anon,authenticated;
grant all on public.product_enrichment_queue to service_role;
revoke all on function public.claim_product_enrichment_jobs(integer) from public,anon,authenticated;
grant execute on function public.claim_product_enrichment_jobs(integer) to service_role;


-- ===== SOURCE 20261219075500_site_product_queue_admission.sql =====
-- Backpressure admission: the catalog crawler stages products, extraction workers
-- admit only while the active URL queue is below a bounded high-water mark.
create or replace function public.admit_site_product_candidates(
  p_limit integer default 100,
  p_backlog_limit integer default 1000
) returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  active_backlog integer := 0;
  capacity integer := 0;
  admitted integer := 0;
begin
  perform pg_advisory_xact_lock(hashtextextended('site_product_candidate_admission', 0));

  select count(*)::integer
    into active_backlog
  from public.product_extraction_queue
  where status in ('pending','processing');

  capacity := greatest(0, least(
    coalesce(p_limit,100),
    greatest(0, coalesce(p_backlog_limit,1000) - active_backlog)
  ));

  if capacity <= 0 then
    return 0;
  end if;

  with picked as materialized (
    select c.id, c.url, c.domain
    from public.site_crawl_candidates c
    where c.candidate_type = 'product'
      and c.status = 'pending'
    order by c.first_seen_at, c.id
    for update skip locked
    limit capacity
  ),
  inserted as (
    insert into public.product_extraction_queue(
      url, status, attempts, max_attempts, next_attempt_at, locked_at, last_error, updated_at
    )
    select p.url, 'pending', 0, 5, now(), null, null, now()
    from picked p
    on conflict(url) do nothing
    returning url
  ),
  marked as (
    update public.site_crawl_candidates c
    set status = 'queued', last_seen_at = now()
    where c.id in (select id from picked)
      and exists (
        select 1 from public.product_extraction_queue q where q.url = c.url
      )
    returning c.id
  )
  select count(*)::integer into admitted from inserted;

  return admitted;
end;
$$;

revoke all on function public.admit_site_product_candidates(integer,integer) from public, anon, authenticated;
grant execute on function public.admit_site_product_candidates(integer,integer) to service_role;


-- ===== SOURCE 20261219080000_admission_finalize_and_worker_batch.sql =====
-- Fix candidate finalization to include URLs returned by the INSERT CTE,
-- then raise each existing extraction worker to five deterministic URLs/run.
create or replace function public.admit_site_product_candidates(
  p_limit integer default 100,
  p_backlog_limit integer default 1000
) returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  active_backlog integer := 0;
  capacity integer := 0;
  admitted integer := 0;
begin
  perform pg_advisory_xact_lock(hashtextextended('site_product_candidate_admission', 0));

  select count(*)::integer into active_backlog
  from public.product_extraction_queue
  where status in ('pending','processing');

  capacity := greatest(0,least(
    coalesce(p_limit,100),
    greatest(0,coalesce(p_backlog_limit,1000)-active_backlog)
  ));
  if capacity <= 0 then return 0; end if;

  with picked as materialized (
    select c.id,c.url,c.domain
    from public.site_crawl_candidates c
    where c.candidate_type='product' and c.status='pending'
    order by c.first_seen_at,c.id
    for update skip locked
    limit capacity
  ),
  inserted as (
    insert into public.product_extraction_queue(
      url,status,attempts,max_attempts,next_attempt_at,locked_at,last_error,updated_at
    )
    select p.url,'pending',0,5,now(),null,null,now()
    from picked p
    on conflict(url) do nothing
    returning url
  ),
  marked as (
    update public.site_crawl_candidates c
    set status='queued',last_seen_at=now()
    where c.id in (select id from picked)
      and (
        c.url in (select url from inserted)
        or exists(select 1 from public.product_extraction_queue q where q.url=c.url)
      )
    returning c.id
  )
  select count(*)::integer into admitted from inserted;

  return admitted;
end;
$$;

-- Worker cron schedules intentionally omitted; the coordinator owns dispatch.


-- ===== SOURCE 20261219082400_global_product_identity_catalog.sql =====
-- Global product identity: confirmed GTINs and separate provisional name/brand candidates.
-- GTIN-8 is intentionally excluded from confirmed cross-store matching until the
-- extractor records an unambiguous source field for it; generic digit captures
-- have historically truncated longer barcodes to 8 digits.

CREATE OR REPLACE FUNCTION public.normalize_product_identity(p_value text)
RETURNS text
LANGUAGE sql
IMMUTABLE
PARALLEL SAFE
SET search_path = pg_catalog, public
AS $$
  SELECT btrim(
    regexp_replace(
      regexp_replace(
        lower(translate(coalesce(p_value, ''), 'áéíóúüñ', 'aeiouun')),
        '[^a-z0-9]+', ' ', 'g'
      ),
      '[[:space:]]+', ' ', 'g'
    )
  );
$$;

CREATE OR REPLACE FUNCTION public.is_valid_global_gtin(p_code text)
RETURNS boolean
LANGUAGE plpgsql
IMMUTABLE
PARALLEL SAFE
SET search_path = pg_catalog
AS $$
DECLARE
  v_len integer;
  v_sum integer := 0;
  v_i integer;
  v_weight integer;
BEGIN
  IF p_code IS NULL OR p_code !~ '^(12|13|14)$' THEN
    RETURN false;
  END IF;

  v_len := char_length(p_code);
  FOR v_i IN 1..(v_len - 1) LOOP
    v_weight := CASE WHEN mod(v_len - v_i, 2) = 1 THEN 3 ELSE 1 END;
    v_sum := v_sum + substring(p_code FROM v_i FOR 1)::integer * v_weight;
  END LOOP;

  RETURN mod(10 - mod(v_sum, 10), 10) = right(p_code, 1)::integer;
END;
$$;

CREATE TABLE IF NOT EXISTS public.global_products (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  gtin text NOT NULL,
  name text,
  brand text,
  first_seen_at timestamptz NOT NULL DEFAULT now(),
  last_seen_at timestamptz NOT NULL DEFAULT now(),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT global_products_gtin_format_check CHECK (gtin ~ '^(12|13|14)$'),
  CONSTRAINT global_products_gtin_unique UNIQUE (gtin)
);

CREATE TABLE IF NOT EXISTS public.product_identity_candidates (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  candidate_key text NOT NULL,
  normalized_brand text NOT NULL,
  normalized_name text NOT NULL,
  sample_brand text,
  sample_name text,
  first_seen_at timestamptz NOT NULL DEFAULT now(),
  last_seen_at timestamptz NOT NULL DEFAULT now(),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT product_identity_candidates_key_unique UNIQUE (candidate_key),
  CONSTRAINT product_identity_candidates_key_check CHECK (candidate_key ~ '^[0-9a-f]{32}$')
);

ALTER TABLE public.product_extractions
  ADD COLUMN IF NOT EXISTS global_product_id uuid REFERENCES public.global_products(id) ON DELETE SET NULL,
  ADD COLUMN IF NOT EXISTS identity_candidate_id uuid REFERENCES public.product_identity_candidates(id) ON DELETE SET NULL,
  ADD COLUMN IF NOT EXISTS identity_status text NOT NULL DEFAULT 'unmatched',
  ADD COLUMN IF NOT EXISTS identity_confidence numeric NOT NULL DEFAULT 0;

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid = 'public.product_extractions'::regclass
      AND conname = 'product_extractions_identity_status_check'
  ) THEN
    ALTER TABLE public.product_extractions
      ADD CONSTRAINT product_extractions_identity_status_check
      CHECK (identity_status IN ('unmatched','gtin_confirmed','brand_name_candidate','insufficient_data'));
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid = 'public.product_extractions'::regclass
      AND conname = 'product_extractions_identity_confidence_check'
  ) THEN
    ALTER TABLE public.product_extractions
      ADD CONSTRAINT product_extractions_identity_confidence_check
      CHECK (identity_confidence >= 0 AND identity_confidence <= 1);
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid = 'public.product_extractions'::regclass
      AND conname = 'product_extractions_single_identity_link_check'
  ) THEN
    ALTER TABLE public.product_extractions
      ADD CONSTRAINT product_extractions_single_identity_link_check
      CHECK (NOT (global_product_id IS NOT NULL AND identity_candidate_id IS NOT NULL));
  END IF;
END $$;

CREATE INDEX IF NOT EXISTS product_extractions_global_product_id_idx
  ON public.product_extractions(global_product_id)
  WHERE global_product_id IS NOT NULL;

CREATE INDEX IF NOT EXISTS product_extractions_identity_candidate_id_idx
  ON public.product_extractions(identity_candidate_id)
  WHERE identity_candidate_id IS NOT NULL;

ALTER TABLE public.global_products ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.product_identity_candidates ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE public.global_products FROM PUBLIC, anon, authenticated;
REVOKE ALL ON TABLE public.product_identity_candidates FROM PUBLIC, anon, authenticated;
GRANT ALL ON TABLE public.global_products TO service_role;
GRANT ALL ON TABLE public.product_identity_candidates TO service_role;

CREATE OR REPLACE FUNCTION public.sync_product_global_identity()
RETURNS trigger
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_gtin text;
  v_global_product_id uuid;
  v_candidate_id uuid;
  v_brand_norm text;
  v_name_norm text;
  v_candidate_key text;
BEGIN
  v_gtin := NULL;
  IF coalesce(NEW.ean_verified, false)
     AND public.is_valid_global_gtin(NEW.ean) THEN
    v_gtin := NEW.ean;
  END IF;

  IF v_gtin IS NOT NULL THEN
    INSERT INTO public.global_products(gtin, name, brand)
    VALUES (v_gtin, nullif(NEW.name, ''), nullif(NEW.brand, ''))
    ON CONFLICT (gtin) DO UPDATE
      SET name = coalesce(nullif(public.global_products.name, ''), EXCLUDED.name),
          brand = coalesce(nullif(public.global_products.brand, ''), EXCLUDED.brand),
          last_seen_at = now(),
          updated_at = now()
    RETURNING id INTO v_global_product_id;

    NEW.global_product_id := v_global_product_id;
    NEW.identity_candidate_id := NULL;
    NEW.identity_status := 'gtin_confirmed';
    NEW.identity_confidence := 0.995;
    RETURN NEW;
  END IF;

  v_brand_norm := public.normalize_product_identity(NEW.brand);
  v_name_norm := public.normalize_product_identity(NEW.name);

  -- Exact normalized brand + full product name is only a provisional candidate.
  -- Numeric size/model tokens are preserved so different variants stay separate.
  IF length(v_brand_norm) >= 2 AND length(v_name_norm) >= 8 THEN
    v_candidate_key := md5(v_brand_norm || chr(31) || v_name_norm);

    INSERT INTO public.product_identity_candidates(
      candidate_key, normalized_brand, normalized_name, sample_brand, sample_name
    )
    VALUES (
      v_candidate_key, v_brand_norm, v_name_norm,
      nullif(NEW.brand, ''), nullif(NEW.name, '')
    )
    ON CONFLICT (candidate_key) DO UPDATE
      SET sample_brand = coalesce(nullif(public.product_identity_candidates.sample_brand, ''), EXCLUDED.sample_brand),
          sample_name = coalesce(nullif(public.product_identity_candidates.sample_name, ''), EXCLUDED.sample_name),
          last_seen_at = now(),
          updated_at = now()
    RETURNING id INTO v_candidate_id;

    NEW.global_product_id := NULL;
    NEW.identity_candidate_id := v_candidate_id;
    NEW.identity_status := 'brand_name_candidate';
    NEW.identity_confidence := 0.86;
    RETURN NEW;
  END IF;

  NEW.global_product_id := NULL;
  NEW.identity_candidate_id := NULL;
  NEW.identity_status := 'insufficient_data';
  NEW.identity_confidence := 0;
  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.normalize_product_identity(text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.is_valid_global_gtin(text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.sync_product_global_identity() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.normalize_product_identity(text) TO service_role;
GRANT EXECUTE ON FUNCTION public.is_valid_global_gtin(text) TO service_role;
GRANT EXECUTE ON FUNCTION public.sync_product_global_identity() TO service_role;

DROP TRIGGER IF EXISTS product_extractions_global_identity_trigger ON public.product_extractions;
CREATE TRIGGER product_extractions_global_identity_trigger
BEFORE INSERT OR UPDATE OF ean, ean_verified, name, brand
ON public.product_extractions
FOR EACH ROW
EXECUTE FUNCTION public.sync_product_global_identity();

-- Backfill the existing corpus through the same trigger used for all future writes.
UPDATE public.product_extractions
SET ean_verified = ean_verified;

COMMENT ON TABLE public.global_products IS
  'Confirmed cross-store product identities, keyed only by valid 12-14 digit GTIN.';
COMMENT ON TABLE public.product_identity_candidates IS
  'Provisional exact normalized brand+name groups; never treated as confirmed global products.';
COMMENT ON COLUMN public.product_extractions.global_product_id IS
  'Confirmed global product link derived from a verified 12-14 digit GTIN.';
COMMENT ON COLUMN public.product_extractions.identity_candidate_id IS
  'Provisional exact brand+name candidate; not a confirmed product merge.';


-- ===== SOURCE 20261219082428_global_product_identity_gtin_validator_fix.sql =====
-- Correct the GTIN length validator to accept complete 12-, 13-, and 14-digit values.
ALTER TABLE public.global_products
  DROP CONSTRAINT IF EXISTS global_products_gtin_format_check;

ALTER TABLE public.global_products
  ADD CONSTRAINT global_products_gtin_format_check
  CHECK (gtin ~ '^([0-9]{12}|[0-9]{13}|[0-9]{14})$');

CREATE OR REPLACE FUNCTION public.is_valid_global_gtin(p_code text)
RETURNS boolean
LANGUAGE plpgsql
IMMUTABLE
PARALLEL SAFE
SET search_path = pg_catalog
AS $$
DECLARE
  v_len integer;
  v_sum integer := 0;
  v_i integer;
  v_weight integer;
BEGIN
  IF p_code IS NULL OR p_code !~ '^([0-9]{12}|[0-9]{13}|[0-9]{14})$' THEN
    RETURN false;
  END IF;

  v_len := char_length(p_code);
  FOR v_i IN 1..(v_len - 1) LOOP
    v_weight := CASE WHEN mod(v_len - v_i, 2) = 1 THEN 3 ELSE 1 END;
    v_sum := v_sum + substring(p_code FROM v_i FOR 1)::integer * v_weight;
  END LOOP;

  RETURN mod(10 - mod(v_sum, 10), 10) = right(p_code, 1)::integer;
END;
$$;

-- Re-run the same identity trigger across existing products with the corrected validator.
UPDATE public.product_extractions
SET ean_verified = ean_verified;

-- Remove provisional groups that became fully confirmed by a valid GTIN during backfill.
DELETE FROM public.product_identity_candidates c
WHERE NOT EXISTS (
  SELECT 1
  FROM public.product_extractions p
  WHERE p.identity_candidate_id = c.id
);


-- ===== SOURCE 20261219082636_global_product_identity_normalization_fix.sql =====
-- Normalize case before transliterating Spanish accents, then rebuild provisional keys.
CREATE OR REPLACE FUNCTION public.normalize_product_identity(p_value text)
RETURNS text
LANGUAGE sql
IMMUTABLE
PARALLEL SAFE
SET search_path = pg_catalog, public
AS $$
  SELECT btrim(
    regexp_replace(
      regexp_replace(
        translate(lower(coalesce(p_value, '')), 'áéíóúüñ', 'aeiouun'),
        '[^a-z0-9]+', ' ', 'g'
      ),
      '[[:space:]]+', ' ', 'g'
    )
  );
$$;

UPDATE public.product_extractions
SET ean_verified = ean_verified;

DELETE FROM public.product_identity_candidates c
WHERE NOT EXISTS (
  SELECT 1
  FROM public.product_extractions p
  WHERE p.identity_candidate_id = c.id
);

-- ===== SOURCE 20261219083000_global_product_offer_views.sql =====
-- Read-only service-role views for global product offers, price comparison, and identity QA.
-- Each source-store listing remains an independent offer; prices are grouped by currency.

CREATE OR REPLACE VIEW public.global_product_offers
WITH (security_invoker = true)
AS
SELECT
  gp.id AS global_product_id,
  gp.gtin,
  pe.id AS product_extraction_id,
  pe.domain,
  pe.url,
  pe.name AS store_product_name,
  pe.brand AS store_brand,
  pe.price,
  upper(nullif(btrim(pe.currency), '')) AS currency,
  pe.status AS extraction_status,
  pe.confidence,
  pe.fetched_at AS last_fetched_at
FROM public.global_products gp
JOIN public.product_extractions pe
  ON pe.global_product_id = gp.id;

CREATE OR REPLACE VIEW public.global_product_price_summary
WITH (security_invoker = true)
AS
SELECT
  global_product_id,
  gtin,
  currency,
  count(*)::integer AS offer_count,
  count(DISTINCT domain)::integer AS store_count,
  min(price) AS min_price,
  max(price) AS max_price,
  avg(price) AS average_price,
  max(last_fetched_at) AS last_updated_at
FROM public.global_product_offers
WHERE price IS NOT NULL
  AND price > 0
  AND currency IS NOT NULL
GROUP BY global_product_id, gtin, currency;

CREATE OR REPLACE VIEW public.global_product_identity_audit
WITH (security_invoker = true)
AS
SELECT
  gp.id AS global_product_id,
  gp.gtin,
  count(pe.id)::integer AS source_record_count,
  count(DISTINCT pe.domain)::integer AS store_count,
  count(DISTINCT public.normalize_product_identity(pe.brand))
    FILTER (WHERE nullif(btrim(pe.brand), '') IS NOT NULL)::integer AS distinct_brand_count,
  count(DISTINCT public.normalize_product_identity(pe.name))
    FILTER (WHERE nullif(btrim(pe.name), '') IS NOT NULL)::integer AS distinct_name_count,
  array_agg(DISTINCT pe.domain ORDER BY pe.domain) AS domains,
  array_agg(DISTINCT pe.brand) FILTER (WHERE nullif(btrim(pe.brand), '') IS NOT NULL) AS observed_brands,
  array_agg(DISTINCT pe.name) FILTER (WHERE nullif(btrim(pe.name), '') IS NOT NULL) AS observed_names
FROM public.global_products gp
JOIN public.product_extractions pe
  ON pe.global_product_id = gp.id
GROUP BY gp.id, gp.gtin
HAVING count(DISTINCT public.normalize_product_identity(pe.brand))
         FILTER (WHERE nullif(btrim(pe.brand), '') IS NOT NULL) > 1
    OR count(DISTINCT public.normalize_product_identity(pe.name))
         FILTER (WHERE nullif(btrim(pe.name), '') IS NOT NULL) > 2;

REVOKE ALL ON TABLE public.global_product_offers FROM PUBLIC, anon, authenticated;
REVOKE ALL ON TABLE public.global_product_price_summary FROM PUBLIC, anon, authenticated;
REVOKE ALL ON TABLE public.global_product_identity_audit FROM PUBLIC, anon, authenticated;

GRANT SELECT ON TABLE public.global_product_offers TO service_role;
GRANT SELECT ON TABLE public.global_product_price_summary TO service_role;
GRANT SELECT ON TABLE public.global_product_identity_audit TO service_role;

COMMENT ON VIEW public.global_product_offers IS
  'One row per store listing linked to a confirmed GTIN identity. Preserve per-store URLs and prices.';
COMMENT ON VIEW public.global_product_price_summary IS
  'Cross-store price range per confirmed GTIN and currency. Never combines different currencies.';
COMMENT ON VIEW public.global_product_identity_audit IS
  'Review queue for confirmed GTIN groups whose source listings disagree on brand or product names.';


-- ===== SOURCE 20261219083100_global_product_price_spread.sql =====
CREATE OR REPLACE VIEW public.global_product_price_summary
WITH (security_invoker = true)
AS
SELECT
  global_product_id,
  gtin,
  currency,
  count(*)::integer AS offer_count,
  count(DISTINCT domain)::integer AS store_count,
  min(price) AS min_price,
  max(price) AS max_price,
  avg(price) AS average_price,
  max(last_fetched_at) AS last_updated_at,
  (max(price) - min(price)) AS price_spread_amount,
  round(((max(price) - min(price)) / nullif(min(price), 0)) * 100, 2) AS price_spread_percent
FROM public.global_product_offers
WHERE price IS NOT NULL
  AND price > 0
  AND currency IS NOT NULL
GROUP BY global_product_id, gtin, currency;

COMMENT ON VIEW public.global_product_price_summary IS
  'Price ranges and spread per confirmed GTIN and currency; never combines different currencies.';


-- ===== SOURCE 20261219083200_priority_product_gtin_revalidation.sql =====
-- Prioritize explicitly tagged GTIN repair jobs without changing normal FIFO order.
CREATE OR REPLACE FUNCTION public.claim_product_extraction_jobs(p_limit integer DEFAULT 2)
RETURNS SETOF public.product_extraction_queue
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
BEGIN
  UPDATE public.product_extraction_queue
  SET status = 'pending',
      locked_at = NULL,
      updated_at = now(),
      next_attempt_at = now() + interval '1 minute',
      last_error = coalesce(last_error, 'worker_lease_expired')
  WHERE status = 'processing'
    AND locked_at < now() - interval '10 minutes';

  RETURN QUERY
  WITH picked AS (
    SELECT q.id
    FROM public.product_extraction_queue q
    WHERE q.status = 'pending'
      AND q.next_attempt_at <= now()
      AND q.attempts < q.max_attempts
    ORDER BY
      CASE WHEN q.last_error LIKE 'revalidate_gtin_%' THEN 0 ELSE 1 END,
      q.created_at
    FOR UPDATE SKIP LOCKED
    LIMIT greatest(1, least(coalesce(p_limit, 2), 5))
  )
  UPDATE public.product_extraction_queue q
  SET status = 'processing',
      attempts = q.attempts + 1,
      locked_at = now(),
      updated_at = now()
  FROM picked
  WHERE q.id = picked.id
  RETURNING q.*;
END;
$function$;

CREATE INDEX IF NOT EXISTS product_extraction_queue_revalidation_ready_idx
  ON public.product_extraction_queue (created_at)
  WHERE status = 'pending'
    AND last_error LIKE 'revalidate_gtin_%';


-- ===== SOURCE 20261219083400_global_product_candidate_matches.sql =====
-- Provisional exact-name matches across stores, kept separate from confirmed GTIN identities.
CREATE OR REPLACE VIEW public.product_identity_candidate_matches
WITH (security_invoker = true)
AS
SELECT
  c.id AS candidate_id,
  c.normalized_brand,
  c.normalized_name,
  c.sample_brand,
  c.sample_name,
  'exact_normalized_brand_and_full_name'::text AS match_basis,
  count(pe.id)::integer AS source_record_count,
  count(DISTINCT pe.domain)::integer AS store_count,
  array_agg(DISTINCT pe.domain ORDER BY pe.domain) AS stores,
  jsonb_agg(
    jsonb_build_object(
      'product_extraction_id',pe.id,
      'domain',pe.domain,
      'url',pe.url,
      'name',pe.name,
      'brand',pe.brand,
      'ean',pe.ean,
      'ean_verified',pe.ean_verified,
      'status',pe.status,
      'confidence',pe.confidence
    )
    ORDER BY pe.domain,pe.url
  ) AS source_records,
  c.first_seen_at,
  c.last_seen_at
FROM public.product_identity_candidates c
JOIN public.product_extractions pe
  ON pe.identity_candidate_id = c.id
GROUP BY c.id,c.normalized_brand,c.normalized_name,c.sample_brand,c.sample_name,c.first_seen_at,c.last_seen_at
HAVING count(DISTINCT pe.domain)>1;

REVOKE ALL ON TABLE public.product_identity_candidate_matches FROM PUBLIC, anon, authenticated;
GRANT SELECT ON TABLE public.product_identity_candidate_matches TO service_role;

COMMENT ON VIEW public.product_identity_candidate_matches IS
  'Exact normalized brand+full-name matches across multiple stores. Provisional only; never treated as confirmed GTIN identity.';


-- ===== SOURCE 20261219083700_global_gtin14_canonical_key.sql =====
-- Store a canonical GTIN-14 key while preserving every source's original EAN/GTIN.
-- Left-padding to 14 digits makes GTIN-12/13 representations equivalent; a nonzero
-- GTIN-14 indicator digit is preserved and therefore remains a distinct trade item.

ALTER TABLE public.global_products
  ADD COLUMN IF NOT EXISTS gtin14_key text;

UPDATE public.global_products
SET gtin14_key = lpad(gtin,14,'0')
WHERE gtin14_key IS NULL;

ALTER TABLE public.global_products
  ALTER COLUMN gtin14_key SET NOT NULL;

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid='public.global_products'::regclass
      AND conname='global_products_gtin14_key_check'
  ) THEN
    ALTER TABLE public.global_products
      ADD CONSTRAINT global_products_gtin14_key_check
      CHECK (
        gtin14_key ~ '^[0-9]{14}$'
        AND public.is_valid_global_gtin(gtin14_key)
      );
  END IF;
END $$;

CREATE UNIQUE INDEX IF NOT EXISTS global_products_gtin14_key_uidx
  ON public.global_products(gtin14_key);

CREATE OR REPLACE FUNCTION public.sync_product_global_identity()
RETURNS trigger
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_gtin text;
  v_gtin14_key text;
  v_global_product_id uuid;
  v_candidate_id uuid;
  v_brand_norm text;
  v_name_norm text;
  v_candidate_key text;
BEGIN
  v_gtin := NULL;
  IF coalesce(NEW.ean_verified, false)
     AND public.is_valid_global_gtin(NEW.ean) THEN
    v_gtin := NEW.ean;
  END IF;

  IF v_gtin IS NOT NULL THEN
    v_gtin14_key := lpad(v_gtin,14,'0');

    INSERT INTO public.global_products(gtin,gtin14_key,name,brand)
    VALUES (v_gtin,v_gtin14_key,nullif(NEW.name,''),nullif(NEW.brand,''))
    ON CONFLICT (gtin14_key) DO UPDATE
      SET name = coalesce(nullif(public.global_products.name,''),EXCLUDED.name),
          brand = coalesce(nullif(public.global_products.brand,''),EXCLUDED.brand),
          last_seen_at = now(),
          updated_at = now()
    RETURNING id INTO v_global_product_id;

    NEW.global_product_id := v_global_product_id;
    NEW.identity_candidate_id := NULL;
    NEW.identity_status := 'gtin_confirmed';
    NEW.identity_confidence := 0.995;
    RETURN NEW;
  END IF;

  v_brand_norm := public.normalize_product_identity(NEW.brand);
  v_name_norm := public.normalize_product_identity(NEW.name);

  IF length(v_brand_norm) >= 2 AND length(v_name_norm) >= 8 THEN
    v_candidate_key := md5(v_brand_norm || chr(31) || v_name_norm);

    INSERT INTO public.product_identity_candidates(
      candidate_key,normalized_brand,normalized_name,sample_brand,sample_name
    )
    VALUES (
      v_candidate_key,v_brand_norm,v_name_norm,
      nullif(NEW.brand,''),nullif(NEW.name,'')
    )
    ON CONFLICT (candidate_key) DO UPDATE
      SET sample_brand = coalesce(nullif(public.product_identity_candidates.sample_brand,''),EXCLUDED.sample_brand),
          sample_name = coalesce(nullif(public.product_identity_candidates.sample_name,''),EXCLUDED.sample_name),
          last_seen_at = now(),
          updated_at = now()
    RETURNING id INTO v_candidate_id;

    NEW.global_product_id := NULL;
    NEW.identity_candidate_id := v_candidate_id;
    NEW.identity_status := 'brand_name_candidate';
    NEW.identity_confidence := 0.86;
    RETURN NEW;
  END IF;

  NEW.global_product_id := NULL;
  NEW.identity_candidate_id := NULL;
  NEW.identity_status := 'insufficient_data';
  NEW.identity_confidence := 0;
  RETURN NEW;
END;
$$;

-- Re-evaluate existing source records through the canonical-key-aware trigger.
UPDATE public.product_extractions
SET ean_verified = ean_verified;

CREATE OR REPLACE VIEW public.global_product_offers
WITH (security_invoker = true)
AS
SELECT
  gp.id AS global_product_id,
  gp.gtin,
  pe.id AS product_extraction_id,
  pe.domain,
  pe.url,
  pe.name AS store_product_name,
  pe.brand AS store_brand,
  pe.price,
  upper(nullif(btrim(pe.currency),'')) AS currency,
  pe.status AS extraction_status,
  pe.confidence,
  pe.fetched_at AS last_fetched_at,
  gp.gtin14_key,
  pe.ean AS source_ean
FROM public.global_products gp
JOIN public.product_extractions pe
  ON pe.global_product_id = gp.id;

COMMENT ON COLUMN public.global_products.gtin14_key IS
  'Canonical zero-padded GTIN-14 identity key; source EAN/GTIN representations remain on product_extractions.';


-- ===== SOURCE 20261219084509_product_quality_and_price_refresh.sql =====
-- Track the last verified positive price separately from the latest product-page fetch.
ALTER TABLE public.product_extractions
  ADD COLUMN IF NOT EXISTS price_observed_at timestamptz,
  ADD COLUMN IF NOT EXISTS price_observation_status text NOT NULL DEFAULT 'unknown';

UPDATE public.product_extractions
SET price_observation_status = CASE
      WHEN price > 0 THEN 'observed'
      WHEN price IS NOT NULL THEN 'nonpositive'
      ELSE 'missing'
    END,
    price_observed_at = CASE
      WHEN price > 0 THEN COALESCE(price_observed_at, fetched_at)
      ELSE NULL
    END
WHERE price_observation_status = 'unknown'
   OR (price > 0 AND price_observed_at IS NULL)
   OR (price <= 0 AND price_observed_at IS NOT NULL);

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid = 'public.product_extractions'::regclass
      AND conname = 'product_extractions_price_observation_status_check'
  ) THEN
    ALTER TABLE public.product_extractions
      ADD CONSTRAINT product_extractions_price_observation_status_check
      CHECK (price_observation_status IN ('unknown','observed','missing','nonpositive'));
  END IF;
END
$$;

CREATE OR REPLACE FUNCTION public.maintain_product_price_observation()
RETURNS trigger
LANGUAGE plpgsql
SET search_path TO 'public'
AS $function$
DECLARE
  requested_status text;
BEGIN
  IF NEW.price IS NOT NULL AND NEW.price > 0 THEN
    requested_status := 'observed';
  ELSIF NEW.price IS NOT NULL THEN
    requested_status := 'nonpositive';
  ELSE
    requested_status := 'missing';
  END IF;

  IF NEW.price IS NOT NULL AND NEW.price > 0 THEN
    NEW.price_observation_status := 'observed';
    NEW.price_observed_at := COALESCE(NEW.price_observed_at, NEW.fetched_at, now());
  ELSE
    NEW.price_observation_status := requested_status;
    -- Preserve a last known positive price; keep its original observation time.
    IF TG_OP = 'UPDATE' AND OLD.price IS NOT NULL AND OLD.price > 0 THEN
      NEW.price := OLD.price;
      NEW.currency := OLD.currency;
      NEW.price_observed_at := OLD.price_observed_at;
    ELSE
      NEW.price_observed_at := NULL;
    END IF;
  END IF;

  RETURN NEW;
END;
$function$;

DROP TRIGGER IF EXISTS product_extractions_price_observation_trigger
  ON public.product_extractions;

CREATE TRIGGER product_extractions_price_observation_trigger
BEFORE INSERT OR UPDATE OF price, currency, price_observed_at, price_observation_status
ON public.product_extractions
FOR EACH ROW
EXECUTE FUNCTION public.maintain_product_price_observation();

CREATE INDEX IF NOT EXISTS product_extractions_price_refresh_idx
  ON public.product_extractions (fetched_at, url)
  WHERE status IN ('complete','partial');

CREATE OR REPLACE VIEW public.global_product_offers
WITH (security_invoker = true)
AS
SELECT
  gp.id AS global_product_id,
  gp.gtin,
  pe.id AS product_extraction_id,
  pe.domain,
  pe.url,
  pe.name AS store_product_name,
  pe.brand AS store_brand,
  pe.price,
  upper(NULLIF(btrim(pe.currency), '')) AS currency,
  pe.status AS extraction_status,
  pe.confidence,
  pe.fetched_at AS last_fetched_at,
  gp.gtin14_key,
  pe.ean AS source_ean,
  pe.price_observed_at,
  pe.price_observation_status
FROM public.global_products gp
JOIN public.product_extractions pe
  ON pe.global_product_id = gp.id;

CREATE OR REPLACE VIEW public.global_product_price_summary
WITH (security_invoker = true)
AS
SELECT
  global_product_id,
  gtin,
  currency,
  count(*)::integer AS offer_count,
  count(DISTINCT domain)::integer AS store_count,
  min(price) AS min_price,
  max(price) AS max_price,
  avg(price) AS average_price,
  max(last_fetched_at) AS last_updated_at,
  max(price) - min(price) AS price_spread_amount,
  round((max(price) - min(price)) / NULLIF(min(price), 0::numeric) * 100::numeric, 2) AS price_spread_percent,
  max(price_observed_at) AS last_price_observed_at,
  count(*) FILTER (WHERE price_observation_status = 'observed')::integer AS recently_observed_offer_count
FROM public.global_product_offers
WHERE price IS NOT NULL
  AND price > 0
  AND currency IS NOT NULL
GROUP BY global_product_id, gtin, currency;

CREATE OR REPLACE VIEW public.global_product_quality_flags
WITH (security_invoker = true)
AS
WITH flagged AS (
  SELECT
    pe.id AS product_extraction_id,
    pe.global_product_id,
    pe.identity_candidate_id,
    pe.identity_status,
    pe.url,
    pe.domain,
    pe.name,
    pe.brand,
    pe.ean,
    pe.ean_verified,
    pe.price,
    upper(NULLIF(btrim(pe.currency), '')) AS currency,
    pe.price_observed_at,
    pe.price_observation_status,
    pe.status AS extraction_status,
    pe.confidence,
    pe.last_error,
    pe.fetched_at,
    array_remove(ARRAY[
      CASE WHEN NULLIF(btrim(pe.name), '') IS NULL THEN 'missing_product_name' END,
      CASE WHEN NULLIF(btrim(pe.brand), '') IS NULL THEN 'missing_brand' END,
      CASE WHEN pe.price IS NULL THEN 'missing_price' END,
      CASE WHEN pe.price IS NOT NULL AND pe.price <= 0 THEN 'nonpositive_price' END,
      CASE WHEN NULLIF(btrim(pe.currency), '') IS NULL THEN 'missing_currency' END,
      CASE WHEN pe.price IS NOT NULL AND pe.price > 0
                 AND pe.price_observation_status IN ('missing','nonpositive')
           THEN 'price_not_confirmed_on_latest_fetch' END,
      CASE WHEN pe.price IS NOT NULL AND pe.price > 0
                 AND pe.price_observed_at < now() - interval '24 hours'
           THEN 'price_observation_older_than_24h' END,
      CASE WHEN pe.status = 'partial' THEN 'partial_extraction' END,
      CASE WHEN pe.ean IS NOT NULL AND pe.ean_verified = false THEN 'unverified_gtin' END,
      CASE WHEN pe.confidence < 0.65 THEN 'low_confidence' END,
      CASE WHEN pe.last_error IS NOT NULL THEN 'extraction_or_enrichment_error' END,
      CASE WHEN pe.fetched_at < now() - interval '7 days' THEN 'product_fetch_older_than_7d' END
    ], NULL)::text[] AS quality_flags
  FROM public.product_extractions pe
)
SELECT
  *,
  cardinality(quality_flags)::integer AS quality_issue_count,
  CASE
    WHEN 'nonpositive_price' = ANY(quality_flags)
      OR 'unverified_gtin' = ANY(quality_flags)
      OR 'extraction_or_enrichment_error' = ANY(quality_flags)
      THEN 'high'
    WHEN cardinality(quality_flags) > 0 THEN 'review'
    ELSE 'ok'
  END AS quality_severity
FROM flagged
WHERE cardinality(quality_flags) > 0;

CREATE OR REPLACE VIEW public.global_product_price_anomalies
WITH (security_invoker = true)
AS
SELECT
  global_product_id,
  gtin,
  currency,
  offer_count,
  store_count,
  min_price,
  max_price,
  average_price,
  price_spread_amount,
  price_spread_percent,
  last_updated_at,
  last_price_observed_at,
  recently_observed_offer_count
FROM public.global_product_price_summary
WHERE store_count >= 2
  AND offer_count >= 2
  AND price_spread_percent >= 50;

CREATE OR REPLACE FUNCTION public.refresh_stale_product_offers(
  p_limit integer DEFAULT 50,
  p_backlog_limit integer DEFAULT 5000,
  p_stale_after interval DEFAULT interval '24 hours'
)
RETURNS integer
LANGUAGE plpgsql
SET search_path TO 'public'
AS $function$
DECLARE
  v_backlog integer;
  v_requeued integer;
BEGIN
  SELECT count(*)::integer
  INTO v_backlog
  FROM public.product_extraction_queue
  WHERE status IN ('pending','processing');

  IF v_backlog >= GREATEST(1, LEAST(COALESCE(p_backlog_limit, 5000), 10000)) THEN
    RETURN 0;
  END IF;

  WITH picked AS (
    SELECT q.id
    FROM public.product_extraction_queue q
    JOIN public.product_extractions pe
      ON pe.url = q.url
    WHERE q.status = 'completed'
      AND pe.status IN ('complete','partial')
      AND pe.fetched_at <= now() - GREATEST(
        COALESCE(p_stale_after, interval '24 hours'),
        interval '1 hour'
      )
    ORDER BY
      CASE WHEN pe.price IS NULL OR pe.price <= 0 THEN 0 ELSE 1 END,
      pe.fetched_at ASC
    FOR UPDATE OF q SKIP LOCKED
    LIMIT GREATEST(1, LEAST(COALESCE(p_limit, 50), 200))
  )
  UPDATE public.product_extraction_queue q
  SET status = 'pending',
      attempts = 0,
      locked_at = NULL,
      next_attempt_at = now(),
      last_error = 'scheduled_price_refresh',
      updated_at = now()
  FROM picked
  WHERE q.id = picked.id;

  GET DIAGNOSTICS v_requeued = ROW_COUNT;
  RETURN v_requeued;
END;
$function$;

REVOKE ALL ON FUNCTION public.maintain_product_price_observation() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.refresh_stale_product_offers(integer, integer, interval)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.refresh_stale_product_offers(integer, integer, interval)
  TO service_role, postgres;

REVOKE ALL ON public.global_product_quality_flags FROM PUBLIC, anon, authenticated;
REVOKE ALL ON public.global_product_price_anomalies FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.global_product_quality_flags TO service_role;
GRANT SELECT ON public.global_product_price_anomalies TO service_role;

REVOKE ALL ON public.global_product_offers FROM PUBLIC, anon, authenticated;
REVOKE ALL ON public.global_product_price_summary FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.global_product_offers TO service_role;
GRANT SELECT ON public.global_product_price_summary TO service_role;

-- Price refresh cron intentionally omitted; the coordinator owns dispatch.

-- ===== SOURCE 20261219084844_fix_recent_price_observation_count.sql =====
CREATE OR REPLACE VIEW public.global_product_price_summary
WITH (security_invoker = true)
AS
SELECT
  global_product_id,
  gtin,
  currency,
  count(*)::integer AS offer_count,
  count(DISTINCT domain)::integer AS store_count,
  min(price) AS min_price,
  max(price) AS max_price,
  avg(price) AS average_price,
  max(last_fetched_at) AS last_updated_at,
  max(price) - min(price) AS price_spread_amount,
  round((max(price) - min(price)) / NULLIF(min(price), 0::numeric) * 100::numeric, 2) AS price_spread_percent,
  max(price_observed_at) AS last_price_observed_at,
  count(*) FILTER (
    WHERE price_observation_status = 'observed'
      AND price_observed_at >= now() - interval '24 hours'
  )::integer AS recently_observed_offer_count
FROM public.global_product_offers
WHERE price IS NOT NULL
  AND price > 0
  AND currency IS NOT NULL
GROUP BY global_product_id, gtin, currency;


-- ===== SOURCE 20261219085800_quote_only_price_availability.sql =====
ALTER TABLE public.product_extractions
  DROP CONSTRAINT IF EXISTS product_extractions_price_observation_status_check;

ALTER TABLE public.product_extractions
  ADD CONSTRAINT product_extractions_price_observation_status_check
  CHECK (price_observation_status IN ('unknown','observed','missing','nonpositive','quote_required'));

CREATE OR REPLACE FUNCTION public.maintain_product_price_observation()
RETURNS trigger
LANGUAGE plpgsql
SET search_path TO 'public'
AS $function$
DECLARE
  requested_status text;
BEGIN
  IF NEW.price IS NOT NULL AND NEW.price > 0 THEN
    requested_status := 'observed';
  ELSIF NEW.price_observation_status = 'quote_required' THEN
    requested_status := 'quote_required';
  ELSIF NEW.price IS NOT NULL THEN
    requested_status := 'nonpositive';
  ELSE
    requested_status := 'missing';
  END IF;

  IF NEW.price IS NOT NULL AND NEW.price > 0 THEN
    NEW.price_observation_status := 'observed';
    NEW.price_observed_at := COALESCE(NEW.price_observed_at, NEW.fetched_at, now());
  ELSE
    NEW.price_observation_status := requested_status;
    IF TG_OP = 'UPDATE' AND OLD.price IS NOT NULL AND OLD.price > 0 THEN
      NEW.price := OLD.price;
      NEW.currency := OLD.currency;
      NEW.price_observed_at := OLD.price_observed_at;
    ELSE
      NEW.price_observed_at := NULL;
    END IF;
  END IF;

  RETURN NEW;
END;
$function$;

CREATE OR REPLACE VIEW public.global_product_quality_flags
WITH (security_invoker = true)
AS
WITH flagged AS (
  SELECT
    pe.id AS product_extraction_id,
    pe.global_product_id,
    pe.identity_candidate_id,
    pe.identity_status,
    pe.url,
    pe.domain,
    pe.name,
    pe.brand,
    pe.ean,
    pe.ean_verified,
    pe.price,
    upper(NULLIF(btrim(pe.currency), '')) AS currency,
    pe.price_observed_at,
    pe.price_observation_status,
    pe.status AS extraction_status,
    pe.confidence,
    pe.last_error,
    pe.fetched_at,
    array_remove(ARRAY[
      CASE WHEN NULLIF(btrim(pe.name), '') IS NULL THEN 'missing_product_name' END,
      CASE WHEN NULLIF(btrim(pe.brand), '') IS NULL THEN 'missing_brand' END,
      CASE WHEN pe.price IS NULL AND pe.price_observation_status <> 'quote_required' THEN 'missing_price' END,
      CASE WHEN pe.price IS NOT NULL AND pe.price <= 0 THEN 'nonpositive_price' END,
      CASE WHEN pe.price_observation_status = 'quote_required' THEN 'price_requires_quote' END,
      CASE WHEN NULLIF(btrim(pe.currency), '') IS NULL AND pe.price > 0 THEN 'missing_currency' END,
      CASE WHEN pe.price IS NOT NULL AND pe.price > 0
                 AND pe.price_observation_status IN ('missing','nonpositive')
           THEN 'price_not_confirmed_on_latest_fetch' END,
      CASE WHEN pe.price IS NOT NULL AND pe.price > 0
                 AND pe.price_observed_at < now() - interval '24 hours'
           THEN 'price_observation_older_than_24h' END,
      CASE WHEN pe.status = 'partial' THEN 'partial_extraction' END,
      CASE WHEN pe.ean IS NOT NULL AND pe.ean_verified = false THEN 'unverified_gtin' END,
      CASE WHEN pe.confidence < 0.65 THEN 'low_confidence' END,
      CASE WHEN pe.last_error IS NOT NULL THEN 'extraction_or_enrichment_error' END,
      CASE WHEN pe.fetched_at < now() - interval '7 days' THEN 'product_fetch_older_than_7d' END
    ], NULL)::text[] AS quality_flags
  FROM public.product_extractions pe
)
SELECT
  *,
  cardinality(quality_flags)::integer AS quality_issue_count,
  CASE
    WHEN 'nonpositive_price' = ANY(quality_flags)
      OR 'unverified_gtin' = ANY(quality_flags)
      OR 'extraction_or_enrichment_error' = ANY(quality_flags)
      THEN 'high'
    WHEN cardinality(quality_flags) > 0 THEN 'review'
    ELSE 'ok'
  END AS quality_severity
FROM flagged
WHERE cardinality(quality_flags) > 0;


-- ===== SOURCE 20261219090000_out_of_stock_price_state.sql =====
ALTER TABLE public.product_extractions
  DROP CONSTRAINT IF EXISTS product_extractions_price_observation_status_check;

ALTER TABLE public.product_extractions
  ADD CONSTRAINT product_extractions_price_observation_status_check
  CHECK (price_observation_status IN (
    'unknown','observed','missing','nonpositive','quote_required','out_of_stock'
  ));

CREATE OR REPLACE FUNCTION public.maintain_product_price_observation()
RETURNS trigger
LANGUAGE plpgsql
SET search_path TO 'public'
AS $function$
DECLARE
  requested_status text;
BEGIN
  IF NEW.price IS NOT NULL AND NEW.price > 0 THEN
    requested_status := 'observed';
  ELSIF NEW.price_observation_status IN ('quote_required','out_of_stock') THEN
    requested_status := NEW.price_observation_status;
  ELSIF NEW.price IS NOT NULL THEN
    requested_status := 'nonpositive';
  ELSE
    requested_status := 'missing';
  END IF;

  IF NEW.price IS NOT NULL AND NEW.price > 0 THEN
    NEW.price_observation_status := 'observed';
    NEW.price_observed_at := COALESCE(NEW.price_observed_at, NEW.fetched_at, now());
  ELSE
    NEW.price_observation_status := requested_status;
    IF TG_OP = 'UPDATE' AND OLD.price IS NOT NULL AND OLD.price > 0 THEN
      NEW.price := OLD.price;
      NEW.currency := OLD.currency;
      NEW.price_observed_at := OLD.price_observed_at;
    ELSE
      NEW.price_observed_at := NULL;
    END IF;
  END IF;

  RETURN NEW;
END;
$function$;

CREATE OR REPLACE VIEW public.global_product_price_summary
WITH (security_invoker = true)
AS
SELECT
  global_product_id,gtin,currency,
  count(*)::integer AS offer_count,
  count(DISTINCT domain)::integer AS store_count,
  min(price) AS min_price,
  max(price) AS max_price,
  avg(price) AS average_price,
  max(last_fetched_at) AS last_updated_at,
  max(price)-min(price) AS price_spread_amount,
  round((max(price)-min(price))/NULLIF(min(price),0::numeric)*100::numeric,2) AS price_spread_percent,
  max(price_observed_at) AS last_price_observed_at,
  count(*) FILTER (
    WHERE price_observation_status='observed'
      AND price_observed_at >= now()-interval '24 hours'
  )::integer AS recently_observed_offer_count
FROM public.global_product_offers
WHERE price IS NOT NULL AND price>0 AND currency IS NOT NULL
  AND price_observation_status <> 'out_of_stock'
GROUP BY global_product_id,gtin,currency;

CREATE OR REPLACE VIEW public.global_product_quality_flags
WITH (security_invoker = true)
AS
WITH flagged AS (
  SELECT pe.id AS product_extraction_id,pe.global_product_id,pe.identity_candidate_id,
    pe.identity_status,pe.url,pe.domain,pe.name,pe.brand,pe.ean,pe.ean_verified,pe.price,
    upper(NULLIF(btrim(pe.currency),'')) AS currency,pe.price_observed_at,
    pe.price_observation_status,pe.status AS extraction_status,pe.confidence,pe.last_error,pe.fetched_at,
    array_remove(ARRAY[
      CASE WHEN NULLIF(btrim(pe.name),'') IS NULL THEN 'missing_product_name' END,
      CASE WHEN NULLIF(btrim(pe.brand),'') IS NULL THEN 'missing_brand' END,
      CASE WHEN pe.price IS NULL AND pe.price_observation_status NOT IN ('quote_required','out_of_stock') THEN 'missing_price' END,
      CASE WHEN pe.price IS NOT NULL AND pe.price<=0 THEN 'nonpositive_price' END,
      CASE WHEN pe.price_observation_status='quote_required' THEN 'price_requires_quote' END,
      CASE WHEN pe.price_observation_status='out_of_stock' THEN 'product_out_of_stock' END,
      CASE WHEN NULLIF(btrim(pe.currency),'') IS NULL AND pe.price>0 THEN 'missing_currency' END,
      CASE WHEN pe.price IS NOT NULL AND pe.price>0
        AND pe.price_observation_status IN ('missing','nonpositive') THEN 'price_not_confirmed_on_latest_fetch' END,
      CASE WHEN pe.price IS NOT NULL AND pe.price>0
        AND pe.price_observed_at<now()-interval '24 hours' THEN 'price_observation_older_than_24h' END,
      CASE WHEN pe.status='partial' THEN 'partial_extraction' END,
      CASE WHEN pe.ean IS NOT NULL AND pe.ean_verified=false THEN 'unverified_gtin' END,
      CASE WHEN pe.confidence<0.65 THEN 'low_confidence' END,
      CASE WHEN pe.last_error IS NOT NULL THEN 'extraction_or_enrichment_error' END,
      CASE WHEN pe.fetched_at<now()-interval '7 days' THEN 'product_fetch_older_than_7d' END
    ],NULL)::text[] AS quality_flags
  FROM public.product_extractions pe
)
SELECT *,cardinality(quality_flags)::integer AS quality_issue_count,
  CASE WHEN 'nonpositive_price'=ANY(quality_flags)
       OR 'unverified_gtin'=ANY(quality_flags)
       OR 'extraction_or_enrichment_error'=ANY(quality_flags) THEN 'high'
       WHEN cardinality(quality_flags)>0 THEN 'review' ELSE 'ok' END AS quality_severity
FROM flagged
WHERE cardinality(quality_flags)>0;


-- ===== SOURCE 20261219090200_unpublished_price_and_fresh_comparisons.sql =====
ALTER TABLE public.product_extractions
  DROP CONSTRAINT IF EXISTS product_extractions_price_observation_status_check;

ALTER TABLE public.product_extractions
  ADD CONSTRAINT product_extractions_price_observation_status_check
  CHECK (price_observation_status IN (
    'unknown','observed','missing','nonpositive','quote_required','out_of_stock','price_unpublished'
  ));

CREATE OR REPLACE FUNCTION public.maintain_product_price_observation()
RETURNS trigger
LANGUAGE plpgsql
SET search_path TO 'public'
AS $function$
DECLARE
  requested_status text;
BEGIN
  IF NEW.price IS NOT NULL AND NEW.price > 0 THEN
    requested_status := 'observed';
  ELSIF NEW.price_observation_status IN ('quote_required','out_of_stock','price_unpublished') THEN
    requested_status := NEW.price_observation_status;
  ELSIF NEW.price IS NOT NULL THEN
    requested_status := 'nonpositive';
  ELSE
    requested_status := 'missing';
  END IF;

  IF NEW.price IS NOT NULL AND NEW.price > 0 THEN
    NEW.price_observation_status := 'observed';
    NEW.price_observed_at := COALESCE(NEW.price_observed_at, NEW.fetched_at, now());
  ELSE
    NEW.price_observation_status := requested_status;
    IF TG_OP = 'UPDATE' AND OLD.price IS NOT NULL AND OLD.price > 0 THEN
      NEW.price := OLD.price;
      NEW.currency := OLD.currency;
      NEW.price_observed_at := OLD.price_observed_at;
    ELSE
      NEW.price_observed_at := NULL;
    END IF;
  END IF;
  RETURN NEW;
END;
$function$;

CREATE OR REPLACE VIEW public.global_product_price_summary
WITH (security_invoker = true)
AS
SELECT global_product_id,gtin,currency,
  count(*)::integer AS offer_count,
  count(DISTINCT domain)::integer AS store_count,
  min(price) AS min_price,max(price) AS max_price,avg(price) AS average_price,
  max(last_fetched_at) AS last_updated_at,
  max(price)-min(price) AS price_spread_amount,
  round((max(price)-min(price))/NULLIF(min(price),0::numeric)*100::numeric,2) AS price_spread_percent,
  max(price_observed_at) AS last_price_observed_at,
  count(*) FILTER (WHERE price_observed_at>=now()-interval '24 hours')::integer AS recently_observed_offer_count
FROM public.global_product_offers
WHERE price IS NOT NULL AND price>0 AND currency IS NOT NULL
  AND price_observation_status='observed'
  AND price_observed_at>=now()-interval '7 days'
GROUP BY global_product_id,gtin,currency;

CREATE OR REPLACE VIEW public.global_product_quality_flags
WITH (security_invoker = true)
AS
WITH flagged AS (
  SELECT pe.id AS product_extraction_id,pe.global_product_id,pe.identity_candidate_id,pe.identity_status,
    pe.url,pe.domain,pe.name,pe.brand,pe.ean,pe.ean_verified,pe.price,
    upper(NULLIF(btrim(pe.currency),'')) AS currency,pe.price_observed_at,
    pe.price_observation_status,pe.status AS extraction_status,pe.confidence,pe.last_error,pe.fetched_at,
    array_remove(ARRAY[
      CASE WHEN NULLIF(btrim(pe.name),'') IS NULL THEN 'missing_product_name' END,
      CASE WHEN NULLIF(btrim(pe.brand),'') IS NULL THEN 'missing_brand' END,
      CASE WHEN pe.price IS NULL AND pe.price_observation_status NOT IN ('quote_required','out_of_stock','price_unpublished') THEN 'missing_price' END,
      CASE WHEN pe.price IS NOT NULL AND pe.price<=0 THEN 'nonpositive_price' END,
      CASE WHEN pe.price_observation_status='quote_required' THEN 'price_requires_quote' END,
      CASE WHEN pe.price_observation_status='out_of_stock' THEN 'product_out_of_stock' END,
      CASE WHEN pe.price_observation_status='price_unpublished' THEN 'price_not_published' END,
      CASE WHEN NULLIF(btrim(pe.currency),'') IS NULL AND pe.price>0 THEN 'missing_currency' END,
      CASE WHEN pe.price IS NOT NULL AND pe.price>0 AND pe.price_observation_status IN ('missing','nonpositive') THEN 'price_not_confirmed_on_latest_fetch' END,
      CASE WHEN pe.price IS NOT NULL AND pe.price>0 AND pe.price_observed_at<now()-interval '24 hours' THEN 'price_observation_older_than_24h' END,
      CASE WHEN pe.status='partial' THEN 'partial_extraction' END,
      CASE WHEN pe.ean IS NOT NULL AND pe.ean_verified=false THEN 'unverified_gtin' END,
      CASE WHEN pe.confidence<0.65 THEN 'low_confidence' END,
      CASE WHEN pe.last_error IS NOT NULL THEN 'extraction_or_enrichment_error' END,
      CASE WHEN pe.fetched_at<now()-interval '7 days' THEN 'product_fetch_older_than_7d' END
    ],NULL)::text[] AS quality_flags
  FROM public.product_extractions pe
)
SELECT *,cardinality(quality_flags)::integer AS quality_issue_count,
  CASE WHEN 'nonpositive_price'=ANY(quality_flags) OR 'unverified_gtin'=ANY(quality_flags)
        OR 'extraction_or_enrichment_error'=ANY(quality_flags) THEN 'high'
       WHEN cardinality(quality_flags)>0 THEN 'review' ELSE 'ok' END AS quality_severity
FROM flagged WHERE cardinality(quality_flags)>0;


-- ===== SOURCE 20261219091005_gtin_peer_attribute_consensus.sql =====
CREATE INDEX IF NOT EXISTS product_extractions_gtin_attribute_evidence_idx
  ON public.product_extractions (global_product_id, domain)
  INCLUDE (brand, category)
  WHERE ean_verified = true AND global_product_id IS NOT NULL;

CREATE OR REPLACE VIEW public.global_product_attribute_consensus
WITH (security_invoker = true)
AS
 WITH source_rows AS (
         SELECT gp.id AS global_product_id,
            gp.gtin,
            gp.gtin14_key,
            pe.id AS product_extraction_id,
            lower(pe.domain) AS domain,
            pe.brand,
            NULLIF(normalize_product_identity(pe.brand), ''::text) AS normalized_brand,
            NULLIF(normalize_product_identity(pe.name), ''::text) AS normalized_name,
            COALESCE(((pe.evidence -> 'brand'::text) ->> 'confidence'::text)::numeric, 0::numeric) AS brand_evidence_confidence,
            pe.category,
            NULLIF(normalize_product_identity(pe.category), ''::text) AS normalized_category,
            COALESCE(((pe.evidence -> 'category'::text) ->> 'confidence'::text)::numeric, 0::numeric) AS category_evidence_confidence
           FROM global_products gp
             JOIN product_extractions pe ON pe.global_product_id = gp.id
          WHERE pe.ean_verified = true AND is_valid_global_gtin(pe.ean)
        ), identity_stats AS (
         SELECT source_rows.global_product_id,
            min(source_rows.gtin) AS gtin,
            min(source_rows.gtin14_key) AS gtin14_key,
            count(*)::integer AS source_record_count,
            count(DISTINCT source_rows.domain)::integer AS store_count,
            count(*) FILTER (WHERE source_rows.normalized_brand IS NULL)::integer AS records_missing_brand,
            count(*) FILTER (WHERE source_rows.normalized_category IS NULL)::integer AS records_missing_category,
            count(DISTINCT source_rows.normalized_brand) FILTER (WHERE source_rows.normalized_brand IS NOT NULL)::integer AS distinct_brand_count,
            count(DISTINCT source_rows.normalized_category) FILTER (WHERE source_rows.normalized_category IS NOT NULL)::integer AS distinct_category_count
           FROM source_rows
          GROUP BY source_rows.global_product_id
        ), brand_values AS (
         SELECT source_rows.global_product_id,
            source_rows.normalized_brand,
            min(source_rows.brand) AS candidate_brand,
            count(DISTINCT source_rows.domain)::integer AS supporting_store_count,
            count(DISTINCT source_rows.domain) FILTER (WHERE source_rows.normalized_name ~~ (('%'::text || source_rows.normalized_brand) || '%'::text) AND source_rows.brand_evidence_confidence >= 0.75)::integer AS name_corroborated_store_count,
            max(source_rows.brand_evidence_confidence) AS max_evidence_confidence,
            array_agg(DISTINCT source_rows.domain ORDER BY source_rows.domain) AS supporting_stores,
            count(*)::integer AS supporting_record_count
           FROM source_rows
          WHERE source_rows.normalized_brand IS NOT NULL
          GROUP BY source_rows.global_product_id, source_rows.normalized_brand
        ), brand_rollup AS (
         SELECT brand_values.global_product_id,
            count(*)::integer AS brand_candidate_count,
            jsonb_agg(jsonb_build_object('brand', brand_values.candidate_brand, 'normalized_brand', brand_values.normalized_brand, 'supporting_store_count', brand_values.supporting_store_count, 'name_corroborated_store_count', brand_values.name_corroborated_store_count, 'max_evidence_confidence', brand_values.max_evidence_confidence, 'supporting_record_count', brand_values.supporting_record_count, 'supporting_stores', brand_values.supporting_stores) ORDER BY brand_values.supporting_store_count DESC, brand_values.name_corroborated_store_count DESC, brand_values.normalized_brand) AS brand_candidates,
            (array_agg(brand_values.candidate_brand ORDER BY brand_values.supporting_store_count DESC, brand_values.normalized_brand))[1] AS top_brand,
            (array_agg(brand_values.supporting_store_count ORDER BY brand_values.supporting_store_count DESC, brand_values.normalized_brand))[1] AS top_brand_store_count,
            count(*) FILTER (WHERE brand_values.name_corroborated_store_count >= 1 AND brand_values.max_evidence_confidence >= 0.75)::integer AS name_corroborated_candidate_count,
            min(brand_values.candidate_brand) FILTER (WHERE brand_values.name_corroborated_store_count >= 1 AND brand_values.max_evidence_confidence >= 0.75) AS name_corroborated_brand,
            max(brand_values.supporting_store_count) FILTER (WHERE brand_values.name_corroborated_store_count >= 1 AND brand_values.max_evidence_confidence >= 0.75) AS name_corroborated_supporting_store_count,
            max(brand_values.name_corroborated_store_count) FILTER (WHERE brand_values.name_corroborated_store_count >= 1 AND brand_values.max_evidence_confidence >= 0.75) AS brand_name_match_store_count
           FROM brand_values
          GROUP BY brand_values.global_product_id
        ), category_values AS (
         SELECT source_rows.global_product_id,
            source_rows.normalized_category,
            min(source_rows.category) AS candidate_category,
            count(DISTINCT source_rows.domain)::integer AS supporting_store_count,
            max(source_rows.category_evidence_confidence) AS max_evidence_confidence,
            count(DISTINCT source_rows.domain) FILTER (WHERE source_rows.normalized_name ~~ (('%'::text || source_rows.normalized_category) || '%'::text) OR source_rows.normalized_category ~~ (('%'::text || source_rows.normalized_name) || '%'::text))::integer AS title_overlap_store_count,
            array_agg(DISTINCT source_rows.domain ORDER BY source_rows.domain) AS supporting_stores,
            count(*)::integer AS supporting_record_count
           FROM source_rows
          WHERE source_rows.normalized_category IS NOT NULL
          GROUP BY source_rows.global_product_id, source_rows.normalized_category
        ), category_rollup AS (
         SELECT category_values.global_product_id,
            jsonb_agg(jsonb_build_object('category', category_values.candidate_category, 'normalized_category', category_values.normalized_category, 'supporting_store_count', category_values.supporting_store_count, 'max_evidence_confidence', category_values.max_evidence_confidence, 'title_overlap_store_count', category_values.title_overlap_store_count, 'supporting_record_count', category_values.supporting_record_count, 'supporting_stores', category_values.supporting_stores) ORDER BY category_values.supporting_store_count DESC, category_values.normalized_category) AS category_candidates,
            (array_agg(category_values.candidate_category ORDER BY category_values.supporting_store_count DESC, category_values.normalized_category))[1] AS top_category,
            (array_agg(category_values.supporting_store_count ORDER BY category_values.supporting_store_count DESC, category_values.normalized_category))[1] AS top_category_store_count,
            (array_agg(category_values.max_evidence_confidence ORDER BY category_values.supporting_store_count DESC, category_values.normalized_category))[1] AS top_category_confidence,
            (array_agg(category_values.title_overlap_store_count ORDER BY category_values.supporting_store_count DESC, category_values.normalized_category))[1] AS top_category_title_overlap_count
           FROM category_values
          GROUP BY category_values.global_product_id
        )
 SELECT s.global_product_id,
    s.gtin,
    s.gtin14_key,
    s.source_record_count,
    s.store_count,
    s.records_missing_brand,
    s.records_missing_category,
    s.distinct_brand_count,
    s.distinct_category_count,
    COALESCE(br.brand_candidates, '[]'::jsonb) AS brand_candidates,
        CASE
            WHEN s.store_count >= 2 AND s.distinct_brand_count = 1 AND COALESCE(br.top_brand_store_count, 0) >= 2 THEN br.top_brand
            WHEN s.store_count >= 2 AND COALESCE(br.name_corroborated_candidate_count, 0) = 1 THEN br.name_corroborated_brand
            ELSE NULL::text
        END AS consensus_brand,
        CASE
            WHEN s.distinct_brand_count = 0 THEN 'no_evidence'::text
            WHEN s.store_count = 1 THEN 'single_store_only'::text
            WHEN s.distinct_brand_count = 1 AND COALESCE(br.top_brand_store_count, 0) >= 2 THEN 'multi_store_consensus'::text
            WHEN COALESCE(br.name_corroborated_candidate_count, 0) = 1 THEN 'name_corroborated_resolution'::text
            WHEN s.distinct_brand_count > 1 THEN 'conflict'::text
            ELSE 'single_store_unverified'::text
        END AS brand_resolution_status,
        CASE
            WHEN s.store_count >= 2 AND s.distinct_brand_count = 1 AND COALESCE(br.top_brand_store_count, 0) >= 2 THEN COALESCE(br.top_brand_store_count, 0)
            WHEN s.store_count >= 2 AND COALESCE(br.name_corroborated_candidate_count, 0) = 1 THEN COALESCE(br.name_corroborated_supporting_store_count, 0)
            ELSE COALESCE(br.top_brand_store_count, 0)
        END AS brand_supporting_store_count,
    COALESCE(cr.category_candidates, '[]'::jsonb) AS category_candidates,
        CASE
            WHEN s.distinct_category_count = 1 AND COALESCE(cr.top_category_store_count, 0) >= 2 AND COALESCE(cr.top_category_title_overlap_count, 0) = 0 THEN cr.top_category
            ELSE NULL::text
        END AS consensus_category,
        CASE
            WHEN s.distinct_category_count = 0 THEN 'no_evidence'::text
            WHEN s.store_count = 1 THEN 'single_store_only'::text
            WHEN s.distinct_category_count > 1 THEN 'conflict'::text
            WHEN COALESCE(cr.top_category_store_count, 0) >= 2 AND COALESCE(cr.top_category_title_overlap_count, 0) = 0 THEN 'multi_store_consensus'::text
            WHEN COALESCE(cr.top_category_title_overlap_count, 0) > 0 THEN 'category_matches_product_title'::text
            WHEN COALESCE(cr.top_category_confidence, 0::numeric) >= 0.80 AND (normalize_product_identity(cr.top_category) <> ALL (ARRAY['productos'::text, 'tienda online'::text, 'one'::text, 'zorro'::text, 'marcas'::text, 'inicio'::text, 'home'::text])) THEN 'single_store_hint'::text
            ELSE 'low_confidence_or_generic'::text
        END AS category_resolution_status,
        CASE
            WHEN s.distinct_category_count = 1 AND s.store_count >= 2 AND COALESCE(cr.top_category_confidence, 0::numeric) >= 0.80 AND COALESCE(cr.top_category_title_overlap_count, 0) = 0 AND (normalize_product_identity(cr.top_category) <> ALL (ARRAY['productos'::text, 'tienda online'::text, 'one'::text, 'zorro'::text, 'marcas'::text, 'inicio'::text, 'home'::text])) THEN cr.top_category
            ELSE NULL::text
        END AS category_hint,
    COALESCE(cr.top_category_store_count, 0) AS category_supporting_store_count,
    COALESCE(br.brand_name_match_store_count, 0) AS brand_name_corroborated_store_count,
    COALESCE(br.name_corroborated_candidate_count, 0) AS brand_name_corroborated_candidate_count,
        CASE
            WHEN COALESCE(cr.top_category_title_overlap_count, 0) > 0 THEN 0::numeric
            ELSE COALESCE(cr.top_category_confidence, 0::numeric)
        END AS category_hint_evidence_confidence
   FROM identity_stats s
     LEFT JOIN brand_rollup br USING (global_product_id)
     LEFT JOIN category_rollup cr USING (global_product_id);;

CREATE OR REPLACE VIEW public.product_extractions_enriched
WITH (security_invoker = true)
AS
 SELECT pe.id,
    pe.url,
    pe.domain,
    pe.platform,
    pe.ean,
    pe.ean_verified,
    pe.name,
    pe.brand,
    pe.category,
    pe.subcategory,
    pe.image_url,
    pe.price,
    pe.currency,
    pe.status,
    pe.confidence,
    pe.evidence,
    pe.ai_used,
    pe.ai_model,
    pe.ai_input_tokens,
    pe.ai_output_tokens,
    pe.last_error,
    pe.fetched_at,
    pe.created_at,
    pe.updated_at,
    pe.global_product_id,
    pe.identity_candidate_id,
    pe.identity_status,
    pe.identity_confidence,
    pe.price_observed_at,
    pe.price_observation_status,
    COALESCE(c.consensus_brand, pe.brand) AS effective_brand,
        CASE
            WHEN c.consensus_brand IS NOT NULL AND NULLIF(btrim(pe.brand), ''::text) IS NULL THEN
            CASE
                WHEN c.brand_resolution_status = 'multi_store_consensus'::text THEN 'gtin_multi_store_inference'::text
                ELSE 'gtin_name_corroborated_inference'::text
            END
            WHEN c.consensus_brand IS NOT NULL AND normalize_product_identity(pe.brand) <> normalize_product_identity(c.consensus_brand) THEN 'gtin_name_corroborated_resolution'::text
            WHEN c.consensus_brand IS NOT NULL THEN 'source_observed_peer_confirmed'::text
            WHEN NULLIF(btrim(pe.brand), ''::text) IS NOT NULL THEN 'source_observed'::text
            ELSE 'unresolved'::text
        END AS effective_brand_source,
    COALESCE(c.brand_resolution_status, 'no_gtin_identity'::text) AS brand_resolution_status,
    COALESCE(c.brand_supporting_store_count, 0) AS brand_supporting_store_count,
    COALESCE(c.brand_candidates, '[]'::jsonb) AS brand_candidates,
    COALESCE(pe.category, c.consensus_category, c.category_hint) AS effective_category,
        CASE
            WHEN NULLIF(btrim(pe.category), ''::text) IS NOT NULL THEN 'source_observed'::text
            WHEN c.consensus_category IS NOT NULL THEN 'gtin_multi_store_consensus'::text
            WHEN c.category_hint IS NOT NULL THEN 'gtin_single_store_hint'::text
            ELSE 'unresolved'::text
        END AS effective_category_source,
    COALESCE(c.category_resolution_status, 'no_gtin_identity'::text) AS category_resolution_status,
        CASE
            WHEN NULLIF(btrim(pe.category), ''::text) IS NULL AND c.consensus_category IS NULL AND c.category_hint IS NOT NULL THEN c.category_hint
            ELSE NULL::text
        END AS category_hint,
    COALESCE(c.category_supporting_store_count, 0) AS category_supporting_store_count,
    COALESCE(c.category_candidates, '[]'::jsonb) AS category_candidates,
    COALESCE(c.category_hint_evidence_confidence, 0::numeric) AS category_hint_evidence_confidence
   FROM product_extractions pe
     LEFT JOIN global_product_attribute_consensus c ON c.global_product_id = pe.global_product_id AND pe.ean_verified = true;;

CREATE OR REPLACE VIEW public.global_product_offers
WITH (security_invoker = true)
AS
 SELECT gp.id AS global_product_id,
    gp.gtin,
    pe.id AS product_extraction_id,
    pe.domain,
    pe.url,
    pe.name AS store_product_name,
    pe.brand AS store_brand,
    pe.price,
    upper(NULLIF(btrim(pe.currency), ''::text)) AS currency,
    pe.status AS extraction_status,
    pe.confidence,
    pe.fetched_at AS last_fetched_at,
    gp.gtin14_key,
    pe.ean AS source_ean,
    pe.price_observed_at,
    pe.price_observation_status,
    pe.effective_brand,
    pe.effective_brand_source,
    pe.effective_category,
    pe.effective_category_source,
    pe.brand_resolution_status,
    pe.category_resolution_status
   FROM global_products gp
     JOIN product_extractions_enriched pe ON pe.global_product_id = gp.id;;

REVOKE ALL ON public.global_product_attribute_consensus FROM PUBLIC, anon, authenticated;
REVOKE ALL ON public.product_extractions_enriched FROM PUBLIC, anon, authenticated;
REVOKE ALL ON public.global_product_offers FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.global_product_attribute_consensus TO service_role;
GRANT SELECT ON public.product_extractions_enriched TO service_role;
GRANT SELECT ON public.global_product_offers TO service_role;


-- ===== SOURCE 20261219091212_gtin_name_corroborated_attribute_resolution.sql =====
-- The GTIN attribute views carry store-level brand candidates, name-match
-- corroboration counts, source domains, and provenance. Raw store attributes
-- stay unchanged; the final resolution is derived by the consensus view.
COMMENT ON VIEW public.global_product_attribute_consensus IS
  'Verified-GTIN brand/category candidates with multi-store and name-corroborated evidence; raw source attributes remain unchanged.';

-- ===== SOURCE 20261219091308_gtin_attribute_hint_quality_filters.sql =====
-- Category hints require credible evidence and are rejected when the
-- category label repeats a source product title or is a generic placeholder.
-- The final quality-filtered definition is in the next migration.
COMMENT ON VIEW public.global_product_attribute_consensus IS
  'Category hints exclude title-like labels and generic placeholders; unresolved categories remain suggestions/conflicts.';


-- ===== SOURCE 20261219091334_fix_recursive_gtin_attribute_view.sql =====
CREATE OR REPLACE VIEW public.global_product_attribute_consensus
WITH (security_invoker = true)
AS
 WITH source_rows AS (
         SELECT gp.id AS global_product_id,
            gp.gtin,
            gp.gtin14_key,
            pe.id AS product_extraction_id,
            lower(pe.domain) AS domain,
            pe.brand,
            NULLIF(normalize_product_identity(pe.brand), ''::text) AS normalized_brand,
            NULLIF(normalize_product_identity(pe.name), ''::text) AS normalized_name,
            COALESCE(((pe.evidence -> 'brand'::text) ->> 'confidence'::text)::numeric, 0::numeric) AS brand_evidence_confidence,
            pe.category,
            NULLIF(normalize_product_identity(pe.category), ''::text) AS normalized_category,
            COALESCE(((pe.evidence -> 'category'::text) ->> 'confidence'::text)::numeric, 0::numeric) AS category_evidence_confidence
           FROM global_products gp
             JOIN product_extractions pe ON pe.global_product_id = gp.id
          WHERE pe.ean_verified = true AND is_valid_global_gtin(pe.ean)
        ), identity_stats AS (
         SELECT source_rows.global_product_id,
            min(source_rows.gtin) AS gtin,
            min(source_rows.gtin14_key) AS gtin14_key,
            count(*)::integer AS source_record_count,
            count(DISTINCT source_rows.domain)::integer AS store_count,
            count(*) FILTER (WHERE source_rows.normalized_brand IS NULL)::integer AS records_missing_brand,
            count(*) FILTER (WHERE source_rows.normalized_category IS NULL)::integer AS records_missing_category,
            count(DISTINCT source_rows.normalized_brand) FILTER (WHERE source_rows.normalized_brand IS NOT NULL)::integer AS distinct_brand_count,
            count(DISTINCT source_rows.normalized_category) FILTER (WHERE source_rows.normalized_category IS NOT NULL)::integer AS distinct_category_count
           FROM source_rows
          GROUP BY source_rows.global_product_id
        ), brand_values AS (
         SELECT source_rows.global_product_id,
            source_rows.normalized_brand,
            min(source_rows.brand) AS candidate_brand,
            count(DISTINCT source_rows.domain)::integer AS supporting_store_count,
            count(DISTINCT source_rows.domain) FILTER (WHERE source_rows.normalized_name ~~ (('%'::text || source_rows.normalized_brand) || '%'::text) AND source_rows.brand_evidence_confidence >= 0.75)::integer AS name_corroborated_store_count,
            max(source_rows.brand_evidence_confidence) AS max_evidence_confidence,
            array_agg(DISTINCT source_rows.domain ORDER BY source_rows.domain) AS supporting_stores,
            count(*)::integer AS supporting_record_count
           FROM source_rows
          WHERE source_rows.normalized_brand IS NOT NULL
          GROUP BY source_rows.global_product_id, source_rows.normalized_brand
        ), brand_rollup AS (
         SELECT brand_values.global_product_id,
            count(*)::integer AS brand_candidate_count,
            jsonb_agg(jsonb_build_object('brand', brand_values.candidate_brand, 'normalized_brand', brand_values.normalized_brand, 'supporting_store_count', brand_values.supporting_store_count, 'name_corroborated_store_count', brand_values.name_corroborated_store_count, 'max_evidence_confidence', brand_values.max_evidence_confidence, 'supporting_record_count', brand_values.supporting_record_count, 'supporting_stores', brand_values.supporting_stores) ORDER BY brand_values.supporting_store_count DESC, brand_values.name_corroborated_store_count DESC, brand_values.normalized_brand) AS brand_candidates,
            (array_agg(brand_values.candidate_brand ORDER BY brand_values.supporting_store_count DESC, brand_values.normalized_brand))[1] AS top_brand,
            (array_agg(brand_values.supporting_store_count ORDER BY brand_values.supporting_store_count DESC, brand_values.normalized_brand))[1] AS top_brand_store_count,
            count(*) FILTER (WHERE brand_values.name_corroborated_store_count >= 1 AND brand_values.max_evidence_confidence >= 0.75)::integer AS name_corroborated_candidate_count,
            min(brand_values.candidate_brand) FILTER (WHERE brand_values.name_corroborated_store_count >= 1 AND brand_values.max_evidence_confidence >= 0.75) AS name_corroborated_brand,
            max(brand_values.supporting_store_count) FILTER (WHERE brand_values.name_corroborated_store_count >= 1 AND brand_values.max_evidence_confidence >= 0.75) AS name_corroborated_supporting_store_count,
            max(brand_values.name_corroborated_store_count) FILTER (WHERE brand_values.name_corroborated_store_count >= 1 AND brand_values.max_evidence_confidence >= 0.75) AS brand_name_match_store_count
           FROM brand_values
          GROUP BY brand_values.global_product_id
        ), category_values AS (
         SELECT source_rows.global_product_id,
            source_rows.normalized_category,
            min(source_rows.category) AS candidate_category,
            count(DISTINCT source_rows.domain)::integer AS supporting_store_count,
            max(source_rows.category_evidence_confidence) AS max_evidence_confidence,
            count(DISTINCT source_rows.domain) FILTER (WHERE source_rows.normalized_name ~~ (('%'::text || source_rows.normalized_category) || '%'::text) OR source_rows.normalized_category ~~ (('%'::text || source_rows.normalized_name) || '%'::text))::integer AS title_overlap_store_count,
            array_agg(DISTINCT source_rows.domain ORDER BY source_rows.domain) AS supporting_stores,
            count(*)::integer AS supporting_record_count
           FROM source_rows
          WHERE source_rows.normalized_category IS NOT NULL
          GROUP BY source_rows.global_product_id, source_rows.normalized_category
        ), category_rollup AS (
         SELECT category_values.global_product_id,
            jsonb_agg(jsonb_build_object('category', category_values.candidate_category, 'normalized_category', category_values.normalized_category, 'supporting_store_count', category_values.supporting_store_count, 'max_evidence_confidence', category_values.max_evidence_confidence, 'title_overlap_store_count', category_values.title_overlap_store_count, 'supporting_record_count', category_values.supporting_record_count, 'supporting_stores', category_values.supporting_stores) ORDER BY category_values.supporting_store_count DESC, category_values.normalized_category) AS category_candidates,
            (array_agg(category_values.candidate_category ORDER BY category_values.supporting_store_count DESC, category_values.normalized_category))[1] AS top_category,
            (array_agg(category_values.supporting_store_count ORDER BY category_values.supporting_store_count DESC, category_values.normalized_category))[1] AS top_category_store_count,
            (array_agg(category_values.max_evidence_confidence ORDER BY category_values.supporting_store_count DESC, category_values.normalized_category))[1] AS top_category_confidence,
            (array_agg(category_values.title_overlap_store_count ORDER BY category_values.supporting_store_count DESC, category_values.normalized_category))[1] AS top_category_title_overlap_count
           FROM category_values
          GROUP BY category_values.global_product_id
        )
 SELECT s.global_product_id,
    s.gtin,
    s.gtin14_key,
    s.source_record_count,
    s.store_count,
    s.records_missing_brand,
    s.records_missing_category,
    s.distinct_brand_count,
    s.distinct_category_count,
    COALESCE(br.brand_candidates, '[]'::jsonb) AS brand_candidates,
        CASE
            WHEN s.store_count >= 2 AND s.distinct_brand_count = 1 AND COALESCE(br.top_brand_store_count, 0) >= 2 THEN br.top_brand
            WHEN s.store_count >= 2 AND COALESCE(br.name_corroborated_candidate_count, 0) = 1 THEN br.name_corroborated_brand
            ELSE NULL::text
        END AS consensus_brand,
        CASE
            WHEN s.distinct_brand_count = 0 THEN 'no_evidence'::text
            WHEN s.store_count = 1 THEN 'single_store_only'::text
            WHEN s.distinct_brand_count = 1 AND COALESCE(br.top_brand_store_count, 0) >= 2 THEN 'multi_store_consensus'::text
            WHEN COALESCE(br.name_corroborated_candidate_count, 0) = 1 THEN 'name_corroborated_resolution'::text
            WHEN s.distinct_brand_count > 1 THEN 'conflict'::text
            ELSE 'single_store_unverified'::text
        END AS brand_resolution_status,
        CASE
            WHEN s.store_count >= 2 AND s.distinct_brand_count = 1 AND COALESCE(br.top_brand_store_count, 0) >= 2 THEN COALESCE(br.top_brand_store_count, 0)
            WHEN s.store_count >= 2 AND COALESCE(br.name_corroborated_candidate_count, 0) = 1 THEN COALESCE(br.name_corroborated_supporting_store_count, 0)
            ELSE COALESCE(br.top_brand_store_count, 0)
        END AS brand_supporting_store_count,
    COALESCE(cr.category_candidates, '[]'::jsonb) AS category_candidates,
        CASE
            WHEN s.distinct_category_count = 1 AND COALESCE(cr.top_category_store_count, 0) >= 2 AND COALESCE(cr.top_category_title_overlap_count, 0) = 0 THEN cr.top_category
            ELSE NULL::text
        END AS consensus_category,
        CASE
            WHEN s.distinct_category_count = 0 THEN 'no_evidence'::text
            WHEN s.store_count = 1 THEN 'single_store_only'::text
            WHEN s.distinct_category_count > 1 THEN 'conflict'::text
            WHEN COALESCE(cr.top_category_store_count, 0) >= 2 AND COALESCE(cr.top_category_title_overlap_count, 0) = 0 THEN 'multi_store_consensus'::text
            WHEN COALESCE(cr.top_category_title_overlap_count, 0) > 0 THEN 'category_matches_product_title'::text
            WHEN COALESCE(cr.top_category_confidence, 0::numeric) >= 0.80 AND (normalize_product_identity(cr.top_category) <> ALL (ARRAY['productos'::text, 'tienda online'::text, 'one'::text, 'zorro'::text, 'marcas'::text, 'inicio'::text, 'home'::text])) THEN 'single_store_hint'::text
            ELSE 'low_confidence_or_generic'::text
        END AS category_resolution_status,
        CASE
            WHEN s.distinct_category_count = 1 AND s.store_count >= 2 AND COALESCE(cr.top_category_confidence, 0::numeric) >= 0.80 AND COALESCE(cr.top_category_title_overlap_count, 0) = 0 AND (normalize_product_identity(cr.top_category) <> ALL (ARRAY['productos'::text, 'tienda online'::text, 'one'::text, 'zorro'::text, 'marcas'::text, 'inicio'::text, 'home'::text])) THEN cr.top_category
            ELSE NULL::text
        END AS category_hint,
    COALESCE(cr.top_category_store_count, 0) AS category_supporting_store_count,
    COALESCE(br.brand_name_match_store_count, 0) AS brand_name_corroborated_store_count,
    COALESCE(br.name_corroborated_candidate_count, 0) AS brand_name_corroborated_candidate_count,
        CASE
            WHEN COALESCE(cr.top_category_title_overlap_count, 0) > 0 THEN 0::numeric
            ELSE COALESCE(cr.top_category_confidence, 0::numeric)
        END AS category_hint_evidence_confidence
   FROM identity_stats s
     LEFT JOIN brand_rollup br USING (global_product_id)
     LEFT JOIN category_rollup cr USING (global_product_id);;

REVOKE ALL ON public.global_product_attribute_consensus FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.global_product_attribute_consensus TO service_role;


-- ===== SOURCE 20261219094036_category_context_feedback_loop.sql =====
alter table public.product_extraction_queue
  add column if not exists discovered_from text,
  add column if not exists category_id uuid references public.site_categories(id) on delete set null;

create index if not exists product_extraction_queue_category_id_idx
  on public.product_extraction_queue(category_id)
  where category_id is not null;

update public.product_extraction_queue q
set discovered_from = coalesce(q.discovered_from, c.discovered_from),
    category_id = coalesce(q.category_id, p.category_id),
    updated_at = now()
from public.site_crawl_candidates c
left join public.site_category_pages p
  on p.domain = c.domain
 and p.page_url = c.discovered_from
where c.candidate_type = 'product'
  and c.status = 'queued'
  and c.url = q.url
  and (q.discovered_from is null or q.category_id is null);

create or replace function public.admit_site_product_candidates(
  p_limit integer default 100,
  p_backlog_limit integer default 1000
)
returns integer
language plpgsql
security definer
set search_path to 'public'
as $function$
declare
  active_backlog integer := 0;
  capacity integer := 0;
  admitted integer := 0;
begin
  perform pg_advisory_xact_lock(hashtextextended('site_product_candidate_admission', 0));

  select count(*)::integer into active_backlog
  from public.product_extraction_queue
  where status in ('pending','processing');

  capacity := greatest(0,least(
    coalesce(p_limit,100),
    greatest(0,coalesce(p_backlog_limit,1000)-active_backlog)
  ));
  if capacity <= 0 then return 0; end if;

  with picked as materialized (
    select c.id,c.url,c.domain,c.discovered_from,p.category_id
    from public.site_crawl_candidates c
    left join public.site_category_pages p
      on p.domain = c.domain
     and p.page_url = c.discovered_from
    where c.candidate_type='product' and c.status='pending'
    order by c.first_seen_at,c.id
    for update of c skip locked
    limit capacity
  ),
  inserted as (
    insert into public.product_extraction_queue(
      url,discovered_from,category_id,status,attempts,max_attempts,
      next_attempt_at,locked_at,last_error,updated_at
    )
    select p.url,p.discovered_from,p.category_id,'pending',0,5,now(),null,null,now()
    from picked p
    on conflict(url) do update
      set discovered_from = coalesce(public.product_extraction_queue.discovered_from, excluded.discovered_from),
          category_id = coalesce(public.product_extraction_queue.category_id, excluded.category_id),
          updated_at = now()
      where public.product_extraction_queue.discovered_from is null
         or (public.product_extraction_queue.category_id is null and excluded.category_id is not null)
    returning url
  ),
  marked as (
    update public.site_crawl_candidates c
    set status='queued',last_seen_at=now()
    where c.id in (select id from picked)
      and (
        c.url in (select url from inserted)
        or exists(select 1 from public.product_extraction_queue q where q.url=c.url)
      )
    returning c.id
  )
  select count(*)::integer into admitted from inserted;

  return admitted;
end;
$function$;


-- ===== SOURCE 20261219094938_site_field_strategy_profiles.sql =====
-- Build an auditable per-domain/per-field strategy profile from real extraction evidence.
-- This is an observational recommendation layer only: it does not change extraction precedence.

create or replace view private.site_field_strategy_stats
with (security_invoker = true)
as
with field_observations as (
  select
    pe.domain,
    field_entry.key as field,
    nullif(field_entry.value->>'method', '') as method,
    case
      when coalesce(field_entry.value->>'confidence', '') ~ '^(0(\\.[0-9]+)?|1(\\.0+)?)$'
      then (field_entry.value->>'confidence')::numeric
      else null
    end as confidence,
    coalesce(pe.ai_used, false) as ai_used,
    coalesce(pe.ean_verified, false) as ean_verified,
    pe.status,
    pe.fetched_at
  from public.product_extractions pe
  cross join lateral jsonb_each(
    case
      when jsonb_typeof(pe.evidence) = 'object' then pe.evidence
      else '{}'::jsonb
    end
  ) as field_entry(key, value)
  where nullif(field_entry.value->>'method', '') is not null
)
select
  domain,
  field,
  method,
  count(*)::bigint as observations,
  count(*) filter (where not ai_used)::bigint as non_ai_observations,
  count(*) filter (where ai_used)::bigint as ai_observations,
  round(avg(confidence), 3) as avg_confidence,
  round(avg(confidence) filter (where not ai_used), 3) as avg_non_ai_confidence,
  count(*) filter (where field = 'ean' and ean_verified)::bigint as verified_ean_observations,
  count(*) filter (where status = 'complete')::bigint as complete_product_observations,
  max(fetched_at) as last_observed_at
from field_observations
group by domain, field, method;

create or replace view private.site_field_strategy_recommendations
with (security_invoker = true)
as
with eligible as (
  select
    stats.*,
    row_number() over (
      partition by domain, field
      order by
        case when field = 'ean' then verified_ean_observations else non_ai_observations end desc,
        avg_non_ai_confidence desc nulls last,
        observations desc,
        last_observed_at desc nulls last
    ) as method_rank
  from private.site_field_strategy_stats stats
  where
    (
      field = 'ean'
      and verified_ean_observations >= 3
      and avg_non_ai_confidence >= 0.75
    )
    or
    (
      field <> 'ean'
      and non_ai_observations >= 3
      and avg_non_ai_confidence >= 0.75
    )
)
select
  domain,
  field,
  method as preferred_method,
  observations,
  non_ai_observations,
  ai_observations,
  avg_confidence,
  avg_non_ai_confidence,
  verified_ean_observations,
  complete_product_observations,
  last_observed_at
from eligible
where method_rank = 1;

revoke all on private.site_field_strategy_stats from public, anon, authenticated;
revoke all on private.site_field_strategy_recommendations from public, anon, authenticated;
grant select on private.site_field_strategy_stats to service_role;
grant select on private.site_field_strategy_recommendations to service_role;

comment on view private.site_field_strategy_stats is
  'Observed field extraction methods by domain, including sample counts and confidence; does not execute strategies.';
comment on view private.site_field_strategy_recommendations is
  'Conservative per-domain field-method recommendations from at least three non-AI observations; informational until explicitly wired into worker precedence.';


-- ===== SOURCE 20261219095004_site_field_strategy_confidence_regex_fix.sql =====
create or replace view private.site_field_strategy_stats
with (security_invoker = true)
as
with field_observations as (
  select
    pe.domain,
    field_entry.key as field,
    nullif(field_entry.value->>'method', '') as method,
    case
      when coalesce(field_entry.value->>'confidence', '') ~ '^(0([.][0-9]+)?|1([.]0+)?)$'
      then (field_entry.value->>'confidence')::numeric
      else null
    end as confidence,
    coalesce(pe.ai_used, false) as ai_used,
    coalesce(pe.ean_verified, false) as ean_verified,
    pe.status,
    pe.fetched_at
  from public.product_extractions pe
  cross join lateral jsonb_each(
    case
      when jsonb_typeof(pe.evidence) = 'object' then pe.evidence
      else '{}'::jsonb
    end
  ) as field_entry(key, value)
  where nullif(field_entry.value->>'method', '') is not null
)
select
  domain,
  field,
  method,
  count(*)::bigint as observations,
  count(*) filter (where not ai_used)::bigint as non_ai_observations,
  count(*) filter (where ai_used)::bigint as ai_observations,
  round(avg(confidence), 3) as avg_confidence,
  round(avg(confidence) filter (where not ai_used), 3) as avg_non_ai_confidence,
  count(*) filter (where field = 'ean' and ean_verified)::bigint as verified_ean_observations,
  count(*) filter (where status = 'complete')::bigint as complete_product_observations,
  max(fetched_at) as last_observed_at
from field_observations
group by domain, field, method;

create or replace view private.site_field_strategy_recommendations
with (security_invoker = true)
as
with eligible as (
  select
    stats.*,
    row_number() over (
      partition by domain, field
      order by
        case when field = 'ean' then verified_ean_observations else non_ai_observations end desc,
        avg_non_ai_confidence desc nulls last,
        observations desc,
        last_observed_at desc nulls last
    ) as method_rank
  from private.site_field_strategy_stats stats
  where
    (
      field = 'ean'
      and verified_ean_observations >= 3
      and avg_non_ai_confidence >= 0.75
    )
    or
    (
      field <> 'ean'
      and non_ai_observations >= 3
      and avg_non_ai_confidence >= 0.75
    )
)
select
  domain,
  field,
  method as preferred_method,
  observations,
  non_ai_observations,
  ai_observations,
  avg_confidence,
  avg_non_ai_confidence,
  verified_ean_observations,
  complete_product_observations,
  last_observed_at
from eligible
where method_rank = 1;

revoke all on private.site_field_strategy_stats from public, anon, authenticated;
revoke all on private.site_field_strategy_recommendations from public, anon, authenticated;
grant select on private.site_field_strategy_stats to service_role;
grant select on private.site_field_strategy_recommendations to service_role;

comment on view private.site_field_strategy_stats is
  'Observed field extraction methods by domain, including sample counts and confidence; does not execute strategies.';
comment on view private.site_field_strategy_recommendations is
  'Conservative per-domain field-method recommendations from at least three non-AI observations; informational until explicitly wired into worker precedence.';


-- ===== SOURCE 20261219103723_site_extraction_health_view.sql =====
-- Read-only per-domain extraction health for operational diagnosis.
-- This view does not change queue behavior, retry policy, or extraction precedence.

CREATE OR REPLACE VIEW private.site_extraction_health AS
WITH recent_runs AS (
  SELECT
    lower(btrim(domain)) AS domain,
    status,
    NULLIF(lower(btrim(error_code)), '') AS error_code,
    duration_ms,
    COALESCE(ai_used, false) AS ai_used,
    created_at
  FROM public.product_extraction_runs
  WHERE created_at >= now() - interval '24 hours'
    AND NULLIF(btrim(domain), '') IS NOT NULL
)
SELECT
  domain,

  count(*) AS attempts_24h,
  count(*) FILTER (
    WHERE created_at >= now() - interval '1 hour'
  ) AS attempts_1h,

  count(*) FILTER (WHERE status = 'complete') AS complete_24h,
  count(*) FILTER (WHERE status = 'partial') AS partial_24h,
  count(*) FILTER (WHERE status = 'failed') AS failed_24h,

  count(*) FILTER (
    WHERE created_at >= now() - interval '1 hour' AND status = 'complete'
  ) AS complete_1h,
  count(*) FILTER (
    WHERE created_at >= now() - interval '1 hour' AND status = 'partial'
  ) AS partial_1h,
  count(*) FILTER (
    WHERE created_at >= now() - interval '1 hour' AND status = 'failed'
  ) AS failed_1h,

  round(
    100.0 * count(*) FILTER (
      WHERE created_at >= now() - interval '1 hour' AND status = 'complete'
    ) / NULLIF(count(*) FILTER (
      WHERE created_at >= now() - interval '1 hour'
    ), 0),
    1
  ) AS complete_rate_pct_1h,
  round(
    100.0 * count(*) FILTER (
      WHERE status = 'complete'
    ) / NULLIF(count(*), 0),
    1
  ) AS complete_rate_pct_24h,

  count(*) FILTER (
    WHERE created_at >= now() - interval '1 hour' AND error_code = 'http_403'
  ) AS http_403_1h,
  count(*) FILTER (
    WHERE error_code = 'http_403'
  ) AS http_403_24h,
  count(*) FILTER (
    WHERE created_at >= now() - interval '1 hour' AND error_code = 'empty_response'
  ) AS empty_response_1h,
  count(*) FILTER (
    WHERE error_code = 'empty_response'
  ) AS empty_response_24h,
  count(*) FILTER (
    WHERE created_at >= now() - interval '1 hour' AND error_code = 'fetch_timeout'
  ) AS fetch_timeout_1h,
  count(*) FILTER (
    WHERE error_code = 'fetch_timeout'
  ) AS fetch_timeout_24h,
  count(*) FILTER (
    WHERE created_at >= now() - interval '1 hour' AND error_code = 'http_404'
  ) AS http_404_1h,
  count(*) FILTER (
    WHERE error_code = 'http_404'
  ) AS http_404_24h,
  count(*) FILTER (
    WHERE created_at >= now() - interval '1 hour' AND error_code = 'http_500'
  ) AS http_500_1h,
  count(*) FILTER (
    WHERE error_code = 'http_500'
  ) AS http_500_24h,

  count(*) FILTER (WHERE ai_used) AS ai_attempts_24h,
  count(*) FILTER (
    WHERE created_at >= now() - interval '1 hour' AND ai_used
  ) AS ai_attempts_1h,

  round(avg(duration_ms)) AS avg_duration_ms_24h,
  round(
    percentile_cont(0.95) WITHIN GROUP (ORDER BY duration_ms)::numeric
  ) AS p95_duration_ms_24h,
  round(avg(duration_ms) FILTER (
    WHERE created_at >= now() - interval '1 hour'
  )) AS avg_duration_ms_1h,

  max(created_at) AS last_attempt_at,
  max(created_at) FILTER (WHERE status = 'complete') AS last_complete_at,
  max(created_at) FILTER (WHERE status = 'partial') AS last_partial_at,
  max(created_at) FILTER (WHERE status = 'failed') AS last_failed_at,
  max(created_at) FILTER (WHERE error_code IS NOT NULL) AS last_error_at,
  array_remove(array_agg(DISTINCT error_code), NULL) AS error_codes_24h
FROM recent_runs
GROUP BY domain;

COMMENT ON VIEW private.site_extraction_health IS
  'Read-only, per-domain extraction health over the last 1h and 24h. Diagnostic only; does not pause domains, retry jobs, bypass site access controls, or alter extractor precedence.';

REVOKE ALL ON TABLE private.site_extraction_health FROM PUBLIC, anon, authenticated;
GRANT SELECT ON TABLE private.site_extraction_health TO service_role;

-- ===== SOURCE 20261219104823_resolve_product_category_membership.sql =====
-- Resolve missing product category context only when catalog membership is unique.
-- Exact product URL membership is preferred. A single known category-route suffix is
-- allowed only when it matches the category's own canonical URL slug.
-- Ambiguous products remain unassigned; no category or subcategory is guessed.

CREATE OR REPLACE FUNCTION public.resolve_site_product_category_id(
  p_domain text,
  p_url text
)
RETURNS uuid
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
  v_domain text;
  v_url text;
  v_matches uuid[];
BEGIN
  v_domain := regexp_replace(lower(btrim(COALESCE(p_domain, ''))), '^www\.', '');
  v_url := lower(btrim(COALESCE(p_url, '')));
  v_url := regexp_replace(v_url, '[?#].*$', '');
  v_url := regexp_replace(v_url, '/+$', '');
  v_url := regexp_replace(v_url, '^(https?://)www\.', '\1');

  IF v_domain = '' OR v_url = '' THEN
    RETURN NULL;
  END IF;

  -- First pass: exact canonical product URL membership.
  SELECT array_agg(DISTINCT sc.id)
  INTO v_matches
  FROM public.site_categories sc
  CROSS JOIN LATERAL jsonb_array_elements_text(
    CASE
      WHEN jsonb_typeof(sc.signals->'product_url_keys') = 'array'
        THEN sc.signals->'product_url_keys'
      ELSE '[]'::jsonb
    END
  ) AS product_key(value)
  CROSS JOIN LATERAL (
    SELECT regexp_replace(
      regexp_replace(
        regexp_replace(lower(btrim(product_key.value)), '[?#].*$', ''),
        '/+$', ''
      ),
      '^(https?://)www\.', '\1'
    ) AS normalized_key
  ) normalized
  WHERE lower(regexp_replace(sc.domain, '^www\.', '')) = v_domain
    AND normalized.normalized_key = v_url;

  IF COALESCE(cardinality(v_matches), 0) = 1 THEN
    RETURN v_matches[1];
  ELSIF COALESCE(cardinality(v_matches), 0) > 1 THEN
    RETURN NULL;
  END IF;

  -- Second pass: some catalogs expose product links as /producto/slug/category-slug,
  -- while the canonical product URL is /producto/slug. Accept this only if the suffix
  -- exactly equals the final slug of the category's canonical URL.
  IF v_url !~ '^https?://[^/]+/producto/[^/]+$' THEN
    RETURN NULL;
  END IF;

  SELECT array_agg(DISTINCT sc.id)
  INTO v_matches
  FROM public.site_categories sc
  CROSS JOIN LATERAL jsonb_array_elements_text(
    CASE
      WHEN jsonb_typeof(sc.signals->'product_url_keys') = 'array'
        THEN sc.signals->'product_url_keys'
      ELSE '[]'::jsonb
    END
  ) AS product_key(value)
  CROSS JOIN LATERAL (
    SELECT regexp_replace(
      regexp_replace(
        regexp_replace(lower(btrim(product_key.value)), '[?#].*$', ''),
        '/+$', ''
      ),
      '^(https?://)www\.', '\1'
    ) AS normalized_key
  ) normalized
  CROSS JOIN LATERAL (
    SELECT regexp_replace(
      regexp_replace(
        regexp_replace(lower(btrim(sc.canonical_url)), '[?#].*$', ''),
        '/+$', ''
      ),
      '^(https?://)www\.', '\1'
    ) AS normalized_category_url
  ) category_url
  WHERE lower(regexp_replace(sc.domain, '^www\.', '')) = v_domain
    AND normalized.normalized_key ~ '^https?://[^/]+/producto/[^/]+/[^/]+$'
    AND regexp_replace(normalized.normalized_key, '/[^/]+$', '') = v_url
    AND regexp_replace(normalized.normalized_key, '^.*/', '') =
        regexp_replace(category_url.normalized_category_url, '^.*/', '');

  IF COALESCE(cardinality(v_matches), 0) = 1 THEN
    RETURN v_matches[1];
  END IF;

  -- Zero matches or multiple category matches: deliberately return NULL.
  RETURN NULL;
END;
$function$;

COMMENT ON FUNCTION public.resolve_site_product_category_id(text, text) IS
  'Returns a site_categories.id only for a unique exact product_url_keys match or a unique product URL with a matching category-route suffix. Ambiguous matches return NULL.';

REVOKE ALL ON FUNCTION public.resolve_site_product_category_id(text, text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.resolve_site_product_category_id(text, text)
  TO service_role;

-- Backfill only pending extraction jobs. Completed history and currently-processing
-- jobs are not rewritten; product_extractions rows are never changed by this migration.
WITH resolved AS (
  SELECT
    q.id,
    public.resolve_site_product_category_id(
      lower(regexp_replace(split_part(q.url, '/', 3), '^www[.]', '')),
      q.url
    ) AS category_id
  FROM public.product_extraction_queue q
  WHERE q.status = 'pending'
    AND q.category_id IS NULL
)
UPDATE public.product_extraction_queue q
SET category_id = resolved.category_id,
    updated_at = now()
FROM resolved
WHERE q.id = resolved.id
  AND resolved.category_id IS NOT NULL;

-- Future candidate admission keeps the existing source-page join as first priority,
-- and falls back to catalog product membership only when that mapping is unique.
CREATE OR REPLACE FUNCTION public.admit_site_product_candidates(
  p_limit integer DEFAULT 100,
  p_backlog_limit integer DEFAULT 1000
)
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
  active_backlog integer := 0;
  capacity integer := 0;
  admitted integer := 0;
BEGIN
  PERFORM pg_advisory_xact_lock(hashtextextended('site_product_candidate_admission', 0));

  SELECT count(*)::integer INTO active_backlog
  FROM public.product_extraction_queue
  WHERE status IN ('pending','processing');

  capacity := greatest(0, least(
    coalesce(p_limit,100),
    greatest(0,coalesce(p_backlog_limit,1000)-active_backlog)
  ));
  IF capacity <= 0 THEN RETURN 0; END IF;

  WITH picked AS MATERIALIZED (
    SELECT
      c.id,
      c.url,
      c.domain,
      c.discovered_from,
      coalesce(
        p.category_id,
        public.resolve_site_product_category_id(c.domain, c.url)
      ) AS category_id
    FROM public.site_crawl_candidates c
    LEFT JOIN public.site_category_pages p
      ON p.domain = c.domain
     AND p.page_url = c.discovered_from
    WHERE c.candidate_type='product'
      AND c.status='pending'
    ORDER BY c.first_seen_at,c.id
    FOR UPDATE OF c SKIP LOCKED
    LIMIT capacity
  ),
  inserted AS (
    INSERT INTO public.product_extraction_queue(
      url,discovered_from,category_id,status,attempts,max_attempts,
      next_attempt_at,locked_at,last_error,updated_at
    )
    SELECT
      p.url,p.discovered_from,p.category_id,'pending',0,5,now(),null,null,now()
    FROM picked p
    ON CONFLICT(url) DO UPDATE
      SET discovered_from = coalesce(public.product_extraction_queue.discovered_from, excluded.discovered_from),
          category_id = coalesce(public.product_extraction_queue.category_id, excluded.category_id),
          updated_at = now()
      WHERE public.product_extraction_queue.discovered_from IS NULL
         OR (public.product_extraction_queue.category_id IS NULL AND excluded.category_id IS NOT NULL)
    RETURNING url
  ),
  marked AS (
    UPDATE public.site_crawl_candidates c
    SET status='queued',last_seen_at=now()
    WHERE c.id IN (SELECT id FROM picked)
      AND (
        c.url IN (SELECT url FROM inserted)
        OR EXISTS(SELECT 1 FROM public.product_extraction_queue q WHERE q.url=c.url)
      )
    RETURNING c.id
  )
  SELECT count(*)::integer INTO admitted FROM inserted;

  RETURN admitted;
END;
$function$;


-- ===== SOURCE 20261219162556_domain_aware_category_page_claim.sql =====
-- Domain-fair category page claiming.
-- Each batch selects at most one page per domain and gives priority to the
-- domain with the oldest observed update, while preserving lease recovery and
-- row-level SKIP LOCKED behavior.

CREATE OR REPLACE FUNCTION public.claim_site_category_pages(p_limit integer DEFAULT 2)
RETURNS SETOF public.site_category_pages
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
BEGIN
  RETURN QUERY
  WITH domain_activity AS MATERIALIZED (
    SELECT p.domain, max(p.updated_at) AS last_activity
    FROM public.site_category_pages p
    GROUP BY p.domain
  ),
  ranked AS MATERIALIZED (
    SELECT
      p.id,
      p.domain,
      p.next_attempt_at,
      p.created_at,
      row_number() OVER (
        PARTITION BY p.domain
        ORDER BY p.next_attempt_at, p.created_at, p.id
      ) AS domain_rank
    FROM public.site_category_pages p
    WHERE (
      (p.status = 'pending' AND p.next_attempt_at <= now())
      OR
      (p.status = 'processing' AND p.locked_at < now() - interval '15 minutes')
    )
    AND p.attempts < p.max_attempts
    AND NOT EXISTS (
      SELECT 1
      FROM public.site_category_pages active
      WHERE active.domain = p.domain
        AND active.status = 'processing'
        AND active.locked_at >= now() - interval '15 minutes'
    )
  ),
  picked AS MATERIALIZED (
    SELECT p.id
    FROM public.site_category_pages p
    JOIN ranked r
      ON r.id = p.id
     AND r.domain_rank = 1
    JOIN domain_activity activity
      ON activity.domain = p.domain
    ORDER BY
      activity.last_activity ASC,
      r.next_attempt_at,
      r.created_at,
      p.domain,
      p.id
    FOR UPDATE OF p SKIP LOCKED
    LIMIT greatest(1, least(coalesce(p_limit, 2), 5))
  )
  UPDATE public.site_category_pages p
  SET status = 'processing',
      attempts = p.attempts + 1,
      locked_at = now(),
      updated_at = now()
  FROM picked
  WHERE p.id = picked.id
  RETURNING p.*;
END;
$function$;

COMMENT ON FUNCTION public.claim_site_category_pages(integer) IS
  'Claims at most one eligible category page per domain per batch, prioritizing least-recently-updated domains while retaining stale-lease recovery and SKIP LOCKED concurrency.';

REVOKE ALL ON FUNCTION public.claim_site_category_pages(integer) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.claim_site_category_pages(integer) TO service_role;


-- ===== SOURCE 20261219200344_domain_aware_product_extraction_claim.sql =====
-- Domain-fair product extraction queue claiming.
-- Each claim takes at most one pending product URL per domain, excludes domains
-- with a live extraction lease, and prioritizes domains with the oldest queue
-- activity. This keeps FIFO hot spots from monopolizing the worker pool.

CREATE OR REPLACE FUNCTION public.product_extraction_queue_domain(p_url text)
RETURNS text
LANGUAGE sql
IMMUTABLE
PARALLEL SAFE
SET search_path TO 'pg_catalog'
AS $function$
  SELECT COALESCE(
    NULLIF(
      regexp_replace(
        lower(split_part(split_part(split_part(coalesce(p_url, ''), '://', 2), '/', 1), ':', 1)),
        '^www[.]',
        ''
      ),
      ''
    ),
    'unknown'
  );
$function$;

CREATE INDEX IF NOT EXISTS product_extraction_queue_domain_ready_idx
  ON public.product_extraction_queue (
    public.product_extraction_queue_domain(url),
    next_attempt_at,
    created_at
  )
  WHERE status = 'pending';

CREATE INDEX IF NOT EXISTS product_extraction_queue_domain_active_idx
  ON public.product_extraction_queue (
    public.product_extraction_queue_domain(url),
    locked_at
  )
  WHERE status = 'processing';

CREATE OR REPLACE FUNCTION public.claim_product_extraction_jobs(p_limit integer DEFAULT 2)
RETURNS SETOF public.product_extraction_queue
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
BEGIN
  -- Preserve the existing stale-lease recovery behavior and retry delay.
  UPDATE public.product_extraction_queue
  SET status = 'pending',
      locked_at = NULL,
      updated_at = now(),
      next_attempt_at = now() + interval '1 minute',
      last_error = coalesce(last_error, 'worker_lease_expired')
  WHERE status = 'processing'
    AND locked_at < now() - interval '10 minutes';

  RETURN QUERY
  WITH domain_activity AS MATERIALIZED (
    SELECT
      public.product_extraction_queue_domain(q.url) AS domain,
      max(q.updated_at) AS last_activity
    FROM public.product_extraction_queue q
    GROUP BY public.product_extraction_queue_domain(q.url)
  ),
  ranked AS MATERIALIZED (
    SELECT
      q.id,
      public.product_extraction_queue_domain(q.url) AS domain,
      q.next_attempt_at,
      q.created_at,
      q.last_error,
      row_number() OVER (
        PARTITION BY public.product_extraction_queue_domain(q.url)
        ORDER BY
          CASE WHEN q.last_error LIKE 'revalidate_gtin_%' THEN 0 ELSE 1 END,
          q.next_attempt_at,
          q.created_at,
          q.id
      ) AS domain_rank
    FROM public.product_extraction_queue q
    WHERE q.status = 'pending'
      AND q.next_attempt_at <= now()
      AND q.attempts < q.max_attempts
      AND NOT EXISTS (
        SELECT 1
        FROM public.product_extraction_queue active
        WHERE active.status = 'processing'
          AND active.locked_at >= now() - interval '10 minutes'
          AND public.product_extraction_queue_domain(active.url) =
              public.product_extraction_queue_domain(q.url)
      )
  ),
  picked AS MATERIALIZED (
    SELECT q.id
    FROM public.product_extraction_queue q
    JOIN ranked r
      ON r.id = q.id
     AND r.domain_rank = 1
    JOIN domain_activity activity
      ON activity.domain = r.domain
    ORDER BY
      CASE WHEN q.last_error LIKE 'revalidate_gtin_%' THEN 0 ELSE 1 END,
      activity.last_activity ASC,
      r.next_attempt_at,
      r.created_at,
      r.domain,
      q.id
    FOR UPDATE OF q SKIP LOCKED
    LIMIT greatest(1, least(coalesce(p_limit, 2), 5))
  )
  UPDATE public.product_extraction_queue q
  SET status = 'processing',
      attempts = q.attempts + 1,
      locked_at = now(),
      updated_at = now()
  FROM picked
  WHERE q.id = picked.id
  RETURNING q.*;
END;
$function$;

COMMENT ON FUNCTION public.claim_product_extraction_jobs(integer) IS
  'Claims at most one product URL per domain per batch, excludes domains with live extraction leases, prioritizes least-recently-updated domains, and preserves revalidation priority, max attempts, stale-lease recovery and SKIP LOCKED concurrency.';

REVOKE ALL ON FUNCTION public.product_extraction_queue_domain(text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.product_extraction_queue_domain(text) TO service_role;
REVOKE ALL ON FUNCTION public.claim_product_extraction_jobs(integer) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.claim_product_extraction_jobs(integer) TO service_role;


-- ===== SOURCE 20261219223211_product_url_fallback_name_repair.sql =====
-- Repair product names that were incorrectly derived from terminal UUIDs.
-- This migration is intentionally narrow: only explicit URL-only fallback rows
-- with a UUID-shaped name, a terminal UUID path segment, and a simple ASCII
-- descriptive slug immediately before it are eligible.
--
-- Preserve the previous bad value and repair provenance in evidence. Do not
-- modify fetched_at, price, EAN, brand, category, status or global identity.

WITH source_rows AS (
  SELECT
    pe.id,
    pe.name AS legacy_name,
    pe.evidence,
    regexp_replace(
      split_part(split_part(pe.url, '#', 1), '?', 1),
      '^https?://[^/]+',
      '',
      'i'
    ) AS path
  FROM public.product_extractions pe
  WHERE pe.name ~* '^[0-9a-f]{8} [0-9a-f]{4} [0-9a-f]{4} [0-9a-f]{4} [0-9a-f]{12}$'
    AND pe.evidence -> 'name' ->> 'method' = 'product_url_slug'
    AND pe.evidence -> 'page_fetch_failure' ->> 'source' = 'url_only_fallback'
),
path_segments AS (
  SELECT
    id,
    legacy_name,
    evidence,
    array_remove(regexp_split_to_array(trim(both '/' FROM path), '/'), '') AS segments
  FROM source_rows
),
slug_candidates AS (
  SELECT
    id,
    legacy_name,
    evidence,
    segments[array_length(segments, 1) - 1] AS source_slug
  FROM path_segments
  WHERE array_length(segments, 1) >= 2
    AND segments[array_length(segments, 1)] ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
),
cleaned_slugs AS (
  SELECT
    id,
    legacy_name,
    evidence,
    regexp_replace(
      regexp_replace(source_slug, '^\d{3,10}[-_]', ''),
      '\.(html?|php|aspx?)$',
      '',
      'i'
    ) AS clean_slug
  FROM slug_candidates
  -- Keep the repair deliberately conservative. Percent-encoded, dotted,
  -- space-containing and otherwise ambiguous slugs are left untouched.
  WHERE source_slug ~ '^[A-Za-z0-9]+([-_][A-Za-z0-9]+)+$'
),
slug_words AS (
  SELECT
    s.id,
    s.legacy_name,
    s.evidence,
    w.word,
    w.ordinality
  FROM cleaned_slugs s
  CROSS JOIN LATERAL regexp_split_to_table(
    regexp_replace(s.clean_slug, '[-_]+', ' ', 'g'),
    '\s+'
  ) WITH ORDINALITY AS w(word, ordinality)
  WHERE w.word <> ''
),
repair_candidates AS (
  SELECT
    id,
    legacy_name,
    evidence,
    count(*) FILTER (WHERE word ~* '[a-z]') AS meaningful_word_count,
    string_agg(
      CASE
        WHEN word ~ '^[0-9]' THEN word
        ELSE upper(left(word, 1)) || substring(word FROM 2)
      END,
      ' ' ORDER BY ordinality
    ) AS repaired_name
  FROM slug_words
  GROUP BY id, legacy_name, evidence
),
repairable AS (
  SELECT *
  FROM repair_candidates
  WHERE meaningful_word_count >= 2
    AND NULLIF(btrim(repaired_name), '') IS NOT NULL
    AND lower(btrim(repaired_name)) NOT IN ('product', 'producto', 'productos', 'item', 'default', 'index')
)
UPDATE public.product_extractions pe
SET
  name = repairable.repaired_name,
  evidence = jsonb_set(
    jsonb_set(
      COALESCE(pe.evidence, '{}'::jsonb),
      '{name,legacy_value}',
      to_jsonb(repairable.legacy_name),
      true
    ),
    '{name,repair}',
    jsonb_build_object(
      'method', 'terminal_uuid_slug_repair',
      'source', 'previous_url_path_segment',
      'source_slug', regexp_replace(
        split_part(split_part(pe.url, '#', 1), '?', 1),
        '^.*/([^/]+)/[0-9a-f-]+/?$',
        E'\\1',
        'i'
      ),
      'repaired_at', now()
    ),
    true
  ),
  updated_at = now()
FROM repairable
WHERE pe.id = repairable.id
  AND pe.name = repairable.legacy_name;


-- ===== SOURCE 20261222061606_site_product_candidate_admission_performance.sql =====
-- Fast, non-blocking admission of discovered product candidates.
-- The global advisory lock still protects the 10k active-queue high-water mark,
-- but contending workers wait for at most 500 ms for the current small batch.
-- If that bounded wait expires they skip admission instead of reaching the
-- database statement timeout. Candidate selection is index-backed and category resolution happens
-- only after the small candidate batch has been claimed.

CREATE INDEX IF NOT EXISTS site_crawl_candidates_product_pending_admission_idx
  ON public.site_crawl_candidates (first_seen_at, id)
  WHERE candidate_type = 'product'
    AND status = 'pending';

CREATE INDEX IF NOT EXISTS site_category_pages_domain_page_url_admission_idx
  ON public.site_category_pages (domain, page_url)
  INCLUDE (category_id);

CREATE OR REPLACE FUNCTION public.admit_site_product_candidates(
  p_limit integer DEFAULT 100,
  p_backlog_limit integer DEFAULT 1000
)
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
  active_backlog integer := 0;
  capacity integer := 0;
  admitted integer := 0;
  lock_attempt integer;
  lock_acquired boolean := false;
BEGIN
  -- Preserve all three workers' normal admission throughput while bounding
  -- contention. With the indexed batch query this lock is normally held only
  -- briefly; a pathological holder cannot make peers wait until statement
  -- timeout. Twenty 25 ms polls give each worker at most 500 ms to acquire it.
  FOR lock_attempt IN 1..20 LOOP
    IF pg_try_advisory_xact_lock(
      hashtextextended('site_product_candidate_admission', 0)
    ) THEN
      lock_acquired := true;
      EXIT;
    END IF;

    IF lock_attempt < 20 THEN
      PERFORM pg_sleep(0.025);
    END IF;
  END LOOP;

  IF NOT lock_acquired THEN
    RETURN 0;
  END IF;

  SELECT count(*)::integer
  INTO active_backlog
  FROM public.product_extraction_queue
  WHERE status IN ('pending', 'processing');

  capacity := greatest(0, least(
    coalesce(p_limit, 100),
    greatest(0, coalesce(p_backlog_limit, 1000) - active_backlog)
  ));

  IF capacity <= 0 THEN
    RETURN 0;
  END IF;

  -- First lock and select only the IDs needed for this batch. The partial
  -- (first_seen_at, id) index avoids sorting/scanning the full pending corpus.
  WITH picked_ids AS MATERIALIZED (
    SELECT c.id
    FROM public.site_crawl_candidates c
    WHERE c.candidate_type = 'product'
      AND c.status = 'pending'
    ORDER BY c.first_seen_at, c.id
    FOR UPDATE OF c SKIP LOCKED
    LIMIT capacity
  ),
  -- Resolve page/category context only for the already-limited rows. The
  -- composite page index makes each source-page lookup a small indexed probe.
  picked AS MATERIALIZED (
    SELECT
      c.id,
      c.url,
      c.domain,
      c.discovered_from,
      p.category_id AS source_category_id
    FROM picked_ids selected
    JOIN public.site_crawl_candidates c
      ON c.id = selected.id
    LEFT JOIN public.site_category_pages p
      ON p.domain = c.domain
     AND p.page_url = c.discovered_from
  ),
  inserted AS (
    INSERT INTO public.product_extraction_queue(
      url,
      discovered_from,
      category_id,
      status,
      attempts,
      max_attempts,
      next_attempt_at,
      locked_at,
      last_error,
      updated_at
    )
    SELECT
      p.url,
      p.discovered_from,
      coalesce(
        p.source_category_id,
        public.resolve_site_product_category_id(p.domain, p.url)
      ),
      'pending',
      0,
      5,
      now(),
      null,
      null,
      now()
    FROM picked p
    ON CONFLICT (url) DO UPDATE
      SET discovered_from = coalesce(
            public.product_extraction_queue.discovered_from,
            excluded.discovered_from
          ),
          category_id = coalesce(
            public.product_extraction_queue.category_id,
            excluded.category_id
          ),
          updated_at = now()
      WHERE public.product_extraction_queue.discovered_from IS NULL
         OR (
           public.product_extraction_queue.category_id IS NULL
           AND excluded.category_id IS NOT NULL
         )
    RETURNING url
  ),
  marked AS (
    UPDATE public.site_crawl_candidates c
    SET status = 'queued',
        last_seen_at = now()
    WHERE c.id IN (SELECT id FROM picked)
      AND (
        c.url IN (SELECT url FROM inserted)
        OR EXISTS (
          SELECT 1
          FROM public.product_extraction_queue q
          WHERE q.url = c.url
        )
      )
    RETURNING c.id
  )
  SELECT count(*)::integer
  INTO admitted
  FROM inserted;

  RETURN admitted;
END;
$function$;

COMMENT ON FUNCTION public.admit_site_product_candidates(integer, integer) IS
  'Bounded-wait product-candidate admission. Uses a partial ordered candidate index, resolves category context only for the selected batch, preserves source-page category precedence, and enforces the active extraction backlog high-water mark. A contending worker polls for at most 500 ms, then returns zero and may continue claiming already-admitted work.';

REVOKE ALL ON FUNCTION public.admit_site_product_candidates(integer, integer)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.admit_site_product_candidates(integer, integer)
  TO service_role;


-- ===== SOURCE 20261222063515_category_page_claim_performance.sql =====
-- Faster, domain-fair category-page claims.
-- Separate partial indexes let PostgreSQL locate due pending pages and stale
-- processing leases without scanning the entire category-page table.

CREATE INDEX IF NOT EXISTS site_category_pages_pending_domain_ready_idx
  ON public.site_category_pages (domain, next_attempt_at, created_at, id)
  WHERE status = 'pending';

CREATE INDEX IF NOT EXISTS site_category_pages_processing_domain_lock_idx
  ON public.site_category_pages (domain, locked_at)
  WHERE status = 'processing';

CREATE OR REPLACE FUNCTION public.claim_site_category_pages(p_limit integer DEFAULT 2)
RETURNS SETOF public.site_category_pages
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
BEGIN
  RETURN QUERY
  WITH eligible AS MATERIALIZED (
    -- Use the pending-only partial index for due pages.
    SELECT p.id, p.domain, p.next_attempt_at, p.created_at
    FROM public.site_category_pages p
    WHERE p.status = 'pending'
      AND p.next_attempt_at <= now()
      AND p.attempts < p.max_attempts

    UNION ALL

    -- Recover expired leases separately; processing rows are a much smaller
    -- set and the partial processing index also supports the live-lease test.
    SELECT p.id, p.domain, p.next_attempt_at, p.created_at
    FROM public.site_category_pages p
    WHERE p.status = 'processing'
      AND p.locked_at < now() - interval '15 minutes'
      AND p.attempts < p.max_attempts
  ),
  active_domains AS MATERIALIZED (
    SELECT DISTINCT p.domain
    FROM public.site_category_pages p
    WHERE p.status = 'processing'
      AND p.locked_at >= now() - interval '15 minutes'
  ),
  domain_activity AS MATERIALIZED (
    SELECT p.domain, max(p.updated_at) AS last_activity
    FROM public.site_category_pages p
    GROUP BY p.domain
  ),
  one_per_domain AS MATERIALIZED (
    -- A live lease excludes every sibling. Otherwise keep the earliest
    -- eligible page for that domain, whether pending or a stale lease.
    SELECT DISTINCT ON (e.domain)
      e.id,
      e.domain,
      e.next_attempt_at,
      e.created_at
    FROM eligible e
    WHERE NOT EXISTS (
      SELECT 1
      FROM active_domains a
      WHERE a.domain = e.domain
    )
    ORDER BY e.domain, e.next_attempt_at, e.created_at, e.id
  ),
  picked AS MATERIALIZED (
    SELECT p.id
    FROM public.site_category_pages p
    JOIN one_per_domain chosen
      ON chosen.id = p.id
    JOIN domain_activity activity
      ON activity.domain = chosen.domain
    ORDER BY
      activity.last_activity ASC,
      chosen.next_attempt_at,
      chosen.created_at,
      chosen.domain,
      chosen.id
    FOR UPDATE OF p SKIP LOCKED
    LIMIT greatest(1, least(coalesce(p_limit, 2), 5))
  )
  UPDATE public.site_category_pages p
  SET status = 'processing',
      attempts = p.attempts + 1,
      locked_at = now(),
      updated_at = now()
  FROM picked
  WHERE p.id = picked.id
  RETURNING p.*;
END;
$function$;

COMMENT ON FUNCTION public.claim_site_category_pages(integer) IS
  'Index-backed domain-fair category-page claims. Separates due pending pages from expired processing leases, excludes domains with live leases, keeps one eligible page per domain per batch, prioritizes least-recently-updated domains, and preserves SKIP LOCKED concurrency.';

REVOKE ALL ON FUNCTION public.claim_site_category_pages(integer) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.claim_site_category_pages(integer) TO service_role;

-- ===== SOURCE 20261222183102_product_extraction_queue_backlog_counter.sql =====
-- Exact, transactionally maintained count of pending + processing extraction jobs.
-- A fixed 10,000 hard ceiling is retained; workers may request a lower limit.
SET lock_timeout = '1500ms';
SET statement_timeout = '15s';

CREATE SCHEMA IF NOT EXISTS private AUTHORIZATION postgres;

CREATE TABLE IF NOT EXISTS private.product_extraction_queue_backlog_state (
  singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton),
  active_count bigint NOT NULL DEFAULT 0 CHECK (active_count >= 0),
  hard_limit integer NOT NULL DEFAULT 10000 CHECK (hard_limit = 10000),
  initialized boolean NOT NULL DEFAULT false,
  initialized_at timestamptz,
  updated_at timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE private.product_extraction_queue_backlog_state ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE private.product_extraction_queue_backlog_state
  FROM PUBLIC, anon, authenticated, service_role;

-- Keep the state row available before installing triggers. During the brief bootstrap
-- phase triggers serialize on this row but leave active_count untouched; the
-- following reconciliation seeds the exact count and flips initialized=true.
INSERT INTO private.product_extraction_queue_backlog_state (
  singleton, active_count, hard_limit, initialized, initialized_at, updated_at
)
VALUES (true, 0, 10000, false, null, clock_timestamp())
ON CONFLICT (singleton) DO NOTHING;

CREATE OR REPLACE FUNCTION private.maintain_product_extraction_queue_backlog_state()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  old_active integer := 0;
  new_active integer := 0;
  delta integer := 0;
BEGIN
  IF TG_OP = 'INSERT' THEN
    new_active := CASE WHEN NEW.status IN ('pending', 'processing') THEN 1 ELSE 0 END;
  ELSIF TG_OP = 'DELETE' THEN
    old_active := CASE WHEN OLD.status IN ('pending', 'processing') THEN 1 ELSE 0 END;
  ELSE
    old_active := CASE WHEN OLD.status IN ('pending', 'processing') THEN 1 ELSE 0 END;
    new_active := CASE WHEN NEW.status IN ('pending', 'processing') THEN 1 ELSE 0 END;
  END IF;

  delta := new_active - old_active;
  IF delta <> 0 THEN
    UPDATE private.product_extraction_queue_backlog_state
    SET active_count = CASE
          WHEN initialized THEN active_count + delta
          ELSE active_count
        END,
        updated_at = pg_catalog.clock_timestamp()
    WHERE singleton
      -- This is the final global guard for every writer, including direct
      -- enqueues that do not use admit_site_product_candidates(). The
      -- singleton UPDATE serializes concurrent status transitions/inserts;
      -- PostgreSQL rechecks this predicate after waiting for the row lock.
      AND (
        NOT initialized
        OR delta <= 0
        OR active_count + delta <= hard_limit
      );

    IF NOT FOUND THEN
      IF EXISTS (
        SELECT 1
        FROM private.product_extraction_queue_backlog_state
        WHERE singleton
      ) THEN
        RAISE EXCEPTION USING
          ERRCODE = 'P0001',
          MESSAGE = 'active product extraction queue hard limit (10000) exceeded';
      END IF;

      RAISE EXCEPTION 'product extraction queue backlog counter is missing';
    END IF;
  END IF;

  RETURN NULL;
END;
$function$;

CREATE OR REPLACE FUNCTION private.reset_product_extraction_queue_backlog_state()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
BEGIN
  UPDATE private.product_extraction_queue_backlog_state
  SET active_count = 0,
      updated_at = pg_catalog.clock_timestamp()
  WHERE singleton;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'product extraction queue backlog counter is not initialized';
  END IF;

  RETURN NULL;
END;
$function$;

REVOKE ALL ON FUNCTION private.maintain_product_extraction_queue_backlog_state()
  FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION private.reset_product_extraction_queue_backlog_state()
  FROM PUBLIC, anon, authenticated, service_role;

DO $triggers$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_catalog.pg_trigger
    WHERE tgrelid = 'public.product_extraction_queue'::regclass
      AND tgname = 'product_extraction_queue_backlog_state_row_trg'
      AND NOT tgisinternal
  ) THEN
    EXECUTE 'CREATE TRIGGER product_extraction_queue_backlog_state_row_trg
      AFTER INSERT OR UPDATE OF status OR DELETE
      ON public.product_extraction_queue
      FOR EACH ROW
      EXECUTE FUNCTION private.maintain_product_extraction_queue_backlog_state()';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_catalog.pg_trigger
    WHERE tgrelid = 'public.product_extraction_queue'::regclass
      AND tgname = 'product_extraction_queue_backlog_state_truncate_trg'
      AND NOT tgisinternal
  ) THEN
    EXECUTE 'CREATE TRIGGER product_extraction_queue_backlog_state_truncate_trg
      AFTER TRUNCATE
      ON public.product_extraction_queue
      FOR EACH STATEMENT
      EXECUTE FUNCTION private.reset_product_extraction_queue_backlog_state()';
  END IF;
END;
$triggers$;

-- Serialize the exact one-time reconciliation against all active-status changes.
-- The row trigger updates (or waits on) this same singleton row. If it commits
-- before this lock, the count sees its queue change; if it starts after the lock,
-- it waits and applies its delta after initialized=true is committed.
DO $initialize$
DECLARE
  exact_active_count bigint;
BEGIN
  PERFORM 1
  FROM private.product_extraction_queue_backlog_state
  WHERE singleton
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'product extraction queue backlog state row is missing';
  END IF;

  SELECT count(*)::bigint
  INTO exact_active_count
  FROM public.product_extraction_queue
  WHERE status IN ('pending', 'processing');

  UPDATE private.product_extraction_queue_backlog_state
  SET active_count = exact_active_count,
      hard_limit = 10000,
      initialized = true,
      initialized_at = pg_catalog.clock_timestamp(),
      updated_at = pg_catalog.clock_timestamp()
  WHERE singleton;
END;
$initialize$;

CREATE OR REPLACE FUNCTION public.admit_site_product_candidates(
  p_limit integer DEFAULT 100,
  p_backlog_limit integer DEFAULT 1000
)
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
  active_backlog bigint := 0;
  hard_limit integer := 10000;
  capacity integer := 0;
  admitted integer := 0;
  lock_attempt integer;
  lock_acquired boolean := false;
BEGIN
  -- Serialize all candidate-admission workers. Other queue writers are
  -- accounted for by the row trigger; no queue-wide COUNT is needed here.
  FOR lock_attempt IN 1..20 LOOP
    IF pg_try_advisory_xact_lock(
      hashtextextended('site_product_candidate_admission', 0)
    ) THEN
      lock_acquired := true;
      EXIT;
    END IF;

    IF lock_attempt < 20 THEN
      PERFORM pg_sleep(0.025);
    END IF;
  END LOOP;

  IF NOT lock_acquired THEN
    RETURN 0;
  END IF;

  SELECT state.active_count, state.hard_limit
  INTO active_backlog, hard_limit
  FROM private.product_extraction_queue_backlog_state AS state
  WHERE state.singleton
    AND state.initialized;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'product extraction queue backlog counter is missing';
  END IF;

  capacity := greatest(0, least(
    coalesce(p_limit, 100),
    greatest(
      0,
      least(coalesce(p_backlog_limit, 1000), hard_limit)::bigint - active_backlog
    )::integer
  ));

  IF capacity <= 0 THEN
    RETURN 0;
  END IF;

  -- First lock and select only the IDs needed for this batch. The partial
  -- (first_seen_at, id) index avoids sorting/scanning the full pending corpus.
  WITH picked_ids AS MATERIALIZED (
    SELECT c.id
    FROM public.site_crawl_candidates c
    WHERE c.candidate_type = 'product'
      AND c.status = 'pending'
    ORDER BY c.first_seen_at, c.id
    FOR UPDATE OF c SKIP LOCKED
    LIMIT capacity
  ),
  -- Resolve page/category context only for the already-limited rows.
  picked AS MATERIALIZED (
    SELECT
      c.id,
      c.url,
      c.domain,
      c.discovered_from,
      p.category_id AS source_category_id
    FROM picked_ids selected
    JOIN public.site_crawl_candidates c
      ON c.id = selected.id
    LEFT JOIN public.site_category_pages p
      ON p.domain = c.domain
     AND p.page_url = c.discovered_from
  ),
  inserted AS (
    INSERT INTO public.product_extraction_queue(
      url,
      discovered_from,
      category_id,
      status,
      attempts,
      max_attempts,
      next_attempt_at,
      locked_at,
      last_error,
      updated_at
    )
    SELECT
      p.url,
      p.discovered_from,
      coalesce(
        p.source_category_id,
        public.resolve_site_product_category_id(p.domain, p.url)
      ),
      'pending',
      0,
      5,
      now(),
      null,
      null,
      now()
    FROM picked p
    ON CONFLICT (url) DO UPDATE
      SET discovered_from = coalesce(
            public.product_extraction_queue.discovered_from,
            excluded.discovered_from
          ),
          category_id = coalesce(
            public.product_extraction_queue.category_id,
            excluded.category_id
          ),
          updated_at = now()
      WHERE public.product_extraction_queue.discovered_from IS NULL
         OR (
           public.product_extraction_queue.category_id IS NULL
           AND excluded.category_id IS NOT NULL
         )
    RETURNING url
  ),
  marked AS (
    UPDATE public.site_crawl_candidates c
    SET status = 'queued',
        last_seen_at = now()
    WHERE c.id IN (SELECT id FROM picked)
      AND (
        c.url IN (SELECT url FROM inserted)
        OR EXISTS (
          SELECT 1
          FROM public.product_extraction_queue q
          WHERE q.url = c.url
        )
      )
    RETURNING c.id
  )
  SELECT count(*)::integer
  INTO admitted
  FROM inserted;

  RETURN admitted;
END;
$function$;

COMMENT ON TABLE private.product_extraction_queue_backlog_state IS
  'Exact transactional count of pending + processing product extraction jobs; hard_limit remains fixed at 10000. initialized=false prevents candidate admission during an incomplete bootstrap.';

COMMENT ON FUNCTION public.admit_site_product_candidates(integer, integer) IS
  'Bounded-wait product-candidate admission. Reads an exact private counter maintained by queue status triggers instead of counting the active queue; preserves the 10,000 hard high-water limit, the caller lower limit, indexed candidate selection, category context and the 500 ms admission lock wait.';

REVOKE ALL ON FUNCTION public.admit_site_product_candidates(integer, integer)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.admit_site_product_candidates(integer, integer)
  TO service_role;

RESET lock_timeout;
RESET statement_timeout;


-- ===== SOURCE 20261222183434_domain_fair_claim_cost_reduction.sql =====
SET lock_timeout = '1500ms';
SET statement_timeout = '15s';

-- Replace per-claim full-queue domain aggregation with a compact activity ledger.
CREATE SCHEMA IF NOT EXISTS private AUTHORIZATION postgres;
GRANT USAGE ON SCHEMA private TO service_role;
-- Each claim updates one row per selected domain in the same transaction.
-- Unseen domains sort first; previously claimed domains rotate by last_claimed_at.

CREATE TABLE IF NOT EXISTS private.site_category_domain_claim_activity (
  domain text PRIMARY KEY,
  last_claimed_at timestamptz NOT NULL
);
ALTER TABLE private.site_category_domain_claim_activity ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON private.site_category_domain_claim_activity FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON private.site_category_domain_claim_activity TO service_role;

CREATE TABLE IF NOT EXISTS private.product_extraction_domain_claim_activity (
  domain text PRIMARY KEY,
  last_claimed_at timestamptz NOT NULL
);
ALTER TABLE private.product_extraction_domain_claim_activity ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON private.product_extraction_domain_claim_activity FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON private.product_extraction_domain_claim_activity TO service_role;

-- These partial indexes locate active and expired leases by lock time without
-- scanning the whole queue. Existing (domain, locked_at) indexes still support
-- exact-domain lease exclusion.
CREATE INDEX IF NOT EXISTS site_category_pages_processing_lease_idx
  ON public.site_category_pages (locked_at, domain)
  WHERE status = 'processing';

CREATE INDEX IF NOT EXISTS product_extraction_queue_processing_lease_idx
  ON public.product_extraction_queue (
    locked_at,
    public.product_extraction_queue_domain(url)
  )
  WHERE status = 'processing';

CREATE OR REPLACE FUNCTION public.claim_site_category_pages(p_limit integer DEFAULT 2)
RETURNS SETOF public.site_category_pages
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
BEGIN
  RETURN QUERY
  WITH eligible AS MATERIALIZED (
    SELECT p.id, p.domain, p.next_attempt_at, p.created_at
    FROM public.site_category_pages p
    WHERE p.status = 'pending'
      AND p.next_attempt_at <= now()
      AND p.attempts < p.max_attempts

    UNION ALL

    SELECT p.id, p.domain, p.next_attempt_at, p.created_at
    FROM public.site_category_pages p
    WHERE p.status = 'processing'
      AND p.locked_at < now() - interval '15 minutes'
      AND p.attempts < p.max_attempts
  ),
  active_domains AS MATERIALIZED (
    SELECT DISTINCT p.domain
    FROM public.site_category_pages p
    WHERE p.status = 'processing'
      AND p.locked_at >= now() - interval '15 minutes'
  ),
  one_per_domain AS MATERIALIZED (
    SELECT DISTINCT ON (e.domain)
      e.id,
      e.domain,
      e.next_attempt_at,
      e.created_at
    FROM eligible e
    WHERE NOT EXISTS (
      SELECT 1
      FROM active_domains a
      WHERE a.domain = e.domain
    )
    ORDER BY e.domain, e.next_attempt_at, e.created_at, e.id
  ),
  picked AS MATERIALIZED (
    SELECT p.id, chosen.domain
    FROM public.site_category_pages p
    JOIN one_per_domain chosen
      ON chosen.id = p.id
    LEFT JOIN private.site_category_domain_claim_activity activity
      ON activity.domain = chosen.domain
    ORDER BY
      coalesce(activity.last_claimed_at, '-infinity'::timestamptz),
      chosen.next_attempt_at,
      chosen.created_at,
      chosen.domain,
      chosen.id
    FOR UPDATE OF p SKIP LOCKED
    LIMIT greatest(1, least(coalesce(p_limit, 2), 5))
  ),
  updated AS (
    UPDATE public.site_category_pages p
    SET status = 'processing',
        attempts = p.attempts + 1,
        locked_at = now(),
        updated_at = now()
    FROM picked
    WHERE p.id = picked.id
    RETURNING p.*
  ),
  activity_write AS (
    INSERT INTO private.site_category_domain_claim_activity(domain, last_claimed_at)
    SELECT DISTINCT u.domain, now()
    FROM updated u
    ON CONFLICT (domain) DO UPDATE
      SET last_claimed_at = excluded.last_claimed_at
    RETURNING domain
  )
  SELECT updated.*
  FROM updated
  CROSS JOIN (SELECT count(*) FROM activity_write) activity_written;
END;
$function$;

COMMENT ON FUNCTION public.claim_site_category_pages(integer) IS
  'Domain-fair category-page claims using a transactional last-claimed domain ledger. Avoids a full site_category_pages domain-activity aggregation on every worker call; preserves one page per domain, live-lease exclusion, stale-lease recovery and SKIP LOCKED.';

CREATE OR REPLACE FUNCTION public.claim_product_extraction_jobs(p_limit integer DEFAULT 2)
RETURNS SETOF public.product_extraction_queue
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
BEGIN
  -- Preserve stale-lease recovery and retry delay; the partial lock-time index
  -- makes this scan proportional to processing leases, not the full queue.
  UPDATE public.product_extraction_queue
  SET status = 'pending',
      locked_at = NULL,
      updated_at = now(),
      next_attempt_at = now() + interval '1 minute',
      last_error = coalesce(last_error, 'worker_lease_expired')
  WHERE status = 'processing'
    AND locked_at < now() - interval '10 minutes';

  RETURN QUERY
  WITH active_domains AS MATERIALIZED (
    SELECT DISTINCT public.product_extraction_queue_domain(q.url) AS domain
    FROM public.product_extraction_queue q
    WHERE q.status = 'processing'
      AND q.locked_at >= now() - interval '10 minutes'
  ),
  pending_candidates AS MATERIALIZED (
    -- Compute the normalized domain once per due pending row. The ready index
    -- bounds this to the pending, due portion of the queue.
    SELECT
      q.id,
      public.product_extraction_queue_domain(q.url) AS domain,
      q.next_attempt_at,
      q.created_at,
      q.last_error
    FROM public.product_extraction_queue q
    WHERE q.status = 'pending'
      AND q.next_attempt_at <= now()
      AND q.attempts < q.max_attempts
  ),
  ranked AS MATERIALIZED (
    SELECT
      c.id,
      c.domain,
      c.next_attempt_at,
      c.created_at,
      c.last_error,
      row_number() OVER (
        PARTITION BY c.domain
        ORDER BY
          CASE WHEN c.last_error LIKE 'revalidate_gtin_%' THEN 0 ELSE 1 END,
          c.next_attempt_at,
          c.created_at,
          c.id
      ) AS domain_rank
    FROM pending_candidates c
    WHERE NOT EXISTS (
      SELECT 1
      FROM active_domains a
      WHERE a.domain = c.domain
    )
  ),
  picked AS MATERIALIZED (
    SELECT q.id, r.domain
    FROM public.product_extraction_queue q
    JOIN ranked r
      ON r.id = q.id
     AND r.domain_rank = 1
    LEFT JOIN private.product_extraction_domain_claim_activity activity
      ON activity.domain = r.domain
    ORDER BY
      CASE WHEN r.last_error LIKE 'revalidate_gtin_%' THEN 0 ELSE 1 END,
      coalesce(activity.last_claimed_at, '-infinity'::timestamptz),
      r.next_attempt_at,
      r.created_at,
      r.domain,
      q.id
    FOR UPDATE OF q SKIP LOCKED
    LIMIT greatest(1, least(coalesce(p_limit, 2), 5))
  ),
  updated AS (
    UPDATE public.product_extraction_queue q
    SET status = 'processing',
        attempts = q.attempts + 1,
        locked_at = now(),
        updated_at = now()
    FROM picked
    WHERE q.id = picked.id
    RETURNING q.*
  ),
  activity_write AS (
    INSERT INTO private.product_extraction_domain_claim_activity(domain, last_claimed_at)
    SELECT DISTINCT public.product_extraction_queue_domain(u.url), now()
    FROM updated u
    ON CONFLICT (domain) DO UPDATE
      SET last_claimed_at = excluded.last_claimed_at
    RETURNING domain
  )
  SELECT updated.*
  FROM updated
  CROSS JOIN (SELECT count(*) FROM activity_write) activity_written;
END;
$function$;

COMMENT ON FUNCTION public.claim_product_extraction_jobs(integer) IS
  'Domain-fair product extraction claims using a transactional last-claimed domain ledger. Avoids a full product_extraction_queue domain-activity aggregation and repeated per-row domain parsing; preserves revalidation priority, active-domain exclusion, stale-lease recovery, max attempts and SKIP LOCKED.';

REVOKE ALL ON FUNCTION public.claim_site_category_pages(integer) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.claim_site_category_pages(integer) TO service_role;
REVOKE ALL ON FUNCTION public.claim_product_extraction_jobs(integer) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.claim_product_extraction_jobs(integer) TO service_role;

RESET lock_timeout;
RESET statement_timeout;


-- ===== SOURCE 20261223012629_gemini_multi_project_key_pool.sql =====
SET lock_timeout = '1500ms';
SET statement_timeout = '15s';

CREATE SCHEMA IF NOT EXISTS private AUTHORIZATION postgres;
GRANT USAGE ON SCHEMA private TO service_role;

CREATE TABLE IF NOT EXISTS private.gemini_project_quota_state (
  quota_project_id text NOT NULL,
  project_label text NOT NULL,
  model text NOT NULL,
  rpm_limit integer NOT NULL DEFAULT 0 CHECK (rpm_limit >= 0),
  tpm_limit bigint NOT NULL DEFAULT 0 CHECK (tpm_limit >= 0),
  rpd_limit integer NOT NULL DEFAULT 0 CHECK (rpd_limit >= 0),
  daily_input_token_limit bigint NOT NULL DEFAULT 80000 CHECK (daily_input_token_limit > 0),
  daily_output_token_limit bigint NOT NULL DEFAULT 10000 CHECK (daily_output_token_limit > 0),
  usage_day date NOT NULL,
  requests_today integer NOT NULL DEFAULT 0,
  input_tokens_today bigint NOT NULL DEFAULT 0,
  output_tokens_today bigint NOT NULL DEFAULT 0,
  minute_bucket timestamptz NOT NULL,
  requests_this_minute integer NOT NULL DEFAULT 0,
  input_tokens_this_minute bigint NOT NULL DEFAULT 0,
  cooldown_until timestamptz,
  cooldown_reason text,
  last_requested_at timestamptz,
  last_success_at timestamptz,
  last_error_at timestamptz,
  last_http_status integer,
  last_error_code text,
  updated_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (quota_project_id, model)
);

ALTER TABLE private.gemini_project_quota_state ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON private.gemini_project_quota_state FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, UPDATE ON private.gemini_project_quota_state TO service_role;

CREATE TABLE IF NOT EXISTS private.gemini_api_credential_state (
  credential_id text PRIMARY KEY,
  credential_label text NOT NULL,
  quota_project_id text NOT NULL,
  enabled boolean NOT NULL DEFAULT true,
  disabled_until timestamptz,
  disable_reason text,
  requests_total bigint NOT NULL DEFAULT 0,
  successes_total bigint NOT NULL DEFAULT 0,
  failures_total bigint NOT NULL DEFAULT 0,
  input_tokens_total bigint NOT NULL DEFAULT 0,
  output_tokens_total bigint NOT NULL DEFAULT 0,
  last_used_at timestamptz,
  last_success_at timestamptz,
  last_http_status integer,
  last_error_code text,
  updated_at timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE private.gemini_api_credential_state ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON private.gemini_api_credential_state FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, UPDATE ON private.gemini_api_credential_state TO service_role;

CREATE TABLE IF NOT EXISTS private.gemini_api_usage_events (
  id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  credential_id text NOT NULL,
  credential_label text NOT NULL,
  quota_project_id text NOT NULL,
  model text NOT NULL,
  outcome text NOT NULL,
  http_status integer,
  input_tokens integer NOT NULL DEFAULT 0,
  output_tokens integer NOT NULL DEFAULT 0,
  reserved_input_tokens integer NOT NULL DEFAULT 0,
  reserved_output_tokens integer NOT NULL DEFAULT 0,
  error_code text,
  retry_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS gemini_api_usage_events_created_idx
  ON private.gemini_api_usage_events (created_at DESC);
CREATE INDEX IF NOT EXISTS gemini_api_usage_events_project_created_idx
  ON private.gemini_api_usage_events (quota_project_id, created_at DESC);
CREATE INDEX IF NOT EXISTS gemini_api_usage_events_credential_created_idx
  ON private.gemini_api_usage_events (credential_id, created_at DESC);

ALTER TABLE private.gemini_api_usage_events ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON private.gemini_api_usage_events FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT ON private.gemini_api_usage_events TO service_role;
GRANT USAGE, SELECT ON SEQUENCE private.gemini_api_usage_events_id_seq TO service_role;

CREATE OR REPLACE FUNCTION public.reserve_gemini_project_budget(
  p_project_id text,
  p_project_label text,
  p_credential_id text,
  p_credential_label text,
  p_model text,
  p_input_tokens integer,
  p_output_tokens integer,
  p_daily_input_budget bigint,
  p_daily_output_budget bigint,
  p_rpm_limit integer,
  p_tpm_limit bigint,
  p_rpd_limit integer
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_now timestamptz := clock_timestamp();
  v_day date;
  v_next_reset timestamptz;
  v_state private.gemini_project_quota_state%ROWTYPE;
  v_credential private.gemini_api_credential_state%ROWTYPE;
  v_reason text;
  v_retry_at timestamptz;
BEGIN
  IF nullif(btrim(p_project_id), '') IS NULL
     OR nullif(btrim(p_credential_id), '') IS NULL
     OR nullif(btrim(p_model), '') IS NULL
     OR p_input_tokens <= 0 OR p_output_tokens <= 0
     OR p_daily_input_budget <= 0 OR p_daily_output_budget <= 0
     OR p_rpm_limit < 0 OR p_tpm_limit < 0 OR p_rpd_limit < 0 THEN
    RETURN jsonb_build_object('allowed', false, 'reason', 'invalid_reservation');
  END IF;

  v_day := (v_now AT TIME ZONE 'America/Los_Angeles')::date;
  v_next_reset := ((v_day + 1)::timestamp AT TIME ZONE 'America/Los_Angeles');

  INSERT INTO private.gemini_project_quota_state (
    quota_project_id, project_label, model, rpm_limit, tpm_limit, rpd_limit,
    daily_input_token_limit, daily_output_token_limit, usage_day, minute_bucket
  ) VALUES (
    p_project_id, coalesce(nullif(p_project_label, ''), p_project_id), p_model,
    p_rpm_limit, p_tpm_limit, p_rpd_limit,
    p_daily_input_budget, p_daily_output_budget, v_day,
    date_trunc('minute', v_now)
  )
  ON CONFLICT (quota_project_id, model) DO UPDATE SET
    project_label = excluded.project_label,
    model = excluded.model,
    rpm_limit = excluded.rpm_limit,
    tpm_limit = excluded.tpm_limit,
    rpd_limit = excluded.rpd_limit,
    daily_input_token_limit = excluded.daily_input_token_limit,
    daily_output_token_limit = excluded.daily_output_token_limit,
    updated_at = v_now;

  INSERT INTO private.gemini_api_credential_state (
    credential_id, credential_label, quota_project_id
  ) VALUES (
    p_credential_id, coalesce(nullif(p_credential_label, ''), p_credential_id), p_project_id
  )
  ON CONFLICT (credential_id) DO UPDATE SET
    credential_label = excluded.credential_label,
    quota_project_id = excluded.quota_project_id,
    updated_at = v_now;

  SELECT * INTO v_state
  FROM private.gemini_project_quota_state
  WHERE quota_project_id = p_project_id AND model = p_model
  FOR UPDATE;

  SELECT * INTO v_credential
  FROM private.gemini_api_credential_state
  WHERE credential_id = p_credential_id
  FOR UPDATE;

  IF v_state.usage_day <> v_day THEN
    UPDATE private.gemini_project_quota_state
    SET usage_day = v_day,
        requests_today = 0,
        input_tokens_today = 0,
        output_tokens_today = 0,
        cooldown_until = CASE
          WHEN cooldown_until <= v_now THEN NULL
          ELSE cooldown_until
        END,
        cooldown_reason = CASE
          WHEN cooldown_until <= v_now THEN NULL
          ELSE cooldown_reason
        END,
        updated_at = v_now
    WHERE quota_project_id = p_project_id AND model = p_model
    RETURNING * INTO v_state;
  END IF;

  IF v_state.minute_bucket <> date_trunc('minute', v_now) THEN
    UPDATE private.gemini_project_quota_state
    SET minute_bucket = date_trunc('minute', v_now),
        requests_this_minute = 0,
        input_tokens_this_minute = 0,
        updated_at = v_now
    WHERE quota_project_id = p_project_id AND model = p_model
    RETURNING * INTO v_state;
  END IF;

  IF v_credential.disabled_until IS NOT NULL AND v_credential.disabled_until > v_now THEN
    RETURN jsonb_build_object(
      'allowed', false, 'reason', 'credential_cooldown',
      'retry_at', v_credential.disabled_until, 'project_id', p_project_id
    );
  END IF;

  IF v_state.cooldown_until IS NOT NULL AND v_state.cooldown_until > v_now THEN
    RETURN jsonb_build_object(
      'allowed', false, 'reason', coalesce(v_state.cooldown_reason, 'project_cooldown'),
      'retry_at', v_state.cooldown_until, 'project_id', p_project_id
    );
  END IF;

  IF v_state.rpd_limit > 0 AND v_state.requests_today >= v_state.rpd_limit THEN
    v_reason := 'requests_per_day_limit';
    v_retry_at := v_next_reset;
  ELSIF v_state.daily_input_token_limit > 0
        AND v_state.input_tokens_today + p_input_tokens > v_state.daily_input_token_limit THEN
    v_reason := 'daily_input_token_budget';
    v_retry_at := v_next_reset;
  ELSIF v_state.daily_output_token_limit > 0
        AND v_state.output_tokens_today + p_output_tokens > v_state.daily_output_token_limit THEN
    v_reason := 'daily_output_token_budget';
    v_retry_at := v_next_reset;
  ELSIF v_state.rpm_limit > 0 AND v_state.requests_this_minute >= v_state.rpm_limit THEN
    v_reason := 'requests_per_minute_limit';
    v_retry_at := date_trunc('minute', v_now) + interval '1 minute';
  ELSIF v_state.tpm_limit > 0
        AND v_state.input_tokens_this_minute + p_input_tokens > v_state.tpm_limit THEN
    v_reason := 'tokens_per_minute_limit';
    v_retry_at := date_trunc('minute', v_now) + interval '1 minute';
  END IF;

  IF v_reason IS NOT NULL THEN
    UPDATE private.gemini_project_quota_state
    SET cooldown_until = greatest(coalesce(cooldown_until, '-infinity'::timestamptz), v_retry_at),
        cooldown_reason = v_reason,
        updated_at = v_now
    WHERE quota_project_id = p_project_id AND model = p_model;
    RETURN jsonb_build_object(
      'allowed', false, 'reason', v_reason,
      'retry_at', v_retry_at, 'project_id', p_project_id
    );
  END IF;

  UPDATE private.gemini_project_quota_state
  SET requests_today = requests_today + 1,
      input_tokens_today = input_tokens_today + p_input_tokens,
      output_tokens_today = output_tokens_today + p_output_tokens,
      requests_this_minute = requests_this_minute + 1,
      input_tokens_this_minute = input_tokens_this_minute + p_input_tokens,
      last_requested_at = v_now,
      updated_at = v_now
  WHERE quota_project_id = p_project_id AND model = p_model;

  UPDATE private.gemini_api_credential_state
  SET requests_total = requests_total + 1,
      last_used_at = v_now,
      updated_at = v_now
  WHERE credential_id = p_credential_id;

  RETURN jsonb_build_object(
    'allowed', true, 'project_id', p_project_id,
    'credential_id', p_credential_id,
    'reserved_input_tokens', p_input_tokens,
    'reserved_output_tokens', p_output_tokens,
    'usage_day', v_day,
    'daily_reset_at', v_next_reset
  );
END;
$function$;

CREATE OR REPLACE FUNCTION public.record_gemini_api_usage(
  p_project_id text,
  p_credential_id text,
  p_credential_label text,
  p_model text,
  p_outcome text,
  p_http_status integer,
  p_input_tokens integer,
  p_output_tokens integer,
  p_reserved_input_tokens integer,
  p_reserved_output_tokens integer,
  p_error_code text,
  p_cooldown_seconds integer,
  p_credential_cooldown_seconds integer
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_now timestamptz := clock_timestamp();
  v_day date := (clock_timestamp() AT TIME ZONE 'America/Los_Angeles')::date;
  v_cooldown_seconds integer := greatest(0, least(coalesce(p_cooldown_seconds, 0), 90000));
  v_credential_cooldown integer := greatest(0, least(coalesce(p_credential_cooldown_seconds, 0), 604800));
BEGIN
  IF nullif(btrim(p_project_id), '') IS NULL OR nullif(btrim(p_credential_id), '') IS NULL THEN
    RETURN;
  END IF;

  UPDATE private.gemini_project_quota_state
  SET input_tokens_today = greatest(0, input_tokens_today - greatest(0,coalesce(p_reserved_input_tokens,0)) + greatest(0,coalesce(p_input_tokens,0))),
      output_tokens_today = greatest(0, output_tokens_today - greatest(0,coalesce(p_reserved_output_tokens,0)) + greatest(0,coalesce(p_output_tokens,0))),
      input_tokens_this_minute = CASE
        WHEN minute_bucket = date_trunc('minute', v_now)
          THEN greatest(0, input_tokens_this_minute - greatest(0,coalesce(p_reserved_input_tokens,0)) + greatest(0,coalesce(p_input_tokens,0)))
        ELSE input_tokens_this_minute
      END,
      last_http_status = p_http_status,
      last_error_code = p_error_code,
      last_success_at = CASE WHEN p_outcome = 'success' THEN v_now ELSE last_success_at END,
      last_error_at = CASE WHEN p_outcome <> 'success' THEN v_now ELSE last_error_at END,
      cooldown_until = CASE
        WHEN v_cooldown_seconds > 0 THEN greatest(coalesce(cooldown_until, '-infinity'::timestamptz), v_now + make_interval(secs => v_cooldown_seconds))
        WHEN cooldown_until <= v_now THEN NULL
        ELSE cooldown_until
      END,
      cooldown_reason = CASE
        WHEN v_cooldown_seconds > 0 THEN coalesce(p_error_code, p_outcome)
        WHEN cooldown_until <= v_now THEN NULL
        ELSE cooldown_reason
      END,
      updated_at = v_now
  WHERE quota_project_id = p_project_id AND model = p_model
    AND usage_day = v_day;

  UPDATE private.gemini_api_credential_state
  SET successes_total = successes_total + CASE WHEN p_outcome = 'success' THEN 1 ELSE 0 END,
      failures_total = failures_total + CASE WHEN p_outcome = 'success' THEN 0 ELSE 1 END,
      input_tokens_total = input_tokens_total + greatest(0,coalesce(p_input_tokens,0)),
      output_tokens_total = output_tokens_total + greatest(0,coalesce(p_output_tokens,0)),
      last_http_status = p_http_status,
      last_error_code = p_error_code,
      last_success_at = CASE WHEN p_outcome = 'success' THEN v_now ELSE last_success_at END,
      disabled_until = CASE
        WHEN v_credential_cooldown > 0 THEN greatest(coalesce(disabled_until, '-infinity'::timestamptz), v_now + make_interval(secs => v_credential_cooldown))
        WHEN disabled_until <= v_now THEN NULL
        ELSE disabled_until
      END,
      disable_reason = CASE
        WHEN v_credential_cooldown > 0 THEN coalesce(p_error_code, 'credential_error')
        WHEN disabled_until <= v_now THEN NULL
        ELSE disable_reason
      END,
      updated_at = v_now
  WHERE credential_id = p_credential_id;

  INSERT INTO private.gemini_api_usage_events (
    credential_id, credential_label, quota_project_id, model, outcome, http_status,
    input_tokens, output_tokens, reserved_input_tokens, reserved_output_tokens,
    error_code, retry_at, created_at
  ) VALUES (
    p_credential_id, coalesce(nullif(p_credential_label,''),p_credential_id),
    p_project_id, coalesce(nullif(p_model,''),'unknown'),
    coalesce(nullif(p_outcome,''),'unknown'), p_http_status,
    greatest(0,coalesce(p_input_tokens,0)), greatest(0,coalesce(p_output_tokens,0)),
    greatest(0,coalesce(p_reserved_input_tokens,0)), greatest(0,coalesce(p_reserved_output_tokens,0)),
    p_error_code,
    CASE WHEN v_cooldown_seconds > 0 OR v_credential_cooldown > 0
      THEN v_now + make_interval(secs => greatest(v_cooldown_seconds,v_credential_cooldown))
      ELSE NULL END,
    v_now
  );
END;
$function$;

CREATE OR REPLACE VIEW private.gemini_api_usage_dashboard AS
SELECT
  p.quota_project_id,
  p.project_label,
  p.model,
  p.rpm_limit,
  p.tpm_limit,
  p.rpd_limit,
  p.daily_input_token_limit,
  p.daily_output_token_limit,
  p.usage_day,
  p.requests_today,
  p.input_tokens_today,
  p.output_tokens_today,
  p.requests_this_minute,
  p.input_tokens_this_minute,
  p.cooldown_until,
  p.cooldown_reason,
  p.last_requested_at,
  p.last_success_at,
  p.last_http_status,
  p.last_error_code,
  p.updated_at,
  coalesce(c.credentials, '[]'::jsonb) AS credentials
FROM private.gemini_project_quota_state p
LEFT JOIN LATERAL (
  SELECT jsonb_agg(jsonb_build_object(
    'credential_id', s.credential_id,
    'credential_label', s.credential_label,
    'enabled', s.enabled,
    'disabled_until', s.disabled_until,
    'disable_reason', s.disable_reason,
    'requests_total', s.requests_total,
    'successes_total', s.successes_total,
    'failures_total', s.failures_total,
    'input_tokens_total', s.input_tokens_total,
    'output_tokens_total', s.output_tokens_total,
    'last_used_at', s.last_used_at,
    'last_success_at', s.last_success_at,
    'last_http_status', s.last_http_status,
    'last_error_code', s.last_error_code
  ) ORDER BY s.credential_id) AS credentials
  FROM private.gemini_api_credential_state s
  WHERE s.quota_project_id = p.quota_project_id
) c ON true;

ALTER VIEW private.gemini_api_usage_dashboard SET (security_invoker = true);
REVOKE ALL ON private.gemini_api_usage_dashboard FROM PUBLIC, anon, authenticated;
GRANT SELECT ON private.gemini_api_usage_dashboard TO service_role;

REVOKE ALL ON FUNCTION public.reserve_gemini_project_budget(text,text,text,text,text,integer,integer,bigint,bigint,integer,bigint,integer) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.reserve_gemini_project_budget(text,text,text,text,text,integer,integer,bigint,bigint,integer,bigint,integer) TO service_role;
REVOKE ALL ON FUNCTION public.record_gemini_api_usage(text,text,text,text,text,integer,integer,integer,integer,integer,text,integer,integer) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.record_gemini_api_usage(text,text,text,text,text,integer,integer,integer,integer,integer,text,integer,integer) TO service_role;

RESET lock_timeout;
RESET statement_timeout;


-- Worker-only runtime identity. No autonomous scheduling or domain self-assignment.
CREATE TABLE IF NOT EXISTS private.scraper_worker_runtime (
  singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton),
  shard_id text,
  coordinator_project_ref text NOT NULL DEFAULT 'dqbutacrhqqdlvcaheuh',
  schema_version integer NOT NULL DEFAULT 1,
  worker_version text,
  status text NOT NULL DEFAULT 'standby'
    CHECK (status IN ('standby','healthy','draining','disabled')),
  max_active_extraction_jobs integer NOT NULL DEFAULT 2500
    CHECK (max_active_extraction_jobs BETWEEN 1 AND 10000),
  max_active_category_pages integer NOT NULL DEFAULT 2500
    CHECK (max_active_category_pages BETWEEN 1 AND 10000),
  last_heartbeat_at timestamptz,
  registered_at timestamptz,
  updated_at timestamptz NOT NULL DEFAULT now()
);
INSERT INTO private.scraper_worker_runtime(singleton,status)
VALUES (true,'standby')
ON CONFLICT (singleton) DO NOTHING;

CREATE TABLE IF NOT EXISTS private.scraper_worker_domain_ownership (
  domain text PRIMARY KEY,
  route_epoch bigint NOT NULL CHECK (route_epoch > 0),
  owner_shard_id text NOT NULL,
  status text NOT NULL CHECK (status IN ('active','draining','paused')),
  assigned_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE private.scraper_worker_runtime ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.scraper_worker_domain_ownership ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON private.scraper_worker_runtime, private.scraper_worker_domain_ownership FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON private.scraper_worker_runtime, private.scraper_worker_domain_ownership TO service_role;
REVOKE ALL ON FUNCTION public.verify_extractor_worker_token(text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.verify_extractor_worker_token(text) TO service_role;
-- No cron jobs, no copied domains, no queued work, and no scheduler starts in this bootstrap.
