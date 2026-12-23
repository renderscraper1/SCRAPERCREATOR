\set ON_ERROR_STOP on

-- This test must run only after domain_fair_claim_timeout_recovery is applied.
-- Keep 250 stale domains so one call must recover only its first 100 rows.
TRUNCATE public.product_extraction_queue;
TRUNCATE private.product_extraction_domain_claim_activity;

-- Bounded stale-lease recovery: never update an unbounded processing backlog.
-- Keep 250 stale domains so one call must recover only its first 100 rows.
TRUNCATE public.product_extraction_queue;
TRUNCATE private.product_extraction_domain_claim_activity;

INSERT INTO public.product_extraction_queue(
  url,status,attempts,max_attempts,next_attempt_at,locked_at,last_error,created_at,updated_at
)
SELECT
  'https://bounded-stale-' || lpad(n::text,3,'0') || '.example/product/' || n,
  'processing',1,4,
  now()-interval '1 hour',
  now()-interval '20 minutes',
  null,
  now()-interval '2 days' + n * interval '1 millisecond',
  now()-interval '20 minutes'
FROM generate_series(1,250) n;

-- This due sibling must remain unclaimed while its domain still has an
-- unrecovered processing lease beyond the bounded 100-row recovery batch.
INSERT INTO public.product_extraction_queue(
  url,status,attempts,max_attempts,next_attempt_at,locked_at,last_error,created_at,updated_at
) VALUES (
  'https://bounded-stale-250.example/product/sibling',
  'pending',0,4,now()-interval '1 hour',null,null,now(),now()
);

CREATE TEMP TABLE bounded_stale_claim AS
SELECT * FROM public.claim_product_extraction_jobs(5);

DO $test$
DECLARE
  recovered_count integer;
  remaining_stale_count integer;
  sibling_status text;
  claimed_rows integer;
BEGIN
  SELECT count(*) INTO recovered_count
  FROM public.product_extraction_queue
  WHERE status='pending'
    AND last_error='worker_lease_expired'
    AND url LIKE 'https://bounded-stale-%/product/%';

  SELECT count(*) INTO remaining_stale_count
  FROM public.product_extraction_queue
  WHERE status='processing'
    AND locked_at < now()-interval '10 minutes'
    AND url LIKE 'https://bounded-stale-%/product/%';

  SELECT status INTO sibling_status
  FROM public.product_extraction_queue
  WHERE url='https://bounded-stale-250.example/product/sibling';

  SELECT count(*) INTO claimed_rows FROM pg_temp.bounded_stale_claim;

  IF recovered_count <> 100 OR remaining_stale_count <> 150 THEN
    RAISE EXCEPTION 'stale recovery must update exactly 100 rows; recovered %, remaining %',
      recovered_count, remaining_stale_count;
  END IF;

  IF sibling_status <> 'pending' OR claimed_rows <> 0 THEN
    RAISE EXCEPTION 'a due sibling was claimed while its stale domain lease remained processing; sibling %, claimed %',
      sibling_status, claimed_rows;
  END IF;
END;
$test$;

SELECT 'bounded stale-lease recovery (100 of 250) and same-domain exclusion passed' AS result;
