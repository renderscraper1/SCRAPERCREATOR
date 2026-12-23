-- Verify the ledger-backed fair claim functions against large, multi-domain queues.
-- This script is run only on the disposable PostgreSQL service in GitHub Actions.

-- Both activity ledgers and the lock-time partial indexes must exist and be valid.
DO $test$
DECLARE
  category_index_valid boolean;
  product_index_valid boolean;
BEGIN
  IF to_regclass('private.site_category_domain_claim_activity') IS NULL THEN
    RAISE EXCEPTION 'category domain activity ledger is missing';
  END IF;
  IF to_regclass('private.product_extraction_domain_claim_activity') IS NULL THEN
    RAISE EXCEPTION 'product domain activity ledger is missing';
  END IF;

  SELECT indisvalid INTO category_index_valid
  FROM pg_index
  WHERE indexrelid = to_regclass('public.site_category_pages_processing_lease_idx');
  SELECT indisvalid INTO product_index_valid
  FROM pg_index
  WHERE indexrelid = to_regclass('public.product_extraction_queue_processing_lease_idx');

  IF coalesce(category_index_valid, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'category processing lease index is missing or invalid';
  END IF;
  IF coalesce(product_index_valid, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'product processing lease index is missing or invalid';
  END IF;
END;
$test$;

-- Category pages: 42,384 pages across one hot store and 12700 other stores.
TRUNCATE public.site_category_pages;
TRUNCATE private.site_category_domain_claim_activity;

INSERT INTO public.site_category_pages(
  domain, category_url, page_url, normalized_url, next_attempt_at, created_at, updated_at
)
SELECT
  CASE
    WHEN n <= 447 THEN 'hot-store'
    ELSE 'store-' || lpad((((n - 448) % 12700) + 1)::text, 4, '0')
  END,
  'https://' ||
    CASE
      WHEN n <= 447 THEN 'hot-store'
      ELSE 'store-' || lpad((((n - 448) % 12700) + 1)::text, 4, '0')
    END || '.example/category/all',
  'https://' ||
    CASE
      WHEN n <= 447 THEN 'hot-store'
      ELSE 'store-' || lpad((((n - 448) % 12700) + 1)::text, 4, '0')
    END || '.example/category/page-' || n,
  'ledger-category-page-' || n,
  CASE WHEN n <= 447
    THEN now() - interval '4 hours' + n * interval '1 millisecond'
    ELSE now() - interval '3 hours' + n * interval '1 millisecond'
  END,
  now() - interval '2 days' + n * interval '1 millisecond',
  now() - interval '2 days' + n * interval '1 millisecond'
FROM generate_series(1, 42384) n;

ANALYZE public.site_category_pages;

CREATE TEMP TABLE category_first_batch AS
SELECT * FROM public.site_category_pages WHERE false;
CREATE TEMP TABLE category_second_batch AS
SELECT * FROM public.site_category_pages WHERE false;

DO $test$
DECLARE
  started_at timestamptz;
  elapsed_ms numeric;
  rows_claimed integer;
  domains_claimed integer;
  hot_claimed integer;
BEGIN
  started_at := clock_timestamp();
  INSERT INTO pg_temp.category_first_batch
  SELECT * FROM public.claim_site_category_pages(4);
  elapsed_ms := extract(epoch FROM (clock_timestamp() - started_at)) * 1000;

  SELECT count(*), count(DISTINCT domain),
         count(*) FILTER (WHERE domain = 'hot-store')
    INTO rows_claimed, domains_claimed, hot_claimed
  FROM pg_temp.category_first_batch;

  IF rows_claimed <> 4 OR domains_claimed <> 4 OR hot_claimed > 1 THEN
    RAISE EXCEPTION 'first category batch expected 4 rows from 4 distinct domains; got % rows, % domains, % hot-store rows',
      rows_claimed, domains_claimed, hot_claimed;
  END IF;
  IF elapsed_ms > 2000 THEN
    RAISE EXCEPTION '42k category claim took % ms; limit is 2000 ms', elapsed_ms;
  END IF;

  IF (SELECT count(*) FROM private.site_category_domain_claim_activity) <> 4 THEN
    RAISE EXCEPTION 'category activity ledger should contain four claimed domains';
  END IF;

  started_at := clock_timestamp();
  INSERT INTO pg_temp.category_second_batch
  SELECT * FROM public.claim_site_category_pages(4);
  elapsed_ms := extract(epoch FROM (clock_timestamp() - started_at)) * 1000;

  SELECT count(*), count(DISTINCT domain)
    INTO rows_claimed, domains_claimed
  FROM pg_temp.category_second_batch;

  IF rows_claimed <> 4 OR domains_claimed <> 4 THEN
    RAISE EXCEPTION 'second category batch expected four new domains; got % rows / % domains',
      rows_claimed, domains_claimed;
  END IF;
  IF EXISTS (
    SELECT 1 FROM pg_temp.category_first_batch a
    JOIN pg_temp.category_second_batch b USING (domain)
  ) THEN
    RAISE EXCEPTION 'category claim repeated a domain with a live lease';
  END IF;
  IF elapsed_ms > 2000 THEN
    RAISE EXCEPTION 'second 42k category claim took % ms; limit is 2000 ms', elapsed_ms;
  END IF;
END;
$test$;

-- Product extraction: 20,000 pending URLs across one hot store and 720 other stores.
-- This is a deliberate over-capacity historical fixture used to benchmark claim
-- fairness on an already-populated queue. Temporarily suspend only the row
-- counter trigger while loading the synthetic rows, then reconcile the counter
-- to the seeded count before re-enabling it. The production cap remains active
-- for every normal insert/requeue path and the TRUNCATE reset trigger stays on.
DO $disable_backlog_row_trigger$
BEGIN
  IF EXISTS (
    SELECT 1
    FROM pg_catalog.pg_trigger
    WHERE tgrelid = 'public.product_extraction_queue'::regclass
      AND tgname = 'product_extraction_queue_backlog_state_row_trg'
      AND NOT tgisinternal
  ) THEN
    EXECUTE 'ALTER TABLE public.product_extraction_queue DISABLE TRIGGER product_extraction_queue_backlog_state_row_trg';
  END IF;
END;
$disable_backlog_row_trigger$;

TRUNCATE public.product_extraction_queue;
TRUNCATE private.product_extraction_domain_claim_activity;

INSERT INTO public.product_extraction_queue(
  url, status, attempts, max_attempts, next_attempt_at, created_at, updated_at
)
SELECT
  'https://' ||
    CASE
      WHEN n <= 447 THEN 'hot-store.example'
      ELSE 'store-' || lpad((((n - 448) % 720) + 1)::text, 4, '0') || '.example'
    END || '/product/' || n,
  'pending', 0, 3,
  CASE WHEN n <= 447
    THEN now() - interval '4 hours' + n * interval '1 millisecond'
    ELSE now() - interval '3 hours' + n * interval '1 millisecond'
  END,
  now() - interval '2 days' + n * interval '1 millisecond',
  now() - interval '2 days' + n * interval '1 millisecond'
FROM generate_series(1, 20000) n;

-- Keep the private test counter accurate for this intentionally over-capacity
-- fixture. Claiming pending -> processing is an active-neutral transition.
DO $reconcile_backlog_fixture$
BEGIN
  IF to_regclass('private.product_extraction_queue_backlog_state') IS NOT NULL THEN
    UPDATE private.product_extraction_queue_backlog_state
    SET active_count = 20000,
        updated_at = clock_timestamp()
    WHERE singleton;

    EXECUTE 'ALTER TABLE public.product_extraction_queue ENABLE TRIGGER product_extraction_queue_backlog_state_row_trg';
  END IF;
END;
$reconcile_backlog_fixture$;

ANALYZE public.product_extraction_queue;

CREATE TEMP TABLE product_first_batch AS
SELECT * FROM public.product_extraction_queue WHERE false;
CREATE TEMP TABLE product_second_batch AS
SELECT * FROM public.product_extraction_queue WHERE false;

DO $test$
DECLARE
  started_at timestamptz;
  elapsed_ms numeric;
  rows_claimed integer;
  domains_claimed integer;
  hot_claimed integer;
BEGIN
  started_at := clock_timestamp();
  INSERT INTO pg_temp.product_first_batch
  SELECT * FROM public.claim_product_extraction_jobs(5);
  elapsed_ms := extract(epoch FROM (clock_timestamp() - started_at)) * 1000;

  SELECT count(*),
         count(DISTINCT public.product_extraction_queue_domain(url)),
         count(*) FILTER (WHERE public.product_extraction_queue_domain(url) = 'hot-store.example')
    INTO rows_claimed, domains_claimed, hot_claimed
  FROM pg_temp.product_first_batch;

  IF rows_claimed <> 5 OR domains_claimed <> 5 OR hot_claimed > 1 THEN
    RAISE EXCEPTION 'first product batch expected 5 rows from 5 distinct domains; got % rows, % domains, % hot-store rows',
      rows_claimed, domains_claimed, hot_claimed;
  END IF;
  IF elapsed_ms > 2000 THEN
    RAISE EXCEPTION '20k product claim took % ms; limit is 2000 ms', elapsed_ms;
  END IF;
  IF (SELECT count(*) FROM private.product_extraction_domain_claim_activity) <> 5 THEN
    RAISE EXCEPTION 'product activity ledger should contain five claimed domains';
  END IF;

  started_at := clock_timestamp();
  INSERT INTO pg_temp.product_second_batch
  SELECT * FROM public.claim_product_extraction_jobs(5);
  elapsed_ms := extract(epoch FROM (clock_timestamp() - started_at)) * 1000;

  SELECT count(*), count(DISTINCT public.product_extraction_queue_domain(url))
    INTO rows_claimed, domains_claimed
  FROM pg_temp.product_second_batch;

  IF rows_claimed <> 5 OR domains_claimed <> 5 THEN
    RAISE EXCEPTION 'second product batch expected five new domains; got % rows / % domains',
      rows_claimed, domains_claimed;
  END IF;
  IF EXISTS (
    SELECT 1
    FROM pg_temp.product_first_batch a
    JOIN pg_temp.product_second_batch b
      ON public.product_extraction_queue_domain(a.url) =
         public.product_extraction_queue_domain(b.url)
  ) THEN
    RAISE EXCEPTION 'product claim repeated a domain with a live lease';
  END IF;
  IF elapsed_ms > 2000 THEN
    RAISE EXCEPTION 'second 20k product claim took % ms; limit is 2000 ms', elapsed_ms;
  END IF;
END;
$test$;

-- Revalidation candidates retain priority over ordinary work.
TRUNCATE public.product_extraction_queue;
TRUNCATE private.product_extraction_domain_claim_activity;

INSERT INTO public.product_extraction_queue(
  url,status,attempts,max_attempts,next_attempt_at,last_error,created_at,updated_at
) VALUES
  ('https://ordinary-domain.example/product/ordinary','pending',0,3,
   now()-interval '2 hours',null,now()-interval '2 hours',now()-interval '2 hours'),
  ('https://revalidation-domain.example/product/revalidate','pending',0,3,
   now()-interval '1 hour','revalidate_gtin_7791293046877',now()-interval '1 hour',now()-interval '1 hour');

CREATE TEMP TABLE revalidation_batch AS
SELECT * FROM public.claim_product_extraction_jobs(1);

DO $test$
BEGIN
  IF (SELECT url FROM pg_temp.revalidation_batch LIMIT 1)
      <> 'https://revalidation-domain.example/product/revalidate' THEN
    RAISE EXCEPTION 'GTIN revalidation priority was not preserved';
  END IF;
END;
$test$;

-- Lease recovery still moves stale jobs back to pending and does not immediately claim them.
TRUNCATE public.product_extraction_queue;
TRUNCATE private.product_extraction_domain_claim_activity;

INSERT INTO public.product_extraction_queue(
  url,status,attempts,max_attempts,next_attempt_at,locked_at,last_error,created_at,updated_at
) VALUES
  ('https://stale-domain.example/product/stale','processing',1,4,
   now()-interval '1 hour',now()-interval '15 minutes',null,now()-interval '1 day',now()-interval '15 minutes'),
  ('https://active-domain.example/product/active','processing',1,4,
   now()-interval '1 hour',now(),null,now()-interval '1 day',now()),
  ('https://other-domain.example/product/ready','pending',0,4,
   now()-interval '30 minutes',null,null,now()-interval '12 hours',now()-interval '12 hours');

CREATE TEMP TABLE stale_recovery_claim AS
SELECT * FROM public.claim_product_extraction_jobs(2);

DO $test$
DECLARE
  stale_status text;
  stale_attempts integer;
  stale_retry timestamptz;
BEGIN
  SELECT status,attempts,next_attempt_at
    INTO stale_status,stale_attempts,stale_retry
  FROM public.product_extraction_queue
  WHERE url='https://stale-domain.example/product/stale';

  IF stale_status <> 'pending' OR stale_attempts <> 1 OR stale_retry <= now() THEN
    RAISE EXCEPTION 'stale lease was not safely deferred: status %, attempts %, retry %',
      stale_status,stale_attempts,stale_retry;
  END IF;

  IF (SELECT status FROM public.product_extraction_queue
      WHERE url='https://active-domain.example/product/active') <> 'processing' THEN
    RAISE EXCEPTION 'live processing lease should remain untouched';
  END IF;
END;
$test$;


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


SELECT 'ledger-backed category/product claims, domain fairness, lease recovery, revalidation priority and 42k/20k performance tests passed' AS result;
