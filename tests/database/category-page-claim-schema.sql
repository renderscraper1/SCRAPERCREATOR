-- Disposable PostgreSQL schema matching the production columns used by the claim RPC.
-- This file runs only against the PostgreSQL service container in GitHub Actions.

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

DROP TABLE IF EXISTS public.site_category_pages CASCADE;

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

CREATE UNIQUE INDEX site_category_pages_domain_normalized_url_key
  ON public.site_category_pages (domain, normalized_url);
CREATE INDEX site_category_pages_ready_idx
  ON public.site_category_pages (status, next_attempt_at, created_at);
CREATE INDEX site_category_pages_category_idx
  ON public.site_category_pages (category_id, page_number);
