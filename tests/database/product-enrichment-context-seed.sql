-- 250 global products x 24 stores = 6,000 verified extraction rows.
-- The first store is intentionally missing brand/category for the first GTIN;
-- the remaining stores provide a high-confidence multi-store consensus.
ALTER TABLE public.product_extractions
  DISABLE TRIGGER product_extractions_global_identity_trigger;

WITH numbered AS (
  SELECT n, lpad((900000000000::bigint + n)::text, 12, '0') AS body
  FROM generate_series(1, 250) AS n
),
check_digits AS (
  SELECT
    numbered.n,
    numbered.body,
    ((10 - (sum(
      substring(numbered.body FROM positions.position FOR 1)::integer
      * CASE WHEN mod(13 - positions.position, 2) = 1 THEN 3 ELSE 1 END
    ) % 10)) % 10)::text AS check_digit
  FROM numbered
  CROSS JOIN generate_series(1, 12) AS positions(position)
  GROUP BY numbered.n, numbered.body
),
gtins AS (
  SELECT n, body || check_digit AS gtin
  FROM check_digits
)
INSERT INTO public.global_products(gtin, gtin14_key, name, brand)
SELECT
  gtins.gtin,
  lpad(gtins.gtin, 14, '0'),
  'enrichment-benchmark-' || lpad(gtins.n::text, 4, '0'),
  'Brand ' || lpad(gtins.n::text, 4, '0')
FROM gtins;

INSERT INTO public.product_extractions(
  url,domain,ean,ean_verified,name,brand,category,global_product_id,
  platform,subcategory,status,confidence,evidence,created_at,fetched_at,updated_at
)
SELECT
  'https://scale-store-' || lpad(stores.store_no::text, 3, '0')
    || '.example/products/' || gp.gtin,
  'scale-store-' || lpad(stores.store_no::text, 3, '0') || '.example',
  gp.gtin,
  true,
  CASE
    WHEN gp.name='enrichment-benchmark-0002' AND stores.store_no=1 THEN 'Acme Coffee 250 G'
    WHEN gp.name='enrichment-benchmark-0002' THEN 'Coffee 250 G'
    ELSE 'Sample Product ' || substring(gp.name FROM '([0-9]{4})
    WHEN gp.name='enrichment-benchmark-0001' AND stores.store_no=1 THEN NULL
    WHEN gp.name='enrichment-benchmark-0002' AND stores.store_no=3 THEN NULL
    WHEN gp.name='enrichment-benchmark-0002' AND stores.store_no=1 THEN 'Acme'
    WHEN gp.name='enrichment-benchmark-0002' THEN 'Acmee'
    WHEN gp.name='enrichment-benchmark-0004' AND stores.store_no=1 THEN NULL
    WHEN gp.name='enrichment-benchmark-0004' AND stores.store_no <= 12 THEN 'Alpha'
    WHEN gp.name='enrichment-benchmark-0004' THEN 'Beta'
    ELSE gp.brand
  END,
  CASE
    WHEN gp.name='enrichment-benchmark-0001' AND stores.store_no=1 THEN NULL
    WHEN gp.name='enrichment-benchmark-0003' AND stores.store_no=1 THEN 'Cafetería'
    WHEN gp.name='enrichment-benchmark-0003' THEN NULL
    WHEN gp.name='enrichment-benchmark-0004' AND stores.store_no=1 THEN NULL
    WHEN gp.name='enrichment-benchmark-0004' AND stores.store_no <= 12 THEN 'Hogar'
    WHEN gp.name='enrichment-benchmark-0004' THEN 'Bazar'
    ELSE 'Hogar'
  END,
  gp.id,
  'fixture',
  NULL,
  'complete',
  0.95,
  jsonb_build_object(
    'brand',jsonb_build_object('confidence',0.95),
    'category',jsonb_build_object('confidence',0.90)
  ),
  now(),now(),now()
FROM public.global_products gp
CROSS JOIN generate_series(1,24) AS stores(store_no)
WHERE gp.name LIKE 'enrichment-benchmark-%';

ALTER TABLE public.product_extractions
  ENABLE TRIGGER product_extractions_global_identity_trigger;

INSERT INTO public.product_extractions(
  url,domain,ean,ean_verified,name,brand,category,platform,status,confidence,evidence
)
VALUES (
  'https://no-gtin.example/product/source-only',
  'no-gtin.example',NULL,false,
  'Observed Source Product','Observed Brand','Observed Category',
  'fixture','complete',0.9,'{}'::jsonb
);

ANALYZE public.product_extractions;
ANALYZE public.global_products;
)
      || ' Variant ' || lpad(stores.store_no::text, 3, '0')
  END,
  CASE
    WHEN gp.name='enrichment-benchmark-0001' AND stores.store_no=1 THEN NULL
    WHEN gp.name='enrichment-benchmark-0002' AND stores.store_no=3 THEN NULL
    WHEN gp.name='enrichment-benchmark-0002' AND stores.store_no=1 THEN 'Acme'
    WHEN gp.name='enrichment-benchmark-0002' THEN 'Acmee'
    WHEN gp.name='enrichment-benchmark-0004' AND stores.store_no=1 THEN NULL
    WHEN gp.name='enrichment-benchmark-0004' AND stores.store_no <= 12 THEN 'Alpha'
    WHEN gp.name='enrichment-benchmark-0004' THEN 'Beta'
    ELSE gp.brand
  END,
  CASE
    WHEN gp.name='enrichment-benchmark-0001' AND stores.store_no=1 THEN NULL
    WHEN gp.name='enrichment-benchmark-0003' AND stores.store_no=1 THEN 'Cafetería'
    WHEN gp.name='enrichment-benchmark-0003' THEN NULL
    WHEN gp.name='enrichment-benchmark-0004' AND stores.store_no=1 THEN NULL
    WHEN gp.name='enrichment-benchmark-0004' AND stores.store_no <= 12 THEN 'Hogar'
    WHEN gp.name='enrichment-benchmark-0004' THEN 'Bazar'
    ELSE 'Hogar'
  END,
  gp.id,
  'fixture',
  NULL,
  'complete',
  0.95,
  jsonb_build_object(
    'brand',jsonb_build_object('confidence',0.95),
    'category',jsonb_build_object('confidence',0.90)
  ),
  now(),now(),now()
