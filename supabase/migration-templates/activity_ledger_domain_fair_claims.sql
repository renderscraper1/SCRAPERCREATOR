SET lock_timeout = '1500ms';
SET statement_timeout = '60s';

ALTER TABLE private.site_category_domain_claim_activity
  ADD COLUMN IF NOT EXISTS last_probed_at timestamptz;
ALTER TABLE private.product_extraction_domain_claim_activity
  ADD COLUMN IF NOT EXISTS last_probed_at timestamptz;

CREATE INDEX IF NOT EXISTS site_category_domain_claim_probe_idx
  ON private.site_category_domain_claim_activity
  (last_probed_at ASC NULLS FIRST, last_claimed_at, domain);
CREATE INDEX IF NOT EXISTS product_extraction_domain_claim_probe_idx
  ON private.product_extraction_domain_claim_activity
  (last_probed_at ASC NULLS FIRST, last_claimed_at, domain);

CREATE OR REPLACE FUNCTION private.register_site_category_claim_domains()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public', 'private'
AS $function$
BEGIN
  INSERT INTO private.site_category_domain_claim_activity(domain, last_claimed_at)
  SELECT DISTINCT
    lower(regexp_replace(btrim(inserted_rows.domain), '^www[.]', '')),
    '-infinity'::timestamptz
  FROM new_rows AS inserted_rows
  WHERE nullif(btrim(inserted_rows.domain), '') IS NOT NULL
  ON CONFLICT (domain) DO NOTHING;
  RETURN NULL;
END;
$function$;

DROP TRIGGER IF EXISTS site_category_pages_register_claim_domains_trg
  ON public.site_category_pages;
CREATE TRIGGER site_category_pages_register_claim_domains_trg
AFTER INSERT ON public.site_category_pages
REFERENCING NEW TABLE AS new_rows
FOR EACH STATEMENT
EXECUTE FUNCTION private.register_site_category_claim_domains();

CREATE OR REPLACE FUNCTION private.register_product_extraction_claim_domains()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public', 'private'
AS $function$
BEGIN
  INSERT INTO private.product_extraction_domain_claim_activity(domain, last_claimed_at)
  SELECT DISTINCT
    public.product_extraction_queue_domain(inserted_rows.url),
    '-infinity'::timestamptz
  FROM new_rows AS inserted_rows
  WHERE nullif(inserted_rows.url, '') IS NOT NULL
  ON CONFLICT (domain) DO NOTHING;
  RETURN NULL;
END;
$function$;

DROP TRIGGER IF EXISTS product_extraction_queue_register_claim_domains_trg
  ON public.product_extraction_queue;
CREATE TRIGGER product_extraction_queue_register_claim_domains_trg
AFTER INSERT ON public.product_extraction_queue
REFERENCING NEW TABLE AS new_rows
FOR EACH STATEMENT
EXECUTE FUNCTION private.register_product_extraction_claim_domains();

RESET lock_timeout;
RESET statement_timeout;
