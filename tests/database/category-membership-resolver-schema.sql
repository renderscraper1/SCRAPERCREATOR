-- Isolated minimal schema for product-to-category resolver regression tests.
DO $roles$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='anon') THEN EXECUTE 'CREATE ROLE anon NOLOGIN'; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='authenticated') THEN EXECUTE 'CREATE ROLE authenticated NOLOGIN'; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='service_role') THEN EXECUTE 'CREATE ROLE service_role NOLOGIN'; END IF;
END;
$roles$;

DROP FUNCTION IF EXISTS public.resolve_site_product_category_id(text,text);
DROP TABLE IF EXISTS public.site_categories CASCADE;

CREATE TABLE public.site_categories (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  domain text NOT NULL,
  canonical_url text NOT NULL,
  name text NOT NULL DEFAULT '',
  signals jsonb NOT NULL DEFAULT '{}'::jsonb
);
CREATE INDEX site_categories_domain_idx ON public.site_categories(domain);
