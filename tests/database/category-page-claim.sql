-- Behavioral tests against the actual migration-created public RPC.

-- Test 1: baseline FIFO concentration versus one-page-per-domain fair claims.
INSERT INTO public.site_category_pages(
  domain, category_url, page_url, normalized_url, next_attempt_at, created_at, updated_at
)
SELECT
  'domain-a',
  'https://domain-a.example/category/all',
  'https://domain-a.example/category/page-' || n,
  'domain-a-page-' || n,
  now() - interval '3 hours' + n * interval '1 second',
  now() - interval '4 hours' + n * interval '1 second',
  now() - interval '4 hours' + n * interval '1 second'
FROM generate_series(1, 8) n;

INSERT INTO public.site_category_pages(
  domain, category_url, page_url, normalized_url, next_attempt_at, created_at, updated_at
)
SELECT
  'domain-' || chr(97 + n),
  'https://domain-' || chr(97 + n) || '.example/category/all',
  'https://domain-' || chr(97 + n) || '.example/category/page-1',
  'domain-' || chr(97 + n) || '-page-1',
  now() - interval '2 hours' + n * interval '1 second',
  now() - interval '3 hours' + n * interval '1 second',
  now() - interval '3 hours' + n * interval '1 second'
FROM generate_series(1, 5) n;

CREATE TEMP TABLE fifo_baseline AS
SELECT domain
FROM public.site_category_pages
WHERE status = 'pending' AND next_attempt_at <= now()
ORDER BY next_attempt_at, created_at, id
LIMIT 4;

CREATE TEMP TABLE first_claim_batch AS
SELECT * FROM public.claim_site_category_pages(4);

DO $test$
DECLARE
  fifo_domains integer;
  fair_domains integer;
  claimed_rows integer;
BEGIN
  SELECT count(DISTINCT domain) INTO fifo_domains FROM pg_temp.fifo_baseline;
  SELECT count(DISTINCT domain), count(*)
    INTO fair_domains, claimed_rows
  FROM pg_temp.first_claim_batch;

  IF fifo_domains <> 1 THEN
    RAISE EXCEPTION 'baseline FIFO simulation expected 1 domain, got %', fifo_domains;
  END IF;
  IF fair_domains <> 4 OR claimed_rows <> 4 THEN
    RAISE EXCEPTION 'fair claim expected four distinct domains and four rows; got % domains / % rows',
      fair_domains, claimed_rows;
  END IF;
END;
$test$;

-- A domain with a live processing lease must not contribute another page.
CREATE TEMP TABLE second_claim_batch AS
SELECT * FROM public.claim_site_category_pages(4);

DO $test$
DECLARE
  claimed_rows integer;
  duplicate_active_domains integer;
BEGIN
  SELECT count(*) INTO claimed_rows FROM pg_temp.second_claim_batch;
  SELECT count(*) INTO duplicate_active_domains
  FROM pg_temp.second_claim_batch second
  JOIN pg_temp.first_claim_batch first USING (domain);

  IF claimed_rows <> 2 THEN
    RAISE EXCEPTION 'expected only the two unclaimed domains to be eligible, got % rows', claimed_rows;
  END IF;
  IF duplicate_active_domains <> 0 THEN
    RAISE EXCEPTION 'claim selected a domain that already has an active lease';
  END IF;
END;
$test$;

-- Test 2: expired lease recovery, sibling exclusion, and max-attempt exhaustion.
TRUNCATE public.site_category_pages;

INSERT INTO public.site_category_pages(
  domain, category_url, page_url, normalized_url, status, attempts, max_attempts,
  next_attempt_at, locked_at, created_at, updated_at
) VALUES
  (
    'lease-domain', 'https://lease-domain.example/category',
    'https://lease-domain.example/stale', 'lease-stale',
    'processing', 1, 4, now() - interval '1 hour', now() - interval '16 minutes',
    now() - interval '2 days', now() - interval '16 minutes'
  ),
  (
    'lease-domain', 'https://lease-domain.example/category',
    'https://lease-domain.example/sibling', 'lease-sibling',
    'pending', 0, 4, now() - interval '10 minutes', null,
    now() - interval '1 day', now() - interval '1 day'
  ),
  (
    'exhausted-domain', 'https://exhausted-domain.example/category',
    'https://exhausted-domain.example/stale', 'exhausted-stale',
    'processing', 4, 4, now() - interval '1 hour', now() - interval '20 minutes',
    now() - interval '3 days', now() - interval '20 minutes'
  );

CREATE TEMP TABLE lease_recovery_batch AS
SELECT * FROM public.claim_site_category_pages(5);

DO $test$
DECLARE
  stale_attempts integer;
