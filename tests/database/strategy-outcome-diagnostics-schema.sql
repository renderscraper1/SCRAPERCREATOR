do $$
begin
  if not exists (select 1 from pg_roles where rolname = 'anon') then
    create role anon nologin;
  end if;
  if not exists (select 1 from pg_roles where rolname = 'authenticated') then
    create role authenticated nologin;
  end if;
  if not exists (select 1 from pg_roles where rolname = 'service_role') then
    create role service_role nologin;
  end if;
end
$$;

create schema if not exists private;
grant usage on schema private to service_role;

create table public.product_extractions (
  id uuid primary key,
  domain text not null,
  platform text,
  fetched_at timestamptz not null default now(),
  status text not null default 'partial',
  evidence jsonb not null default '{}'::jsonb,
  ean text,
  name text,
  brand text,
  category text,
  subcategory text,
  price numeric,
  currency text,
  image_url text
);

grant usage on schema public to service_role;
grant select on public.product_extractions to service_role;