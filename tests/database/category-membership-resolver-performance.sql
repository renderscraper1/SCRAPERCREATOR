-- Behavioral + scale tests for the actual domain-prefiltered category resolver.
TRUNCATE public.site_categories;

-- Exact membership handles www, case, query strings and trailing slash.
INSERT INTO public.site_categories(id,domain,canonical_url,name,signals) VALUES
 ('10000000-0000-0000-0000-000000000001','shop.example','https://shop.example/category/tools','Tools',
  jsonb_build_object('product_url_keys',jsonb_build_array('HTTPS://WWW.SHOP.EXAMPLE/product/Exact-Key/?from=listing'))),
 ('10000000-0000-0000-0000-000000000002','shop.example','https://shop.example/category/home','Home',
  jsonb_build_object('product_url_keys',jsonb_build_array('https://shop.example/product/other/home'))),
 ('10000000-0000-0000-0000-000000000003','shop.example','https://shop.example/another/tools','Another tools',
  jsonb_build_object('product_url_keys',jsonb_build_array('https://shop.example/product/shared-key'))),
 ('10000000-0000-0000-0000-000000000004','shop.example','https://shop.example/category/shared','Shared',
  jsonb_build_object('product_url_keys',jsonb_build_array('https://shop.example/product/shared-key'))),
 ('10000000-0000-0000-0000-000000000005','other.example','https://other.example/category/tools','Other store',
  jsonb_build_object('product_url_keys',jsonb_build_array('https://other.example/product/Exact-Key'))),
 ('10000000-0000-0000-0000-000000000006','shop.example','https://shop.example/category/malformed','Malformed',
  jsonb_build_object('product_url_keys','not-an-array'));

DO $test$
DECLARE
  exact_id uuid;
  suffix_id uuid;
  ambiguous_id uuid;
  other_domain_id uuid;
  malformed_id uuid;
BEGIN
  exact_id := public.resolve_site_product_category_id(
    'WWW.SHOP.EXAMPLE','https://www.shop.example/product/exact-key/?campaign=ABC'
  );
  IF exact_id <> '10000000-0000-0000-0000-000000000001'::uuid THEN
    RAISE EXCEPTION 'exact canonical membership failed; got %',exact_id;
  END IF;

  suffix_id := public.resolve_site_product_category_id(
    'shop.example','https://shop.example/product/other'
  );
  IF suffix_id <> '10000000-0000-0000-0000-000000000002'::uuid THEN
    RAISE EXCEPTION 'unique category-route suffix did not resolve; got %',suffix_id;
  END IF;

  ambiguous_id := public.resolve_site_product_category_id(
    'shop.example','https://shop.example/product/shared-key'
  );
  IF ambiguous_id IS NOT NULL THEN
    RAISE EXCEPTION 'product listed under multiple categories must remain unassigned';
  END IF;

  other_domain_id := public.resolve_site_product_category_id(
    'shop.example','https://other.example/product/Exact-Key'
  );
  IF other_domain_id IS NOT NULL THEN
    RAISE EXCEPTION 'a product key from another domain must not match';
  END IF;

  malformed_id := public.resolve_site_product_category_id(
    'shop.example','https://shop.example/product/malformed'
  );
  IF malformed_id IS NOT NULL THEN
    RAISE EXCEPTION 'non-array product_url_keys must be ignored safely';
  END IF;

  IF has_function_privilege('anon','public.resolve_site_product_category_id(text,text)','EXECUTE')
     OR has_function_privilege('authenticated','public.resolve_site_product_category_id(text,text)','EXECUTE')
     OR NOT has_function_privilege('service_role','public.resolve_site_product_category_id(text,text)','EXECUTE') THEN
    RAISE EXCEPTION 'resolver execution must remain service_role-only';
  END IF;
END;
$test$;

-- Scale fixture: 50 domains × 20 categories × 100 keys = 100,000 JSON URL keys.
-- A lookup on one store must not expand keys belonging to the other 49 stores.
TRUNCATE public.site_categories;
INSERT INTO public.site_categories(domain,canonical_url,name,signals)
SELECT
  'store-' || lpad(d::text,3,'0') || '.example',
  'https://store-' || lpad(d::text,3,'0') || '.example/category/category-' || c,
  'category-' || c,
  jsonb_build_object(
    'product_url_keys',
    (SELECT jsonb_agg(
       'https://store-' || lpad(d::text,3,'0') || '.example/product/' || c || '/' || k
       ORDER BY k
     )
     FROM generate_series(1,100) AS k)
  )
FROM generate_series(1,50) AS d
CROSS JOIN generate_series(1,20) AS c;

ANALYZE public.site_categories;

DO $test$
DECLARE
  expected_id uuid;
  resolved_id uuid;
  started_at timestamptz;
  elapsed_ms numeric;
  i integer;
BEGIN
  SELECT id INTO expected_id
  FROM public.site_categories
  WHERE domain='store-042.example'
    AND name='category-7';

  started_at := clock_timestamp();
  FOR i IN 1..100 LOOP
    resolved_id := public.resolve_site_product_category_id(
      'store-042.example',
      'https://store-042.example/product/7/37'
    );
    IF resolved_id IS DISTINCT FROM expected_id THEN
      RAISE EXCEPTION 'scale resolver mismatch at iteration %; got % expected %',i,resolved_id,expected_id;
    END IF;
  END LOOP;
  elapsed_ms := extract(epoch FROM (clock_timestamp()-started_at))*1000;

  IF elapsed_ms > 5000 THEN
    RAISE EXCEPTION '100 indexed per-domain resolutions took % ms; limit is 5000 ms',elapsed_ms;
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM pg_index i
    WHERE i.indexrelid='public.site_categories_normalized_domain_resolver_idx'::regclass
      AND i.indisvalid
  ) THEN
    RAISE EXCEPTION 'normalized-domain resolver index is missing or invalid';
  END IF;
END;
$test$;

SELECT 'category resolver exact/suffix/ambiguity/domain isolation and 100k-key performance tests passed' AS result;
