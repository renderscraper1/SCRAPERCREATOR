-- Normalize case before transliterating Spanish accents, then rebuild provisional keys.
CREATE OR REPLACE FUNCTION public.normalize_product_identity(p_value text)
RETURNS text
LANGUAGE sql
IMMUTABLE
PARALLEL SAFE
SET search_path = pg_catalog, public
AS $$
  SELECT btrim(
    regexp_replace(
      regexp_replace(
        translate(lower(coalesce(p_value, '')), 'áéíóúüñ', 'aeiouun'),
        '[^a-z0-9]+', ' ', 'g'
      ),
      '[[:space:]]+', ' ', 'g'
    )
  );
$$;

UPDATE public.product_extractions
SET ean_verified = ean_verified;

DELETE FROM public.product_identity_candidates c
WHERE NOT EXISTS (
  SELECT 1
  FROM public.product_extractions p
  WHERE p.identity_candidate_id = c.id
);
