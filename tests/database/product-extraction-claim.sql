-- Behavioral tests against the actual migration-created product queue RPC.

-- Test 1: a FIFO backlog concentrated in one store is spread across domains.
INSERT INTO public.product_extraction_queue(
  url, status, attempts, max_attempts, next_attempt_at, created_at, updated_at
)
SELECT
  'https://hot-store.example/product/' || n,
  'pending', 0, 3,
  now() - interval '3 hours' + n * interval '1 second',
  now() - interval '4 hours' + n * interval '1 second',
  now() - interval '4 hours' + n * interval '1 second'
FROM generate_series(1, 8) n;

INSERT INTO public.product_extraction_queue(
  url, status, attempts, max_attempts, next_attempt_at, created_at, updated_at
)
SELECT
  'https://store-' || lpad(n::text, 2, '0') || '.example/product/1',
  'pending', 0, 3,
  now() - interval '2 hours' + n * interval '1 second',
  now() - interval '3 hours' + n * interval '1 second',
  now() - interval '3 hours' + n * interval '1 second'
FROM generate_series(1, 8) n;

CREATE TEMP TABLE fifo_baseline AS
SELECT public.product_extraction_queue_domain(url) AS domain
FROM public.product_extraction_queue
WHERE status = 'pending' AND next_attempt_at <= now()
ORDER BY next_attempt_at, created_at, id
LIMIT 5;

CREATE TEMP TABLE first_claim_batch AS
SELECT * FROM public.claim_product_extraction_jobs(5);

DO $test$
DECLARE
  fifo_domains integer;
  fair_domains integer;
  claimed_rows integer;
  hot_domain_claims integer;
BEGIN
  SELECT count(DISTINCT domain) INTO fifo_domains FROM pg_temp.fifo_baseline;
  SELECT count(DISTINCT public.product_extraction_queue_domain(url)), count(*)
    INTO fair_domains, claimed_rows
  FROM pg_temp.first_claim_batch;
  SELECT count(*) INTO hot_domain_claims
  FROM pg_temp.first_claim_batch
  WHERE public.product_extraction_queue_domain(url) = 'hot-store.example';

  IF fifo_domains <> 1 THEN
    RAISE EXCEPTION 'FIFO baseline expected one hot domain, got %', fifo_domains;
  END IF;
  IF fair_domains <> 5 OR claimed_rows <> 5 THEN
    RAISE EXCEPTION 'fair claim expected five distinct domains and rows; got % domains / % rows',
      fair_domains, claimed_rows;
  END IF;
  IF hot_domain_claims <> 1 THEN
    RAISE EXCEPTION 'hot store should contribute exactly one row per batch; got %', hot_domain_claims;
  END IF;
END;
$test$;

-- A domain with a live lease must not contribute another URL to the next claim.
CREATE TEMP TABLE second_claim_batch AS
SELECT * FROM public.claim_product_extraction_jobs(5);

DO $test$
DECLARE
  first_domains text[];
  second_domains text[];
  overlap_count integer;
  second_rows integer;
BEGIN
  SELECT array_agg(DISTINCT public.product_extraction_queue_domain(url))
    INTO first_domains FROM pg_temp.first_claim_batch;
  SELECT array_agg(DISTINCT public.product_extraction_queue_domain(url)),
         count(*)
    INTO second_domains, second_rows FROM pg_temp.second_claim_batch;

  SELECT count(*) INTO overlap_count
  FROM unnest(coalesce(first_domains, ARRAY[]::text[])) a(domain)
  JOIN unnest(coalesce(second_domains, ARRAY[]::text[])) b(domain) USING (domain);

  IF second_rows <> 3 THEN
    RAISE EXCEPTION 'second claim expected the three remaining domains, got % rows', second_rows;
  END IF;
  IF overlap_count <> 0 THEN
    RAISE EXCEPTION 'second claim selected a domain with an active lease';
  END IF;
