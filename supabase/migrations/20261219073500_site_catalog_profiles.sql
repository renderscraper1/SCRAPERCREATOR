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
