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
  max(price) - min(price) AS price_spread_amount,
  round((max(price) - min(price)) / NULLIF(min(price), 0::numeric) * 100::numeric, 2) AS price_spread_percent,
  max(price_observed_at) AS last_price_observed_at,
  count(*) FILTER (
    WHERE price_observation_status = 'observed'
      AND price_observed_at >= now() - interval '24 hours'
  )::integer AS recently_observed_offer_count
FROM public.global_product_offers
WHERE price IS NOT NULL
  AND price > 0
  AND currency IS NOT NULL
GROUP BY global_product_id, gtin, currency;
