-- Isolated schema for product-candidate admission regression tests.
DO $roles$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'anon') THEN
    EXECUTE 'CREATE ROLE anon NOLOGIN';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'authenticated') THEN
    EXECUTE 'CREATE ROLE authenticated NOLOGIN';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'service_role') THEN
    EXECUTE 'CREATE ROLE service_role NOLOGIN';
  END IF;
END;
$roles$;

CREATE SCHEMA IF NOT EXISTS private AUTHORIZATION postgres;
DROP TABLE IF EXISTS public.site_crawl_candidates CASCADE;
DROP TABLE IF EXISTS public.site_category_pages CASCADE;
DROP TABLE IF EXISTS public.product_extraction_queue CASCADE;
DROP TABLE IF EXISTS private.product_extraction_queue_backlog_state CASCADE;
DROP FUNCTION IF EXISTS private.maintain_product_extraction_queue_backlog_state();
DROP FUNCTION IF EXISTS private.reset_product_extraction_queue_backlog_state();
DROP FUNCTION IF EXISTS public.admit_site_product_candidates(integer, integer);
DROP FUNCTION IF EXISTS public.resolve_site_product_category_id(text, text);

CREATE TABLE public.product_extraction_queue (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  url text NOT NULL UNIQUE,
  status text NOT NULL DEFAULT 'pending',
  attempts integer NOT NULL DEFAULT 0,
  max_attempts integer NOT NULL DEFAULT 5,
  next_attempt_at timestamptz NOT NULL DEFAULT now(),
  locked_at timestamptz,
  last_error text,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  discovered_from text,
  category_id uuid
);

CREATE INDEX product_extraction_queue_ready_idx
  ON public.product_extraction_queue (status, next_attempt_at, created_at);

CREATE TABLE public.site_category_pages (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  domain text NOT NULL,
  category_url text NOT NULL,
  page_url text NOT NULL,
  normalized_url text NOT NULL,
  page_number integer NOT NULL DEFAULT 1,
  category_id uuid,
  status text NOT NULL DEFAULT 'pending',
  attempts integer NOT NULL DEFAULT 0,
  max_attempts integer NOT NULL DEFAULT 4,
  next_attempt_at timestamptz NOT NULL DEFAULT now(),
  locked_at timestamptz,
  last_error text,
  discovered_from text,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE public.site_crawl_candidates (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  domain text NOT NULL,
  url text NOT NULL,
  normalized_url text NOT NULL,
  title text,
  discovered_from text,
  candidate_type text NOT NULL,
  status text NOT NULL DEFAULT 'pending',
  score numeric NOT NULL DEFAULT 0,
  reason text,
  evidence jsonb NOT NULL DEFAULT '{}'::jsonb,
  first_seen_at timestamptz NOT NULL DEFAULT now(),
  last_seen_at timestamptz NOT NULL DEFAULT now()
);

-- The real resolver is covered by its own migration and tests. This deterministic
-- stand-in verifies that admission still invokes the fallback for selected rows.
CREATE FUNCTION public.resolve_site_product_category_id(p_domain text, p_url text)
RETURNS uuid
LANGUAGE sql
STABLE
SET search_path TO 'public'
AS $function$
  SELECT CASE
    WHEN p_url LIKE '%/resolver-fallback/%'
      THEN '22222222-2222-2222-2222-222222222222'::uuid
    ELSE NULL
  END;
$function$;
