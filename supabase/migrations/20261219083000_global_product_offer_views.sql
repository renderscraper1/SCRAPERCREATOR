-- Read-only service-role views for global product offers, price comparison, and identity QA.
-- Each source-store listing remains an independent offer; prices are grouped by currency.

CREATE OR REPLACE VIEW public.global_product_offers
WITH (security_invoker = true)
AS
SELECT
  gp.id AS global_product_id,
  gp.gtin,
  pe.id AS product_extraction_id,
  pe.domain,
  pe.url,
  pe.name AS store_product_name,
  pe.brand AS store_brand,
  pe.price,
  upper(nullif(btrim(pe.currency), '')) AS currency,
  pe.status AS extraction_status,
  pe.confidence,
  pe.fetched_at AS last_fetched_at
FROM public.global_products gp
JOIN public.product_extractions pe
  ON pe.global_product_id = gp.id;

CREATE OR REPLACE VIEW public.global_product_price_summary
WITH (security_invoker = true)
AS
SELECT
  global_product_id,
  gtin,
  currency,
  count(*)::integer AS offer_count,
  count(DISTINCT domain)::integer AS store_count,
  min(price) AS min_price,
  max(price) AS max_price,
  avg(price) AS average_price,
  max(last_fetched_at) AS last_updated_at
FROM public.global_product_offers
WHERE price IS NOT NULL
  AND price > 0
  AND currency IS NOT NULL
GROUP BY global_product_id, gtin, currency;

CREATE OR REPLACE VIEW public.global_product_identity_audit
WITH (security_invoker = true)
AS
SELECT
  gp.id AS global_product_id,
  gp.gtin,
  count(pe.id)::integer AS source_record_count,
  count(DISTINCT pe.domain)::integer AS store_count,
  count(DISTINCT public.normalize_product_identity(pe.brand))
    FILTER (WHERE nullif(btrim(pe.brand), '') IS NOT NULL)::integer AS distinct_brand_count,
  count(DISTINCT public.normalize_product_identity(pe.name))
    FILTER (WHERE nullif(btrim(pe.name), '') IS NOT NULL)::integer AS distinct_name_count,
  array_agg(DISTINCT pe.domain ORDER BY pe.domain) AS domains,
  array_agg(DISTINCT pe.brand) FILTER (WHERE nullif(btrim(pe.brand), '') IS NOT NULL) AS observed_brands,
  array_agg(DISTINCT pe.name) FILTER (WHERE nullif(btrim(pe.name), '') IS NOT NULL) AS observed_names
FROM public.global_products gp
JOIN public.product_extractions pe
  ON pe.global_product_id = gp.id
GROUP BY gp.id, gp.gtin
HAVING count(DISTINCT public.normalize_product_identity(pe.brand))
         FILTER (WHERE nullif(btrim(pe.brand), '') IS NOT NULL) > 1
    OR count(DISTINCT public.normalize_product_identity(pe.name))
         FILTER (WHERE nullif(btrim(pe.name), '') IS NOT NULL) > 2;

REVOKE ALL ON TABLE public.global_product_offers FROM PUBLIC, anon, authenticated;
REVOKE ALL ON TABLE public.global_product_price_summary FROM PUBLIC, anon, authenticated;
REVOKE ALL ON TABLE public.global_product_identity_audit FROM PUBLIC, anon, authenticated;

GRANT SELECT ON TABLE public.global_product_offers TO service_role;
GRANT SELECT ON TABLE public.global_product_price_summary TO service_role;
GRANT SELECT ON TABLE public.global_product_identity_audit TO service_role;

COMMENT ON VIEW public.global_product_offers IS
  'One row per store listing linked to a confirmed GTIN identity. Preserve per-store URLs and prices.';
COMMENT ON VIEW public.global_product_price_summary IS
  'Cross-store price range per confirmed GTIN and currency. Never combines different currencies.';
COMMENT ON VIEW public.global_product_identity_audit IS
  'Review queue for confirmed GTIN groups whose source listings disagree on brand or product names.';