FROM public.global_products gp
CROSS JOIN generate_series(1,24) AS stores(store_no)
WHERE gp.name LIKE 'enrichment-benchmark-%';

ALTER TABLE public.product_extractions
  ENABLE TRIGGER product_extractions_global_identity_trigger;

INSERT INTO public.product_extractions(
  url,domain,ean,ean_verified,name,brand,category,platform,status,confidence,evidence
)
VALUES (
  'https://no-gtin.example/product/source-only',
  'no-gtin.example',NULL,false,
  'Observed Source Product','Observed Brand','Observed Category',
  'fixture','complete',0.9,'{}'::jsonb
);

ANALYZE public.product_extractions;
ANALYZE public.global_products;
)
      || ' Variant ' || lpad(stores.store_no::text, 3, '0')
  END,
  CASE
    WHEN gp.name='enrichment-benchmark-0001' AND stores.store_no=1 THEN NULL
    WHEN gp.name='enrichment-benchmark-0002' AND stores.store_no=3 THEN NULL
    WHEN gp.name='enrichment-benchmark-0002' AND stores.store_no=1 THEN 'Acme'
    WHEN gp.name='enrichment-benchmark-0002' THEN 'Acmee'
    WHEN gp.name='enrichment-benchmark-0004' AND stores.store_no=1 THEN NULL
    WHEN gp.name='enrichment-benchmark-0004' AND stores.store_no <= 12 THEN 'Alpha'
    WHEN gp.name='enrichment-benchmark-0004' THEN 'Beta'
    ELSE gp.brand
  END,
  CASE
    WHEN gp.name='enrichment-benchmark-0001' AND stores.store_no=1 THEN NULL
    WHEN gp.name='enrichment-benchmark-0003' AND stores.store_no=1 THEN 'Cafetería'
    WHEN gp.name='enrichment-benchmark-0003' THEN NULL
    WHEN gp.name='enrichment-benchmark-0004' AND stores.store_no=1 THEN NULL
    WHEN gp.name='enrichment-benchmark-0004' AND stores.store_no <= 12 THEN 'Hogar'
    WHEN gp.name='enrichment-benchmark-0004' THEN 'Bazar'
    ELSE 'Hogar'
  END,
  gp.id,
  'fixture',
  NULL,
  'complete',
  0.95,
  jsonb_build_object(
    'brand',jsonb_build_object('confidence',0.95),
    'category',jsonb_build_object('confidence',0.90)
  ),
  now(),now(),now()
