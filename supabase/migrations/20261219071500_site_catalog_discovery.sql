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
