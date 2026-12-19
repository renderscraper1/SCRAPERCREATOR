-- Seed deterministic legacy UUID fallback rows and verify narrow repair scope.
INSERT INTO public.product_extractions(
  url,domain,name,brand,ean,ean_verified,price,status,confidence,evidence,fetched_at,created_at,updated_at
) VALUES
(
  'https://hogarytecnologia.com.ar/p/abrelatas-con-destapador-kitchenaid-20cm/1160b26f-81a8-48e1-b436-22e2655a7114',
  'hogarytecnologia.com.ar',
  '1160b26f 81a8 48e1 B436 22e2655a7114',
  'KITCHENAID','7791293046877',true,987.65,'partial',0.62,
  '{"name":{"method":"product_url_slug","confidence":0.62},"page_fetch_failure":{"method":"robots_unavailable","source":"url_only_fallback"}}'::jsonb,
  '2026-12-01 12:00:00+00','2026-12-01 12:00:00+00','2026-12-01 12:00:00+00'
),
(
  'https://hogarytecnologia.com.ar/p/aire-acondicionado-split-candy-frio-calor-5332f/0104c298-c254-48f0-b5dd-a6b81a93b369',
  'hogarytecnologia.com.ar',
  '0104c298 C254 48f0 B5dd A6b81a93b369',
  NULL,NULL,false,NULL,'partial',0.62,
  '{"name":{"method":"product_url_slug","confidence":0.62},"page_fetch_failure":{"method":"fetch_timeout","source":"url_only_fallback"}}'::jsonb,
  '2026-12-01 12:00:00+00','2026-12-01 12:00:00+00','2026-12-01 12:00:00+00'
),
(
  'https://vinitos.ar/p/vino-malbec-bodega-demo/5be843f0-1111-4222-8333-aabbccddeeff',
  'vinitos.ar',
  '5be843f0 1111 4222 8333 Aabbccddeeff',
  NULL,NULL,false,NULL,'partial',0.62,
  '{"name":{"method":"product_url_slug","confidence":0.62},"page_fetch_failure":{"method":"http_404","source":"url_only_fallback"}}'::jsonb,
  '2026-12-01 12:00:00+00','2026-12-01 12:00:00+00','2026-12-01 12:00:00+00'
),
-- Must remain untouched: percent-encoded slug is outside the conservative ASCII allowlist.
(
  'https://hogarytecnologia.com.ar/p/caf%C3%A9-molido/5be843f0-1111-4222-8333-aabbccddeefe',
  'hogarytecnologia.com.ar',
  '5be843f0 1111 4222 8333 Aabbccddeefe',
  NULL,NULL,false,NULL,'partial',0.62,
  '{"name":{"method":"product_url_slug","confidence":0.62},"page_fetch_failure":{"method":"robots_unavailable","source":"url_only_fallback"}}'::jsonb,
  '2026-12-01 12:00:00+00','2026-12-01 12:00:00+00','2026-12-01 12:00:00+00'
),
-- Must remain untouched: descriptive name already exists.
(
  'https://hogarytecnologia.com.ar/p/tostadora-2-rebanadas/5be843f0-1111-4222-8333-aabbccddeefd',
  'hogarytecnologia.com.ar',
  'Tostadora 2 Rebanadas',
  'Demo',NULL,false,NULL,'partial',0.8,
  '{"name":{"method":"json_ld_or_embedded_product","confidence":0.98}}'::jsonb,
  '2026-12-01 12:00:00+00','2026-12-01 12:00:00+00','2026-12-01 12:00:00+00'
),
-- Must remain untouched: no explicit URL-only fallback provenance.
(
  'https://hogarytecnologia.com.ar/p/batidora-kitchenaid/5be843f0-1111-4222-8333-aabbccddeefc',
  'hogarytecnologia.com.ar',
  '5be843f0 1111 4222 8333 Aabbccddeefc',
  NULL,NULL,false,NULL,'partial',0.62,
  '{"name":{"method":"product_url_slug","confidence":0.62}}'::jsonb,
  '2026-12-01 12:00:00+00','2026-12-01 12:00:00+00','2026-12-01 12:00:00+00'
),
-- Must remain untouched: only one meaningful word in the previous path segment.
(
  'https://hogarytecnologia.com.ar/p/abrelatas/5be843f0-1111-4222-8333-aabbccddeefb',
  'hogarytecnologia.com.ar',
  '5be843f0 1111 4222 8333 Aabbccddeefb',
  NULL,NULL,false,NULL,'partial',0.62,
  '{"name":{"method":"product_url_slug","confidence":0.62},"page_fetch_failure":{"method":"robots_unavailable","source":"url_only_fallback"}}'::jsonb,
  '2026-12-01 12:00:00+00','2026-12-01 12:00:00+00','2026-12-01 12:00:00+00'
);

