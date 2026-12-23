SET lock_timeout = '1500ms';
SET statement_timeout = '60s';

-- Stage 3: backfill category-page domains that predate the insert trigger.
INSERT INTO private.site_category_domain_claim_activity(domain, last_claimed_at)
SELECT DISTINCT
  lower(regexp_replace(btrim(p.domain), '^www[.]', '')),
  '-infinity'::timestamptz
FROM public.site_category_pages p
WHERE nullif(btrim(p.domain), '') IS NOT NULL
ON CONFLICT (domain) DO NOTHING;

RESET lock_timeout;
RESET statement_timeout;
