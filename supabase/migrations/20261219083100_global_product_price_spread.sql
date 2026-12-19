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
  max(last_fetched_at) AS last_updated_at,
  (max(price) - min(price)) AS price_spread_amount,
  round(((max(price) - min(price)) / nullif(min(price), 0)) * 100, 2) AS price_spread_percent
FROM public.global_product_offers
WHERE price IS NOT NULL
  AND price > 0
  AND currency IS NOT NULL
GROUP BY global_product_id, gtin, currency;

COMMENT ON VIEW public.global_product_price_summary IS
  'Price ranges and spread per confirmed GTIN and currency; never combines different currencies.';