DO $test$
DECLARE
  repaired integer;
  first_name text;
  second_name text;
  third_name text;
  previous_value text;
  repair_method text;
  original_fetched_at timestamptz;
  original_status text;
  original_brand text;
  original_ean text;
  original_ean_verified boolean;
  original_price numeric;
  untouched_count integer;
BEGIN
  SELECT count(*) INTO repaired
  FROM public.product_extractions
  WHERE evidence->'name'->'repair'->>'method' = 'terminal_uuid_slug_repair';

  IF repaired <> 3 THEN
    RAISE EXCEPTION 'expected three conservative repairs, got %', repaired;
  END IF;

  SELECT name,evidence->'name'->>'legacy_value',
         evidence->'name'->'repair'->>'method',fetched_at,status,
         brand,ean,ean_verified,price
    INTO first_name,previous_value,repair_method,original_fetched_at,original_status,
         original_brand,original_ean,original_ean_verified,original_price
  FROM public.product_extractions
  WHERE url='https://hogarytecnologia.com.ar/p/abrelatas-con-destapador-kitchenaid-20cm/1160b26f-81a8-48e1-b436-22e2655a7114';

  IF first_name <> 'Abrelatas Con Destapador Kitchenaid 20cm' THEN
    RAISE EXCEPTION 'unexpected repaired name: %', first_name;
  END IF;
  IF previous_value <> '1160b26f 81a8 48e1 B436 22e2655a7114' OR
     repair_method <> 'terminal_uuid_slug_repair' THEN
    RAISE EXCEPTION 'legacy value or repair provenance was not preserved';
  END IF;
  IF original_fetched_at <> '2026-12-01 12:00:00+00'::timestamptz OR original_status <> 'partial' THEN
    RAISE EXCEPTION 'repair must not rewrite fetch time or extraction status';
  END IF;
  IF original_brand <> 'KITCHENAID' OR original_ean <> '7791293046877'
     OR original_ean_verified IS NOT TRUE OR original_price <> 987.65 THEN
    RAISE EXCEPTION 'repair must preserve brand, EAN verification and price';
  END IF;

  SELECT name INTO second_name
  FROM public.product_extractions
  WHERE url='https://hogarytecnologia.com.ar/p/aire-acondicionado-split-candy-frio-calor-5332f/0104c298-c254-48f0-b5dd-a6b81a93b369';
  IF second_name <> 'Aire Acondicionado Split Candy Frio Calor 5332f' THEN
    RAISE EXCEPTION 'unexpected numeric-token name: %', second_name;
  END IF;

  SELECT name INTO third_name
  FROM public.product_extractions
  WHERE url='https://vinitos.ar/p/vino-malbec-bodega-demo/5be843f0-1111-4222-8333-aabbccddeeff';
  IF third_name <> 'Vino Malbec Bodega Demo' THEN
    RAISE EXCEPTION 'unexpected third repaired name: %', third_name;
  END IF;

  SELECT count(*) INTO untouched_count
  FROM public.product_extractions
  WHERE url IN (
    'https://hogarytecnologia.com.ar/p/caf%C3%A9-molido/5be843f0-1111-4222-8333-aabbccddeefe',
    'https://hogarytecnologia.com.ar/p/tostadora-2-rebanadas/5be843f0-1111-4222-8333-aabbccddeefd',
    'https://hogarytecnologia.com.ar/p/batidora-kitchenaid/5be843f0-1111-4222-8333-aabbccddeefc',
    'https://hogarytecnologia.com.ar/p/abrelatas/5be843f0-1111-4222-8333-aabbccddeefb'
  )
    AND name ~* '^[0-9a-f]{8} [0-9a-f]{4} [0-9a-f]{4} [0-9a-f]{4} [0-9a-f]{12}$';

  IF untouched_count <> 4 THEN
    RAISE EXCEPTION 'expected four out-of-scope rows to remain unchanged, got %', untouched_count;
  END IF;
END;
$test$;