FROM public.global_products gp
CROSS JOIN generate_series(1,24) AS stores(store_no)
WHERE gp.name LIKE 'enrichment-benchmark-%';

ALTER TABLE public.product_extractions
  ENABLE TRIGGER product_extractions_global_identity_trigger;

INSERT INTO public.product_extractions(
  url,domain,ean,ean_verified,name,brand,category,platform,status,confidence,evidence
)
VALUES (
  'https://no-gtin.example/product/source-only',
  'no-gtin.example',NULL,false,
  'Observed Source Product','Observed Brand','Observed Category',
  'fixture','complete',0.9,'{}'::jsonb
);

ANALYZE public.product_extractions;
ANALYZE public.global_products;
)
      || ' Variant ' || lpad(stores.store_no::text, 3, '0')
  END,
  CASE
    WHEN gp.name='enrichment-benchmark-0001' AND stores.store_no=1 THEN NULL
    WHEN gp.name='enrichment-benchmark-0002' AND stores.store_no=3 THEN NULL
    WHEN gp.name='enrichment-benchmark-0002' AND stores.store_no=1 THEN 'Acme'
    WHEN gp.name='enrichment-benchmark-0002' THEN 'Acmee'
    WHEN gp.name='enrichment-benchmark-0004' AND stores.store_no=1 THEN NULL
    WHEN gp.name='enrichment-benchmark-0004' AND stores.store_no <= 12 THEN 'Alpha'
    WHEN gp.name='enrichment-benchmark-0004' THEN 'Beta'
    ELSE gp.brand
  END,
  CASE
    WHEN gp.name='enrichment-benchmark-0001' AND stores.store_no=1 THEN NULL
    WHEN gp.name='enrichment-benchmark-0003' AND stores.store_no=1 THEN 'Cafetería'
    WHEN gp.name='enrichment-benchmark-0003' THEN NULL
    WHEN gp.name='enrichment-benchmark-0004' AND stores.store_no=1 THEN NULL
    WHEN gp.name='enrichment-benchmark-0004' AND stores.store_no <= 12 THEN 'Hogar'
    WHEN gp.name='enrichment-benchmark-0004' THEN 'Bazar'
    ELSE 'Hogar'
  END,
  gp.id,
  'fixture',
  NULL,
  'complete',
  0.95,
  jsonb_build_object(
    'brand',jsonb_build_object('confidence',0.95),
    'category',jsonb_build_object('confidence',0.90)
  ),
  now(),now(),now()
FROM public.global_products gp
CROSS JOIN generate_series(1,24) AS stores(store_no)
WHERE gp.name LIKE 'enrichment-benchmark-%';

ALTER TABLE public.product_extractions
  ENABLE TRIGGER product_extractions_global_identity_trigger;

INSERT INTO public.product_extractions(
  url,domain,ean,ean_verified,name,brand,category,platform,status,confidence,evidence
)
VALUES (
  'https://no-gtin.example/product/source-only',
  'no-gtin.example',NULL,false,
  'Observed Source Product','Observed Brand','Observed Category',
  'fixture','complete',0.9,'{}'::jsonb
);

ANALYZE public.product_extractions;
ANALYZE public.global_products;