END;
$test$;

-- Test 2: active-domain exclusion, stale lease recovery and max-attempt exhaustion.
TRUNCATE public.product_extraction_queue;

INSERT INTO public.product_extraction_queue(
  url, status, attempts, max_attempts, next_attempt_at, locked_at, last_error, created_at, updated_at
) VALUES
  ('https://live-domain.example/product/active','processing',1,4,now()-interval '1 hour',now(),
   null,now()-interval '2 days',now()),
  ('https://live-domain.example/product/sibling','pending',0,4,now()-interval '1 hour',null,
   null,now()-interval '1 day',now()-interval '1 day'),
  ('https://stale-domain.example/product/stale','processing',1,4,now()-interval '1 hour',now()-interval '15 minutes',
   null,now()-interval '3 days',now()-interval '15 minutes'),
  ('https://exhausted-domain.example/product/exhausted','processing',4,4,now()-interval '1 hour',now()-interval '20 minutes',
   null,now()-interval '4 days',now()-interval '20 minutes'),
  ('https://other-domain.example/product/eligible','pending',0,4,now()-interval '30 minutes',null,
   null,now()-interval '12 hours',now()-interval '12 hours');

CREATE TEMP TABLE recovery_claim_batch AS
SELECT * FROM public.claim_product_extraction_jobs(5);

DO $test$
DECLARE
  stale_status text;
  stale_attempts integer;
  stale_retry timestamptz;
  exhausted_attempts integer;
BEGIN
  IF EXISTS (
    SELECT 1 FROM pg_temp.recovery_claim_batch
    WHERE public.product_extraction_queue_domain(url) IN ('live-domain.example','stale-domain.example','exhausted-domain.example')
  ) THEN
    RAISE EXCEPTION 'claim should exclude a live domain and must not immediately reclaim reset stale/max-attempt rows';
  END IF;

  SELECT status, attempts, next_attempt_at
    INTO stale_status, stale_attempts, stale_retry
  FROM public.product_extraction_queue WHERE url='https://stale-domain.example/product/stale';
  IF stale_status <> 'pending' OR stale_attempts <> 1 OR stale_retry <= now() THEN
    RAISE EXCEPTION 'stale lease recovery should reset to pending with a one-minute retry; got status %, attempts %, retry %',
      stale_status, stale_attempts, stale_retry;
  END IF;

  IF (SELECT status FROM public.product_extraction_queue
      WHERE url='https://exhausted-domain.example/product/exhausted') <> 'pending' THEN
    RAISE EXCEPTION 'stale exhausted row should be released back to pending';
  END IF;
  SELECT attempts INTO exhausted_attempts
  FROM public.product_extraction_queue WHERE url='https://exhausted-domain.example/product/exhausted';
  IF exhausted_attempts <> 4 THEN
    RAISE EXCEPTION 'stale recovery must preserve attempts at max; got %', exhausted_attempts;
  END IF;

  IF EXISTS (
    SELECT 1 FROM pg_temp.recovery_claim_batch
    WHERE url='https://live-domain.example/product/sibling'
  ) THEN
    RAISE EXCEPTION 'sibling URL must not be claimed while the same domain has a live processing lease';
  END IF;
END;
$test$;

-- Test 3: preserve GTIN revalidation priority within the fair domain scheduler.
TRUNCATE public.product_extraction_queue;

INSERT INTO public.product_extraction_queue(
  url,status,attempts,max_attempts,next_attempt_at,last_error,created_at,updated_at
) VALUES
  ('https://old-domain.example/product/ordinary','pending',0,3,now()-interval '2 hours',
   null,now()-interval '2 hours',now()-interval '2 hours'),
  ('https://revalidation-domain.example/product/revalidate','pending',0,3,now()-interval '1 hour',
   'revalidate_gtin_7791293046877',now()-interval '1 hour',now()-interval '1 hour');

