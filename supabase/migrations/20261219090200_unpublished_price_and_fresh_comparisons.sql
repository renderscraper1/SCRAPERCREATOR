
ALTER TABLE public.product_extractions
  DROP CONSTRAINT IF EXISTS product_extractions_price_observation_status_check;

ALTER TABLE public.product_extractions
  ADD CONSTRAINT product_extractions_price_observation_status_check
  CHECK (price_observation_status IN (
    'unknown','observed','missing','nonpositive','quote_required','out_of_stock','price_unpublished'
  ));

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
  ELSIF NEW.price_observation_status IN ('quote_required','out_of_stock','price_unpublished') THEN
    requested_status := NEW.price_observation_status;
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

CREATE OR REPLACE VIEW public.global_product_price_summary
WITH (security_invoker = true)
AS
SELECT global_product_id,gtin,currency,
  count(*)::integer AS offer_count,
  count(DISTINCT domain)::integer AS store_count,
  min(price) AS min_price,max(price) AS max_price,avg(price) AS average_price,
  max(last_fetched_at) AS last_updated_at,
  max(price)-min(price) AS price_spread_amount,
  round((max(price)-min(price))/NULLIF(min(price),0::numeric)*100::numeric,2) AS price_spread_percent,
  max(price_observed_at) AS last_price_observed_at,
  count(*) FILTER (WHERE price_observed_at>=now()-interval '24 hours')::integer AS recently_observed_offer_count
FROM public.global_product_offers
WHERE price IS NOT NULL AND price>0 AND currency IS NOT NULL
  AND price_observation_status='observed'
  AND price_observed_at>=now()-interval '7 days'
GROUP BY global_product_id,gtin,currency;

CREATE OR REPLACE VIEW public.global_product_quality_flags
WITH (security_invoker = true)
AS
WITH flagged AS (
  SELECT pe.id AS product_extraction_id,pe.global_product_id,pe.identity_candidate_id,pe.identity_status,
    pe.url,pe.domain,pe.name,pe.brand,pe.ean,pe.ean_verified,pe.price,
    upper(NULLIF(btrim(pe.currency),'')) AS currency,pe.price_observed_at,
    pe.price_observation_status,pe.status AS extraction_status,pe.confidence,pe.last_error,pe.fetched_at,
    array_remove(ARRAY[
      CASE WHEN NULLIF(btrim(pe.name),'') IS NULL THEN 'missing_product_name' END,
      CASE WHEN NULLIF(btrim(pe.brand),'') IS NULL THEN 'missing_brand' END,
      CASE WHEN pe.price IS NULL AND pe.price_observation_status NOT IN ('quote_required','out_of_stock','price_unpublished') THEN 'missing_price' END,
      CASE WHEN pe.price IS NOT NULL AND pe.price<=0 THEN 'nonpositive_price' END,
      CASE WHEN pe.price_observation_status='quote_required' THEN 'price_requires_quote' END,
      CASE WHEN pe.price_observation_status='out_of_stock' THEN 'product_out_of_stock' END,
      CASE WHEN pe.price_observation_status='price_unpublished' THEN 'price_not_published' END,
      CASE WHEN NULLIF(btrim(pe.currency),'') IS NULL AND pe.price>0 THEN 'missing_currency' END,
      CASE WHEN pe.price IS NOT NULL AND pe.price>0 AND pe.price_observation_status IN ('missing','nonpositive') THEN 'price_not_confirmed_on_latest_fetch' END,
      CASE WHEN pe.price IS NOT NULL AND pe.price>0 AND pe.price_observed_at<now()-interval '24 hours' THEN 'price_observation_older_than_24h' END,
      CASE WHEN pe.status='partial' THEN 'partial_extraction' END,
      CASE WHEN pe.ean IS NOT NULL AND pe.ean_verified=false THEN 'unverified_gtin' END,
      CASE WHEN pe.confidence<0.65 THEN 'low_confidence' END,
      CASE WHEN pe.last_error IS NOT NULL THEN 'extraction_or_enrichment_error' END,
      CASE WHEN pe.fetched_at<now()-interval '7 days' THEN 'product_fetch_older_than_7d' END
    ],NULL)::text[] AS quality_flags
  FROM public.product_extractions pe
)
SELECT *,cardinality(quality_flags)::integer AS quality_issue_count,
  CASE WHEN 'nonpositive_price'=ANY(quality_flags) OR 'unverified_gtin'=ANY(quality_flags)
        OR 'extraction_or_enrichment_error'=ANY(quality_flags) THEN 'high'
       WHEN cardinality(quality_flags)>0 THEN 'review' ELSE 'ok' END AS quality_severity
FROM flagged WHERE cardinality(quality_flags)>0;
