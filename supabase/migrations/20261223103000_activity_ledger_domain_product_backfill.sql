SET lock_timeout = '1500ms';
SET statement_timeout = '60s';

-- Stage 4: backfill product-queue domains that predate the insert trigger.
INSERT INTO private.product_extraction_domain_claim_activity(domain, last_claimed_at)
SELECT DISTINCT
  public.product_extraction_queue_domain(q.url),
  '-infinity'::timestamptz
FROM public.product_extraction_queue q
WHERE nullif(q.url, '') IS NOT NULL
ON CONFLICT (domain) DO NOTHING;

RESET lock_timeout;
RESET statement_timeout;
