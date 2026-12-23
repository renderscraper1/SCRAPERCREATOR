SET statement_timeout = '60s';

DO $index_check$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_index
    WHERE indexrelid = to_regclass('public.product_extractions_gtin_attribute_evidence_idx')
      AND indisvalid
  ) THEN
    RAISE EXCEPTION 'verified global-product evidence index is missing or invalid';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM pg_index
    WHERE indexrelid = to_regclass('public.product_extractions_url_key')
      AND indisvalid
  ) THEN
    RAISE EXCEPTION 'product URL unique lookup index is missing or invalid';
  END IF;
END;
$index_check$;

DO $equivalence$
DECLARE
  v_url text;
  v_target_url text;
  v_effective_brand text;
  v_brand_source text;
  v_effective_category text;
  v_category_source text;
  v_corroborated_url text;
  v_hint_url text;
  v_conflict_url text;
BEGIN
  SELECT 'https://scale-store-001.example/products/' || gp.gtin
  INTO v_target_url
  FROM public.global_products gp
  WHERE gp.name = 'enrichment-benchmark-0001';

  IF v_target_url IS NULL THEN
    RAISE EXCEPTION 'scale fixture target product was not seeded';
  END IF;

  FOR v_url IN
    SELECT urls.url
    FROM (
      SELECT v_target_url AS url
      UNION
      SELECT 'https://scale-store-003.example/products/' || gp.gtin
      FROM public.global_products gp
      WHERE gp.name='enrichment-benchmark-0002'
      UNION
      SELECT 'https://scale-store-002.example/products/' || gp.gtin
      FROM public.global_products gp
      WHERE gp.name='enrichment-benchmark-0003'
      UNION
      SELECT 'https://scale-store-001.example/products/' || gp.gtin
      FROM public.global_products gp
      WHERE gp.name='enrichment-benchmark-0004'
      UNION
      SELECT pe.url
      FROM public.product_extractions pe
      WHERE pe.url IN (
        'https://legacy-shop.example/product/dove-400',
        'https://no-gtin.example/product/source-only'
      )
    ) urls
  LOOP
    IF EXISTS (
      SELECT
        e.ean, e.name, e.brand, e.category, e.subcategory,
        e.platform, e.evidence, e.ai_used, e.ai_model, e.ai_input_tokens, e.ai_output_tokens,
        e.effective_brand, e.effective_brand_source,
        e.effective_category, e.effective_category_source
      FROM public.product_extractions_enriched e
      WHERE e.url = v_url
      EXCEPT ALL
      SELECT
        targeted.ean, targeted.name, targeted.brand, targeted.category, targeted.subcategory,
        targeted.platform, targeted.evidence, targeted.ai_used, targeted.ai_model,
        targeted.ai_input_tokens, targeted.ai_output_tokens,
        targeted.effective_brand, targeted.effective_brand_source,
        targeted.effective_category, targeted.effective_category_source
      FROM public.get_product_enrichment_context(v_url) targeted
    ) OR EXISTS (
      SELECT
        targeted.ean, targeted.name, targeted.brand, targeted.category, targeted.subcategory,
        targeted.platform, targeted.evidence, targeted.ai_used, targeted.ai_model,
        targeted.ai_input_tokens, targeted.ai_output_tokens,
        targeted.effective_brand, targeted.effective_brand_source,
        targeted.effective_category, targeted.effective_category_source
      FROM public.get_product_enrichment_context(v_url) targeted
      EXCEPT ALL
      SELECT
        e.ean, e.name, e.brand, e.category, e.subcategory,
        e.platform, e.evidence, e.ai_used, e.ai_model, e.ai_input_tokens, e.ai_output_tokens,
        e.effective_brand, e.effective_brand_source,
        e.effective_category, e.effective_category_source
      FROM public.product_extractions_enriched e
      WHERE e.url = v_url
    ) THEN
      RAISE EXCEPTION 'targeted enrichment context differs from shared view for URL %', v_url;
    END IF;
  END LOOP;

  SELECT effective_brand, effective_brand_source, effective_category, effective_category_source
  INTO v_effective_brand, v_brand_source, v_effective_category, v_category_source
  FROM public.get_product_enrichment_context(v_target_url);

  IF v_effective_brand <> 'Brand 0001'
     OR v_brand_source <> 'gtin_multi_store_inference'
     OR v_effective_category <> 'Hogar'
     OR v_category_source <> 'gtin_multi_store_consensus' THEN
    RAISE EXCEPTION 'multi-store peer context was not preserved: brand=% source=% category=% source=%',
      v_effective_brand, v_brand_source, v_effective_category, v_category_source;
  END IF;

  SELECT 'https://scale-store-003.example/products/' || gp.gtin
  INTO v_corroborated_url
  FROM public.global_products gp
  WHERE gp.name='enrichment-benchmark-0002';

  SELECT effective_brand, effective_brand_source
  INTO v_effective_brand, v_brand_source
  FROM public.get_product_enrichment_context(v_corroborated_url);
  IF v_effective_brand IS DISTINCT FROM 'Acme'
     OR v_brand_source IS DISTINCT FROM 'gtin_name_corroborated_inference' THEN
    RAISE EXCEPTION 'name-corroborated brand inference changed: brand=% source=%',
      v_effective_brand, v_brand_source;
  END IF;

  SELECT 'https://scale-store-002.example/products/' || gp.gtin
  INTO v_hint_url
  FROM public.global_products gp
  WHERE gp.name='enrichment-benchmark-0003';

  SELECT effective_category, effective_category_source
  INTO v_effective_category, v_category_source
  FROM public.get_product_enrichment_context(v_hint_url);
  IF v_effective_category IS DISTINCT FROM 'Cafetería'
     OR v_category_source IS DISTINCT FROM 'gtin_single_store_hint' THEN
    RAISE EXCEPTION 'single-store category hint changed: category=% source=%',
      v_effective_category, v_category_source;
  END IF;

  SELECT 'https://scale-store-001.example/products/' || gp.gtin
  INTO v_conflict_url
  FROM public.global_products gp
  WHERE gp.name='enrichment-benchmark-0004';

  SELECT effective_brand, effective_brand_source,
         effective_category, effective_category_source
  INTO v_effective_brand, v_brand_source, v_effective_category, v_category_source
  FROM public.get_product_enrichment_context(v_conflict_url);
  IF v_effective_brand IS NOT NULL
     OR v_brand_source IS DISTINCT FROM 'unresolved'
     OR v_effective_category IS NOT NULL
     OR v_category_source IS DISTINCT FROM 'unresolved' THEN
    RAISE EXCEPTION 'multi-store conflicts must not be inferred: brand=% source=% category=% source=%',
      v_effective_brand, v_brand_source, v_effective_category, v_category_source;
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.get_product_enrichment_context(
      'https://no-such-product.example/missing'
    )
  ) THEN
    RAISE EXCEPTION 'missing URL must return no enrichment context rows';
  END IF;