CREATE TEMP TABLE revalidation_claim AS
SELECT * FROM public.claim_product_extraction_jobs(1);

DO $test$
BEGIN
  IF (SELECT url FROM pg_temp.revalidation_claim LIMIT 1)
      <> 'https://revalidation-domain.example/product/revalidate' THEN
    RAISE EXCEPTION 'GTIN revalidation work must retain priority over ordinary extraction';
  END IF;
END;
$test$;

-- Service-role-only RPC permissions.
DO $test$
BEGIN
  IF has_function_privilege('anon', 'public.claim_product_extraction_jobs(integer)', 'EXECUTE') THEN
    RAISE EXCEPTION 'anon must not execute the product extraction claim RPC';
  END IF;
  IF has_function_privilege('authenticated', 'public.claim_product_extraction_jobs(integer)', 'EXECUTE') THEN
    RAISE EXCEPTION 'authenticated must not execute the product extraction claim RPC';
  END IF;
  IF NOT has_function_privilege('service_role', 'public.claim_product_extraction_jobs(integer)', 'EXECUTE') THEN
    RAISE EXCEPTION 'service_role must retain product extraction claim RPC execution';
  END IF;
END;
$test$;

-- Test 4: production-scale backlog (20,000 URLs across 721 domains).
TRUNCATE public.product_extraction_queue;

INSERT INTO public.product_extraction_queue(
  url,status,attempts,max_attempts,next_attempt_at,created_at,updated_at
)
SELECT
  'https://' ||
    CASE
      WHEN n <= 447 THEN 'hot-store.example'
      ELSE 'store-' || lpad((((n - 448) % 720) + 1)::text, 4, '0') || '.example'
    END ||
    '/product/' || n,
  'pending',0,3,
  CASE WHEN n <= 447
    THEN now()-interval '4 hours' + n * interval '1 millisecond'
    ELSE now()-interval '3 hours' + n * interval '1 millisecond'
  END,
  now()-interval '2 days' + n * interval '1 millisecond',
  CASE WHEN n <= 447
    THEN now()-interval '4 days'
    ELSE now()-interval '3 days' + (((n - 448) % 720) + 1) * interval '1 second'
  END
FROM generate_series(1,20000) n;

CREATE TEMP TABLE scale_fifo_baseline AS
SELECT public.product_extraction_queue_domain(url) AS domain
FROM public.product_extraction_queue
WHERE status='pending' AND next_attempt_at<=now()
ORDER BY next_attempt_at,created_at,id
LIMIT 5;

\timing on
CREATE TEMP TABLE scale_claim_batch AS
SELECT * FROM public.claim_product_extraction_jobs(5);
\timing off

DO $test$
DECLARE
  fifo_domains integer;
  fair_domains integer;
  claimed_rows integer;
  hot_domain_claims integer;
BEGIN
  SELECT count(DISTINCT domain) INTO fifo_domains FROM pg_temp.scale_fifo_baseline;
  SELECT count(DISTINCT public.product_extraction_queue_domain(url)),count(*)
    INTO fair_domains,claimed_rows FROM pg_temp.scale_claim_batch;
  SELECT count(*) INTO hot_domain_claims
  FROM pg_temp.scale_claim_batch
  WHERE public.product_extraction_queue_domain(url)='hot-store.example';

  IF fifo_domains <> 1 THEN
    RAISE EXCEPTION 'scale FIFO baseline expected one hot domain, got %',fifo_domains;
  END IF;
  IF fair_domains <> 5 OR claimed_rows <> 5 OR hot_domain_claims <> 1 THEN
    RAISE EXCEPTION 'scale fair batch expected five distinct domains and one hot-store row; got % domains / % rows / % hot',
      fair_domains,claimed_rows,hot_domain_claims;
  END IF;
END;
$test$;

SELECT 'product extraction domain fairness, active-domain exclusion, revalidation priority, lease recovery, ACL and 20k-scale tests passed' AS result;
