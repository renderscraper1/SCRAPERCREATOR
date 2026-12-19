-- Correct the GTIN length validator to accept complete 12-, 13-, and 14-digit values.
ALTER TABLE public.global_products
  DROP CONSTRAINT IF EXISTS global_products_gtin_format_check;

ALTER TABLE public.global_products
  ADD CONSTRAINT global_products_gtin_format_check
  CHECK (gtin ~ '^([0-9]{12}|[0-9]{13}|[0-9]{14})$');

CREATE OR REPLACE FUNCTION public.is_valid_global_gtin(p_code text)
RETURNS boolean
LANGUAGE plpgsql
IMMUTABLE
PARALLEL SAFE
SET search_path = pg_catalog
AS $$
DECLARE
  v_len integer;
  v_sum integer := 0;
  v_i integer;
  v_weight integer;
BEGIN
  IF p_code IS NULL OR p_code !~ '^([0-9]{12}|[0-9]{13}|[0-9]{14})$' THEN
    RETURN false;
  END IF;

  v_len := char_length(p_code);
  FOR v_i IN 1..(v_len - 1) LOOP
    v_weight := CASE WHEN mod(v_len - v_i, 2) = 1 THEN 3 ELSE 1 END;
    v_sum := v_sum + substring(p_code FROM v_i FOR 1)::integer * v_weight;
  END LOOP;

  RETURN mod(10 - mod(v_sum, 10), 10) = right(p_code, 1)::integer;
END;
$$;

-- Re-run the same identity trigger across existing products with the corrected validator.
UPDATE public.product_extractions
SET ean_verified = ean_verified;

-- Remove provisional groups that became fully confirmed by a valid GTIN during backfill.
DELETE FROM public.product_identity_candidates c
WHERE NOT EXISTS (
  SELECT 1
  FROM public.product_extractions p
  WHERE p.identity_candidate_id = c.id
);