END;
$equivalence$;

DO $benchmark$
DECLARE
  v_url text;
  v_payload jsonb;
  v_started timestamptz;
  v_old_total_ms numeric := 0;
  v_targeted_total_ms numeric := 0;
  v_old_avg_ms numeric;
  v_targeted_avg_ms numeric;
  v_iteration integer;
BEGIN
  SELECT 'https://scale-store-001.example/products/' || gp.gtin
  INTO v_url
  FROM public.global_products gp
  WHERE gp.name = 'enrichment-benchmark-0001';

  FOR v_iteration IN 1..4 LOOP
    v_started := clock_timestamp();
    SELECT to_jsonb(e)
    INTO v_payload
    FROM public.product_extractions_enriched e
    WHERE e.url = v_url
    LIMIT 1;
    v_old_total_ms := v_old_total_ms
      + extract(epoch FROM (clock_timestamp() - v_started)) * 1000;

    v_started := clock_timestamp();
    SELECT to_jsonb(e)
    INTO v_payload
    FROM public.get_product_enrichment_context(v_url) e;
    v_targeted_total_ms := v_targeted_total_ms
      + extract(epoch FROM (clock_timestamp() - v_started)) * 1000;
  END LOOP;

  v_old_avg_ms := v_old_total_ms / 4;
  v_targeted_avg_ms := v_targeted_total_ms / 4;

  RAISE NOTICE 'shared enriched view average: % ms', round(v_old_avg_ms, 3);
  RAISE NOTICE 'targeted enrichment RPC average: % ms', round(v_targeted_avg_ms, 3);

  IF v_targeted_avg_ms > 250 THEN
    RAISE EXCEPTION 'targeted enrichment lookup exceeded 250ms: % ms',
      round(v_targeted_avg_ms, 3);
  END IF;

  IF v_targeted_avg_ms >= v_old_avg_ms * 0.5 THEN
    RAISE EXCEPTION 'targeted enrichment lookup was not at least 2x faster: old=% ms new=% ms',
      round(v_old_avg_ms, 3), round(v_targeted_avg_ms, 3);
  END IF;
END;
$benchmark$;

DO $permissions$
BEGIN
  IF has_function_privilege('anon',
       'public.get_product_enrichment_context(text)', 'EXECUTE')
     OR has_function_privilege('authenticated',
       'public.get_product_enrichment_context(text)', 'EXECUTE') THEN
    RAISE EXCEPTION 'client roles must not execute targeted enrichment context';
  END IF;
  IF NOT has_function_privilege('service_role',
       'public.get_product_enrichment_context(text)', 'EXECUTE') THEN
    RAISE EXCEPTION 'service_role must execute targeted enrichment context';
  END IF;
END;
$permissions$;

SELECT 'targeted, source-equivalent product enrichment context regression passed' AS result;
