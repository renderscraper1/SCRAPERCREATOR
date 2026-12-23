SET lock_timeout = '1500ms';
SET statement_timeout = '60s';

-- Stage 2: seed the directory from known store profiles.
-- Production has a full site_profiles directory. Some isolated database
-- regressions intentionally use a smaller schema; queue insert triggers below
-- still seed every test/new domain when that directory is absent.
DO $seed_existing_site_profiles$
BEGIN
  IF to_regclass('public.site_profiles') IS NOT NULL
     AND EXISTS (
       SELECT 1
       FROM information_schema.columns
       WHERE table_schema='public'
         AND table_name='site_profiles'
         AND column_name='domain'
     ) THEN
    EXECUTE $seed_category_domains$
      INSERT INTO private.site_category_domain_claim_activity(domain, last_claimed_at)
      SELECT DISTINCT
        lower(regexp_replace(btrim(sp.domain), '^www[.]', '')),
        '-infinity'::timestamptz
      FROM public.site_profiles sp
      WHERE nullif(btrim(sp.domain), '') IS NOT NULL
      ON CONFLICT (domain) DO NOTHING
    $seed_category_domains$;

    EXECUTE $seed_product_domains$
      INSERT INTO private.product_extraction_domain_claim_activity(domain, last_claimed_at)
      SELECT DISTINCT
        lower(regexp_replace(btrim(sp.domain), '^www[.]', '')),
        '-infinity'::timestamptz
      FROM public.site_profiles sp
      WHERE nullif(btrim(sp.domain), '') IS NOT NULL
      ON CONFLICT (domain) DO NOTHING
    $seed_product_domains$;
  END IF;
END;
$seed_existing_site_profiles$;

RESET lock_timeout;
RESET statement_timeout;
