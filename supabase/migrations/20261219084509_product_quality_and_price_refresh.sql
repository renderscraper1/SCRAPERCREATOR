-- Track the last verified positive price separately from the latest product-page fetch.
ALTER TABLE public.product_extractions
  ADD COLUMN IF NOT EXISTS price_observed_at timestamptz,
  ADD COLUMN IF NOT EXISTS price_observation_status text NOT NULL DEFAULT 'unknown';

UPDATE public.product_extractions
SET price_observation_status = CASE
      WHEN price > 0 THEN 'observed'
      WHEN price IS NOT NULL THEN 'nonpositive'
      ELSE 'missing'
    END,
    price_observed_at = CASE
      WHEN price > 0 THEN COALESCE(price_observed_at, fetched_at)
      ELSE NULL
    END
WHERE price_observation_status = 'unknown'
   OR (price > 0 AND price_observed_at IS NULL)
   OR (price <= 0 AND price_observed_at IS NOT NULL);

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid = 'public.product_extractions'::regclass
      AND conname = 'product_extractions_price_observation_status_check'
  ) THEN
    ALTER TABLE public.product_extractions
      ADD CONSTRAINT product_extractions_price_observation_status_check
      CHECK (price_observation_status IN ('unknown','observed','missing','nonpositive'));
  END IF;
END
$$;

CREATE OR REPLACE FUNCTION public.maintain_product_price_observation()
RETURNS trigger
LANGUAGE plpgsql
SET search_path TO 'public'
AS $function$
DECLARE
  requested_status text;
BEGIN
  IF NEW.price IS NOT NULL AND NEW.price > 0 THEN
    requested_status := 'observed';
  ELSIF NEW.price IS NOT NULL THEN
    requested_status := 'nonpositive';
  ELSE
    requested_status := 'missing';
  END IF;

  IF NEW.price IS NOT NULL AND NEW.price > 0 THEN
    NEW.price_observation_status := 'observed';
    NEW.price_observed_at := COALESCE(NEW.price_observed_at, NEW.fetched_at, now());
  ELSE
    NEW.price_observation_status := requested_status;
    -- Preserve a last known positive price; keep its original observation time.
    IF TG_OP = 'UPDATE' AND OLD.price IS NOT NULL AND OLD.price > 0 THEN
      NEW.price := OLD.price;
      NEW.currency := OLD.currency;
      NEW.price_observed_at := OLD.price_observed_at;
    ELSE
      NEW.price_observed_at := NULL;
    END IF;
  END IF;

  RETURN NEW;
END;
$function$;

DROP TRIGGER IF EXISTS product_extractions_price_observation_trigger
  ON public.product_extractions;

CREATE TRIGGER product_extractions_price_observation_trigger
BEFORE INSERT OR UPDATE OF price, currency, price_observed_at, price_observation_status
ON public.product_extractions
FOR EACH ROW
EXECUTE FUNCTION public.maintain_product_price_observation();

CREATE INDEX IF NOT EXISTS product_extractions_price_refresh_idx
  ON public.product_extractions (fetched_at, url)
  WHERE status IN ('complete','partial');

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
  upper(NULLIF(btrim(pe.currency), '')) AS currency,
  pe.status AS extraction_status,
  pe.confidence,
  pe.fetched_at AS last_fetched_at,
  gp.gtin14_key,
  pe.ean AS source_ean,
  pe.price_observed_at,
  pe.price_observation_status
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
  max(last_fetched_at) AS last_updated_at,
  max(price) - min(price) AS price_spread_amount,
  round((max(price) - min(price)) / NULLIF(min(price), 0::numeric) * 100::numeric, 2) AS price_spread_percent,
  max(price_observed_at) AS last_price_observed_at,
  count(*) FILTER (WHERE price_observation_status = 'observed')::integer AS recently_observed_offer_count
FROM public.global_product_offers
WHERE price IS NOT NULL
  AND price > 0
  AND currency IS NOT NULL
GROUP BY global_product_id, gtin, currency;

