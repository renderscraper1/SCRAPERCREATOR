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