BEGIN
  IF (SELECT count(*) FROM pg_temp.lease_recovery_batch) <> 1 THEN
    RAISE EXCEPTION 'lease recovery should claim only one eligible row';
  END IF;
  IF (SELECT page_url FROM pg_temp.lease_recovery_batch LIMIT 1)
     <> 'https://lease-domain.example/stale' THEN
    RAISE EXCEPTION 'expected expired lease to be reclaimed before sibling work';
  END IF;

  SELECT attempts INTO stale_attempts
  FROM public.site_category_pages
  WHERE page_url = 'https://lease-domain.example/stale';
  IF stale_attempts <> 2 THEN
    RAISE EXCEPTION 'expired lease attempt counter should increment to 2; got %', stale_attempts;
  END IF;

  IF (SELECT status FROM public.site_category_pages
      WHERE page_url = 'https://lease-domain.example/sibling') <> 'pending' THEN
    RAISE EXCEPTION 'pending sibling must remain untouched while a domain lease is active';
  END IF;

  IF EXISTS (
    SELECT 1 FROM pg_temp.lease_recovery_batch
    WHERE page_url = 'https://exhausted-domain.example/stale'
  ) THEN
    RAISE EXCEPTION 'a row at max_attempts must not be reclaimed';
  END IF;
END;
$test$;

-- The production RPC remains callable only by service_role.
DO $test$
BEGIN
  IF has_function_privilege('anon', 'public.claim_site_category_pages(integer)', 'EXECUTE') THEN
    RAISE EXCEPTION 'anon must not execute the claim RPC';
  END IF;
  IF has_function_privilege('authenticated', 'public.claim_site_category_pages(integer)', 'EXECUTE') THEN
    RAISE EXCEPTION 'authenticated must not execute the claim RPC';
  END IF;
  IF NOT has_function_privilege('service_role', 'public.claim_site_category_pages(integer)', 'EXECUTE') THEN
    RAISE EXCEPTION 'service_role must retain claim RPC execution';
  END IF;
END;
$test$;

-- Test 3: production-shaped backlog (42,384 pages across 721 domains).
TRUNCATE public.site_category_pages;

INSERT INTO public.site_category_pages(
  domain, category_url, page_url, normalized_url, next_attempt_at, created_at, updated_at
)
SELECT
  CASE
    WHEN n <= 447 THEN 'hot-store'
    ELSE 'store-' || lpad((((n - 448) % 720) + 1)::text, 4, '0')
  END,
  'https://' ||
    CASE
      WHEN n <= 447 THEN 'hot-store'
      ELSE 'store-' || lpad((((n - 448) % 720) + 1)::text, 4, '0')
    END || '.example/category/all',
  'https://' ||
    CASE
      WHEN n <= 447 THEN 'hot-store'
      ELSE 'store-' || lpad((((n - 448) % 720) + 1)::text, 4, '0')
    END || '.example/category/page-' || n,
  'scale-page-' || n,
  CASE WHEN n <= 447
    THEN now() - interval '4 hours' + n * interval '1 millisecond'
    ELSE now() - interval '3 hours' + n * interval '1 millisecond'
  END,
  now() - interval '2 days' + n * interval '1 millisecond',
  CASE WHEN n <= 447
    THEN now() - interval '4 days'
    ELSE now() - interval '3 days'
      + (((n - 448) % 720) + 1) * interval '1 second'
  END
FROM generate_series(1, 42384) n;

CREATE TEMP TABLE scale_fifo_baseline AS
SELECT domain
FROM public.site_category_pages
WHERE status = 'pending' AND next_attempt_at <= now()
ORDER BY next_attempt_at, created_at, id
LIMIT 4;

\timing on
CREATE TEMP TABLE scale_claim_batch AS
SELECT * FROM public.claim_site_category_pages(4);
\timing off

DO $test$
DECLARE
  fifo_domains integer;
  fair_domains integer;
  claimed_rows integer;
BEGIN
  SELECT count(DISTINCT domain) INTO fifo_domains FROM pg_temp.scale_fifo_baseline;
  SELECT count(DISTINCT domain), count(*) INTO fair_domains, claimed_rows
  FROM pg_temp.scale_claim_batch;

  IF fifo_domains <> 1 THEN
    RAISE EXCEPTION 'large FIFO baseline expected one hot domain, got %', fifo_domains;
  END IF;
  IF fair_domains <> 4 OR claimed_rows <> 4 THEN
    RAISE EXCEPTION 'large fair batch expected four distinct domains; got % domains / % rows',
      fair_domains, claimed_rows;
  END IF;
END;
$test$;

SELECT 'domain fairness, active-domain exclusion, lease recovery, ACL and 42k-scale tests passed' AS result;