CREATE OR REPLACE VIEW public.global_product_quality_flags
WITH (security_invoker = true)
AS
WITH flagged AS (
  SELECT
    pe.id AS product_extraction_id,
    pe.global_product_id,
    pe.identity_candidate_id,
    pe.identity_status,
    pe.url,
    pe.domain,
    pe.name,
    pe.brand,
    pe.ean,
    pe.ean_verified,
    pe.price,
    upper(NULLIF(btrim(pe.currency), '')) AS currency,
    pe.price_observed_at,
    pe.price_observation_status,
    pe.status AS extraction_status,
    pe.confidence,
    pe.last_error,
    pe.fetched_at,
    array_remove(ARRAY[
      CASE WHEN NULLIF(btrim(pe.name), '') IS NULL THEN 'missing_product_name' END,
      CASE WHEN NULLIF(btrim(pe.brand), '') IS NULL THEN 'missing_brand' END,
      CASE WHEN pe.price IS NULL THEN 'missing_price' END,
      CASE WHEN pe.price IS NOT NULL AND pe.price <= 0 THEN 'nonpositive_price' END,
      CASE WHEN NULLIF(btrim(pe.currency), '') IS NULL THEN 'missing_currency' END,
      CASE WHEN pe.price IS NOT NULL AND pe.price > 0
                 AND pe.price_observation_status IN ('missing','nonpositive')
           THEN 'price_not_confirmed_on_latest_fetch' END,
      CASE WHEN pe.price IS NOT NULL AND pe.price > 0
                 AND pe.price_observed_at < now() - interval '24 hours'
           THEN 'price_observation_older_than_24h' END,
      CASE WHEN pe.status = 'partial' THEN 'partial_extraction' END,
      CASE WHEN pe.ean IS NOT NULL AND pe.ean_verified = false THEN 'unverified_gtin' END,
      CASE WHEN pe.confidence < 0.65 THEN 'low_confidence' END,
      CASE WHEN pe.last_error IS NOT NULL THEN 'extraction_or_enrichment_error' END,
      CASE WHEN pe.fetched_at < now() - interval '7 days' THEN 'product_fetch_older_than_7d' END
    ], NULL)::text[] AS quality_flags
  FROM public.product_extractions pe
)
SELECT
  *,
  cardinality(quality_flags)::integer AS quality_issue_count,
  CASE
    WHEN 'nonpositive_price' = ANY(quality_flags)
      OR 'unverified_gtin' = ANY(quality_flags)
      OR 'extraction_or_enrichment_error' = ANY(quality_flags)
      THEN 'high'
    WHEN cardinality(quality_flags) > 0 THEN 'review'
    ELSE 'ok'
  END AS quality_severity
FROM flagged
WHERE cardinality(quality_flags) > 0;

CREATE OR REPLACE VIEW public.global_product_price_anomalies
WITH (security_invoker = true)
AS
SELECT
  global_product_id,
  gtin,
  currency,
  offer_count,
  store_count,
  min_price,
  max_price,
  average_price,
  price_spread_amount,
  price_spread_percent,
  last_updated_at,
  last_price_observed_at,
  recently_observed_offer_count
FROM public.global_product_price_summary
WHERE store_count >= 2
  AND offer_count >= 2
  AND price_spread_percent >= 50;

CREATE OR REPLACE FUNCTION public.refresh_stale_product_offers(
  p_limit integer DEFAULT 50,
  p_backlog_limit integer DEFAULT 5000,
  p_stale_after interval DEFAULT interval '24 hours'
)
RETURNS integer
LANGUAGE plpgsql
SET search_path TO 'public'
AS $function$
DECLARE
  v_backlog integer;
  v_requeued integer;
BEGIN
  SELECT count(*)::integer
  INTO v_backlog
  FROM public.product_extraction_queue
  WHERE status IN ('pending','processing');

  IF v_backlog >= GREATEST(1, LEAST(COALESCE(p_backlog_limit, 5000), 10000)) THEN
    RETURN 0;
  END IF;

  WITH picked AS (
    SELECT q.id
    FROM public.product_extraction_queue q
    JOIN public.product_extractions pe
      ON pe.url = q.url
    WHERE q.status = 'completed'
      AND pe.status IN ('complete','partial')
      AND pe.fetched_at <= now() - GREATEST(
        COALESCE(p_stale_after, interval '24 hours'),
        interval '1 hour'
      )
    ORDER BY
      CASE WHEN pe.price IS NULL OR pe.price <= 0 THEN 0 ELSE 1 END,
      pe.fetched_at ASC
    FOR UPDATE OF q SKIP LOCKED
    LIMIT GREATEST(1, LEAST(COALESCE(p_limit, 50), 200))
  )
  UPDATE public.product_extraction_queue q
  SET status = 'pending',
      attempts = 0,
      locked_at = NULL,
      next_attempt_at = now(),
      last_error = 'scheduled_price_refresh',
      updated_at = now()
  FROM picked
  WHERE q.id = picked.id;

  GET DIAGNOSTICS v_requeued = ROW_COUNT;
  RETURN v_requeued;
END;
$function$;

REVOKE ALL ON FUNCTION public.maintain_product_price_observation() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.refresh_stale_product_offers(integer, integer, interval)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.refresh_stale_product_offers(integer, integer, interval)
  TO service_role, postgres;

REVOKE ALL ON public.global_product_quality_flags FROM PUBLIC, anon, authenticated;
REVOKE ALL ON public.global_product_price_anomalies FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.global_product_quality_flags TO service_role;
GRANT SELECT ON public.global_product_price_anomalies TO service_role;

REVOKE ALL ON public.global_product_offers FROM PUBLIC, anon, authenticated;
REVOKE ALL ON public.global_product_price_summary FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.global_product_offers TO service_role;
GRANT SELECT ON public.global_product_price_summary TO service_role;

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM cron.job WHERE jobname = 'product-price-refresh-worker'
  ) THEN
    PERFORM cron.schedule(
      'product-price-refresh-worker',
      '*/15 * * * *',
      $job$SELECT public.refresh_stale_product_offers(50, 5000, interval '24 hours');$job$
    );
  END IF;
END
$$;
