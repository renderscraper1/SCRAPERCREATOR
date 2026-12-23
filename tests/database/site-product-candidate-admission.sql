-- Behavioral and scale tests for the actual admission RPC from the migration.

SET statement_timeout = '30s';

-- Test 1: validated source-page category wins; admission never runs the JSONB
-- resolver; unresolved categories stay NULL; promotional candidates are excluded.
TRUNCATE public.product_extraction_queue, public.site_crawl_candidates,
  public.site_category_pages;

INSERT INTO public.site_category_pages(
  domain, category_url, page_url, normalized_url, category_id
) VALUES (
  'shop.example',
  'https://shop.example/category/tools',
  'https://shop.example/category/tools',
  'https://shop.example/category/tools',
  '11111111-1111-1111-1111-111111111111'
);

INSERT INTO public.site_crawl_candidates(
  domain, url, normalized_url, discovered_from, candidate_type, status, first_seen_at
) VALUES
  ('shop.example','https://shop.example/product/source-category',
   'https://shop.example/product/source-category','https://shop.example/category/tools',
   'product','pending',now()-interval '4 minutes'),
  ('shop.example','https://shop.example/resolver-fallback/product',
   'https://shop.example/resolver-fallback/product',null,
   'product','pending',now()-interval '3 minutes'),
  ('shop.example','https://shop.example/product/no-category',
   'https://shop.example/product/no-category',null,
   'product','pending',now()-interval '2 minutes'),
  ('shop.example','https://shop.example/category/christmas',
   'https://shop.example/category/christmas',null,
   'promo','pending',now()-interval '5 minutes'),
  ('shop.example','https://shop.example/product/not-in-first-batch',
   'https://shop.example/product/not-in-first-batch',null,
   'product','pending',now()-interval '1 minute');

DO $test$
DECLARE
  admitted integer;
  source_category uuid;
  unresolved_category uuid;
  missing_category uuid;
BEGIN
  admitted := public.admit_site_product_candidates(3, 100);
  IF admitted <> 3 THEN
    RAISE EXCEPTION 'expected 3 admitted product candidates, got %', admitted;
  END IF;

  SELECT category_id INTO source_category
  FROM public.product_extraction_queue
  WHERE url='https://shop.example/product/source-category';
  IF source_category <> '11111111-1111-1111-1111-111111111111'::uuid THEN
    RAISE EXCEPTION 'validated listing-page category must take precedence; got %', source_category;
  END IF;

  SELECT category_id INTO unresolved_category
  FROM public.product_extraction_queue
  WHERE url='https://shop.example/resolver-fallback/product';
  IF unresolved_category IS NOT NULL THEN
    RAISE EXCEPTION 'admission must leave category unresolved when the source page has no validated category; got %', unresolved_category;
  END IF;

  SELECT category_id INTO missing_category
  FROM public.product_extraction_queue
  WHERE url='https://shop.example/product/no-category';
  IF missing_category IS NOT NULL THEN
    RAISE EXCEPTION 'admission must not invent a category for an unclassified product';
  END IF;

  IF (SELECT status FROM public.site_crawl_candidates
      WHERE url='https://shop.example/category/christmas') <> 'pending' THEN
    RAISE EXCEPTION 'promo candidates must remain outside the product extraction queue';
  END IF;
  IF (SELECT status FROM public.site_crawl_candidates
      WHERE url='https://shop.example/product/not-in-first-batch') <> 'pending' THEN
    RAISE EXCEPTION 'candidate beyond the batch limit must remain pending';
  END IF;
  IF (SELECT count(*) FROM public.site_crawl_candidates WHERE status='queued') <> 3 THEN
    RAISE EXCEPTION 'exactly the three admitted candidates should be marked queued';
  END IF;
END;
$test$;

-- Test 2: preserve the active extraction backlog high-water mark.
TRUNCATE public.product_extraction_queue, public.site_crawl_candidates;

INSERT INTO public.product_extraction_queue(url,status,attempts,max_attempts)
SELECT 'https://existing-' || n || '.example/product/1','pending',0,5
FROM generate_series(1,10) AS n;

INSERT INTO public.site_crawl_candidates(
  domain,url,normalized_url,candidate_type,status
) VALUES (
  'new.example','https://new.example/product/1',
  'https://new.example/product/1','product','pending'
);

DO $test$
DECLARE
  admitted integer;
BEGIN
  admitted := public.admit_site_product_candidates(5, 10);
  IF admitted <> 0 THEN
    RAISE EXCEPTION 'admission must stop at the active backlog limit; got %', admitted;
  END IF;
  IF (SELECT status FROM public.site_crawl_candidates
      WHERE url='https://new.example/product/1') <> 'pending' THEN
    RAISE EXCEPTION 'high-water mark must not consume or mark the pending candidate';
  END IF;
END;
$test$;

-- Test 3: production-shaped candidate/page volume. The ordered partial index
-- must serve the batch selection, and page context must use indexed point lookups.
TRUNCATE public.product_extraction_queue, public.site_crawl_candidates,
  public.site_category_pages;

INSERT INTO public.site_category_pages(
  domain,category_url,page_url,normalized_url,category_id
)
SELECT
  'store-' || lpad((((n-1) % 721) + 1)::text,4,'0') || '.example',
  'https://store-' || lpad((((n-1) % 721) + 1)::text,4,'0') || '.example/category',
  CASE
    WHEN n <= 721 THEN
      'https://store-' || lpad(n::text,4,'0') || '.example/category/main'
    ELSE
      'https://store-' || lpad((((n-1) % 721) + 1)::text,4,'0') || '.example/category/page/' || n
  END,
  'https://store-' || lpad((((n-1) % 721) + 1)::text,4,'0') || '.example/category/page/' || n,
  ('10000000-0000-0000-0000-' || lpad(n::text,12,'0'))::uuid
FROM generate_series(1,48538) AS n;

INSERT INTO public.site_crawl_candidates(
  domain,url,normalized_url,discovered_from,candidate_type,status,score,first_seen_at,last_seen_at
)
SELECT
  'store-' || lpad((((n-1) % 721) + 1)::text,4,'0') || '.example',
  'https://store-' || lpad((((n-1) % 721) + 1)::text,4,'0') || '.example/product/' || n,
  'https://store-' || lpad((((n-1) % 721) + 1)::text,4,'0') || '.example/product/' || n,
  'https://store-' || lpad((((n-1) % 721) + 1)::text,4,'0') || '.example/category/main',
  CASE WHEN n <= 169747 THEN 'product' ELSE 'promo' END,
  'pending',
  0.9,
  now()-interval '2 days' + n*interval '1 millisecond',
  now()
FROM generate_series(1,170000) AS n;

ANALYZE public.site_crawl_candidates;
ANALYZE public.site_category_pages;
ANALYZE public.product_extraction_queue;

DO $test$
DECLARE
  candidate_plan json;
  page_plan json;
  admitted integer;
  elapsed_ms numeric;
  started_at timestamptz;
  claimed_domains integer;
  selected_rows integer;
BEGIN
  EXECUTE $sql$
    EXPLAIN (FORMAT JSON)
    SELECT c.id
    FROM public.site_crawl_candidates c
    WHERE c.candidate_type='product'
      AND c.status='pending'
    ORDER BY c.first_seen_at,c.id
    FOR UPDATE OF c SKIP LOCKED
    LIMIT 5
  $sql$ INTO candidate_plan;

  IF candidate_plan::text NOT LIKE '%site_crawl_candidates_product_pending_admission_idx%' THEN
    RAISE EXCEPTION 'candidate batch selection did not use the ordered partial index: %',
      candidate_plan;
  END IF;

  EXECUTE $sql$
    EXPLAIN (FORMAT JSON)
    SELECT p.category_id
    FROM public.site_category_pages p
    WHERE p.domain='store-0001.example'
      AND p.page_url='https://store-0001.example/category/main'
  $sql$ INTO page_plan;

  IF page_plan::text NOT LIKE '%site_category_pages_domain_page_url_admission_idx%' THEN
    RAISE EXCEPTION 'category source-page lookup did not use the composite index: %',
      page_plan;
  END IF;

  started_at := clock_timestamp();
  admitted := public.admit_site_product_candidates(5, 10000);
  elapsed_ms := extract(epoch FROM (clock_timestamp()-started_at))*1000;

  IF admitted <> 5 THEN
    RAISE EXCEPTION 'scale admission expected 5 rows, got %', admitted;
  END IF;
  IF elapsed_ms > 3000 THEN
    RAISE EXCEPTION 'scale admission took % ms; expected < 3000 ms with the ordered index', elapsed_ms;
  END IF;

  SELECT count(DISTINCT split_part(split_part(url,'://',2),'/',1)),count(*)
  INTO claimed_domains,selected_rows
  FROM public.product_extraction_queue
  WHERE status='pending';

  IF selected_rows <> 5 OR claimed_domains <> 5 THEN
    RAISE EXCEPTION 'scale batch should admit five URLs across five domains; got % URLs across % domains',
      selected_rows,claimed_domains;
  END IF;

  IF (SELECT count(*) FROM public.site_crawl_candidates
      WHERE candidate_type='product' AND status='pending') <> 169742 THEN
    RAISE EXCEPTION 'scale admission should leave 169742 product candidates pending';
  END IF;

  RAISE NOTICE 'scale candidate admission completed in % ms',round(elapsed_ms,2);
END;
$test$;

-- Service-role-only function permissions.
DO $test$
BEGIN
  IF has_function_privilege('anon',
      'public.admit_site_product_candidates(integer,integer)','EXECUTE') THEN
    RAISE EXCEPTION 'anon must not execute product-candidate admission';
  END IF;
  IF has_function_privilege('authenticated',
      'public.admit_site_product_candidates(integer,integer)','EXECUTE') THEN
    RAISE EXCEPTION 'authenticated must not execute product-candidate admission';
  END IF;
  IF NOT has_function_privilege('service_role',
      'public.admit_site_product_candidates(integer,integer)','EXECUTE') THEN
    RAISE EXCEPTION 'service_role must retain product-candidate admission execution';
  END IF;
END;
$test$;

SELECT 'product-candidate admission functional, high-water, 170k-candidate scale, indexes and ACL tests passed' AS result;
