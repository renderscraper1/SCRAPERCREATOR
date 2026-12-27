-- Enforce independent, evidence-backed reference annotations and adjudication.
-- The extractor's outputs are intentionally absent from every annotation RPC input.
-- AI-input=no site content may be annotated by a human, never submitted to a model.
-- AI-train=no and holdout annotations are permanently marked evaluation-only.

ALTER TABLE private.product_reference_field_annotations
  ADD COLUMN IF NOT EXISTS annotator_type text NOT NULL DEFAULT 'human',
  ADD COLUMN IF NOT EXISTS annotator_version text,
  ADD COLUMN IF NOT EXISTS evaluation_only boolean NOT NULL DEFAULT false;

ALTER TABLE private.product_reference_field_labels
  ADD COLUMN IF NOT EXISTS evaluation_only boolean NOT NULL DEFAULT false;

DO $constraints$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid='private.product_reference_field_annotations'::regclass
      AND conname='product_reference_field_annotations_annotator_type_check'
  ) THEN
    ALTER TABLE private.product_reference_field_annotations
      ADD CONSTRAINT product_reference_field_annotations_annotator_type_check
      CHECK (annotator_type IN ('human','model','deterministic'));
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid='private.product_reference_field_annotations'::regclass
      AND conname='product_reference_field_annotations_annotator_version_check'
  ) THEN
    ALTER TABLE private.product_reference_field_annotations
      ADD CONSTRAINT product_reference_field_annotations_annotator_version_check
      CHECK (annotator_version IS NULL OR length(btrim(annotator_version)) BETWEEN 1 AND 128);
  END IF;
END;
$constraints$;

CREATE OR REPLACE FUNCTION public.record_product_reference_field_annotation(
  p_page_id uuid,
  p_field_name text,
  p_annotator_id text,
  p_annotation_round smallint,
  p_availability_status text,
  p_observed_value jsonb,
  p_normalized_value jsonb,
  p_source_scope text,
  p_source_url text,
  p_evidence_excerpt text,
  p_evidence_locator text,
  p_evidence_page_sha256 text,
  p_annotator_type text,
  p_annotator_version text DEFAULT NULL
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = 'pg_catalog', 'private'
SET lock_timeout = '1500ms'
SET statement_timeout = '5s'
AS $function$
DECLARE
  v_page record;
  v_ai_train_no boolean;
  v_ai_input_no boolean;
  v_reference_only boolean;
  v_evaluation_only boolean;
  v_annotation_id uuid;
BEGIN
  IF p_page_id IS NULL
     OR p_field_name IS NULL
     OR p_annotator_id IS NULL
     OR length(btrim(p_annotator_id)) NOT BETWEEN 1 AND 128
     OR p_annotation_round IS NULL
     OR p_annotation_round NOT BETWEEN 1 AND 5
     OR p_annotator_type NOT IN ('human','model','deterministic')
     OR (p_annotator_version IS NOT NULL
         AND length(btrim(p_annotator_version)) NOT BETWEEN 1 AND 128) THEN
    RAISE EXCEPTION 'benchmark_annotation_identity_invalid';
  END IF;

  IF p_availability_status IS NULL
     OR p_availability_status NOT IN (
       'present','absent_not_published','not_applicable','indeterminate'
     ) THEN
    RAISE EXCEPTION 'benchmark_annotation_availability_invalid';
  END IF;
  IF (p_availability_status = 'present' AND p_observed_value IS NULL)
     OR (p_availability_status <> 'present' AND p_observed_value IS NOT NULL) THEN
    RAISE EXCEPTION 'benchmark_annotation_value_status_mismatch';
  END IF;
  IF p_source_url IS NULL OR p_source_url !~ '^https?://[^[:space:]]+$'
     OR p_evidence_excerpt IS NULL
     OR length(btrim(p_evidence_excerpt)) NOT BETWEEN 1 AND 1200
     OR p_evidence_locator IS NULL
     OR length(btrim(p_evidence_locator)) NOT BETWEEN 1 AND 512
     OR (p_evidence_page_sha256 IS NOT NULL
         AND p_evidence_page_sha256 !~ '^[0-9a-f]{64}$') THEN
    RAISE EXCEPTION 'benchmark_annotation_evidence_invalid';
  END IF;

  SELECT
    p.page_id,
    p.partition_name,
    p.capture_status,
    p.robots_status,
    p.reference_url,
    p.final_url,
    p.page_sha256,
    p.variant_review_status,
    p.capture_metadata,
    m.status AS manifest_status
  INTO v_page
  FROM private.product_reference_benchmark_pages p
  JOIN private.product_reference_benchmark_manifests m
    ON m.manifest_id=p.manifest_id
  WHERE p.page_id=p_page_id
  FOR SHARE OF p, m;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'benchmark_annotation_page_not_found';
  END IF;
  IF v_page.manifest_status='frozen' OR v_page.manifest_status='retired' THEN
    RAISE EXCEPTION 'benchmark_annotation_manifest_closed';
  END IF;
  IF v_page.capture_status <> 'captured'
     OR v_page.robots_status <> 'allowed'
     OR v_page.page_sha256 IS NULL THEN
    RAISE EXCEPTION 'benchmark_annotation_requires_captured_robots_allowed_page';
  END IF;
  IF v_page.variant_review_status NOT IN ('confirmed','same_family_variant','not_applicable') THEN
    RAISE EXCEPTION 'benchmark_annotation_requires_family_variant_review';
  END IF;
  IF v_page.capture_metadata #>> '{product_page_url_review,classification}'
       IS DISTINCT FROM 'confirmed_product_detail'
     OR v_page.capture_metadata #>> '{url_type_review,classification}'
       IS DISTINCT FROM 'confirmed_product_detail' THEN
    RAISE EXCEPTION 'benchmark_annotation_requires_confirmed_product_detail';
  END IF;

  v_ai_train_no :=
    coalesce(v_page.capture_metadata #>> '{benchmark_capture,ai_train_no}','false')='true'
    OR EXISTS (
      SELECT 1
      FROM jsonb_array_elements_text(
        coalesce(v_page.capture_metadata #> '{benchmark_capture,content_signals_observed}','[]'::jsonb)
      ) AS signal(value)
      WHERE lower(signal.value)='ai-train=no'
    );
  v_ai_input_no :=
    coalesce(v_page.capture_metadata #>> '{benchmark_capture,ai_input_no}','false')='true'
    OR EXISTS (
      SELECT 1
      FROM jsonb_array_elements_text(
        coalesce(v_page.capture_metadata #> '{benchmark_capture,content_signals_observed}','[]'::jsonb)
      ) AS signal(value)
      WHERE lower(signal.value)='ai-input=no'
    );
  v_reference_only :=
    coalesce(v_page.capture_metadata #>> '{benchmark_capture,reference_only_signal}','false')='true'
    OR EXISTS (
      SELECT 1
      FROM jsonb_array_elements_text(
        coalesce(v_page.capture_metadata #> '{benchmark_capture,content_signals_observed}','[]'::jsonb)
      ) AS signal(value)
      WHERE lower(signal.value)='use=reference'
    );
  v_evaluation_only := v_page.partition_name='holdout'
    OR v_ai_train_no OR v_ai_input_no OR v_reference_only
    OR coalesce(v_page.capture_metadata #>> '{benchmark_capture,evaluation_only}','false')='true';

  IF v_page.partition_name='holdout' AND p_annotator_type <> 'human' THEN
    RAISE EXCEPTION 'benchmark_holdout_requires_human_annotator';
  END IF;

  IF p_annotator_type='model'
     AND v_ai_input_no
     AND p_source_scope IN ('primary_product_page','retailer_category_page') THEN
    RAISE EXCEPTION 'benchmark_annotation_ai_input_prohibited';
  END IF;

  IF p_field_name NOT IN (
    'name','brand','category','subcategory','price','currency','image',
    'ean_visible_on_page','product_gtin_identity'
  ) THEN
    RAISE EXCEPTION 'benchmark_annotation_field_invalid';
  END IF;

  IF p_source_scope='primary_product_page' THEN
    IF p_source_url NOT IN (v_page.reference_url, v_page.final_url)
       OR p_evidence_page_sha256 IS DISTINCT FROM v_page.page_sha256 THEN
      RAISE EXCEPTION 'benchmark_annotation_primary_page_evidence_mismatch';
    END IF;
  ELSIF p_source_scope='retailer_category_page' THEN
    IF p_field_name NOT IN ('category','subcategory')
       OR p_evidence_page_sha256 IS NULL THEN
      RAISE EXCEPTION 'benchmark_annotation_category_source_invalid';
    END IF;
  ELSIF p_source_scope IN (
    'manufacturer_reference','authoritative_registry','ean_reference_corpus'
  ) THEN
    IF p_field_name <> 'product_gtin_identity' THEN
      RAISE EXCEPTION 'benchmark_annotation_identity_scope_invalid';
    END IF;
  ELSIF p_source_scope='other_authoritative_source' THEN
    IF p_field_name IN ('ean_visible_on_page','product_gtin_identity') THEN
      RAISE EXCEPTION 'benchmark_annotation_authoritative_scope_invalid';
    END IF;
  ELSE
    RAISE EXCEPTION 'benchmark_annotation_source_scope_invalid';
  END IF;

  IF p_field_name IN ('name','brand','price','currency','image','ean_visible_on_page')
     AND p_source_scope <> 'primary_product_page' THEN
    RAISE EXCEPTION 'benchmark_annotation_field_requires_product_page';
  END IF;
  IF p_field_name IN ('category','subcategory')
     AND p_source_scope NOT IN ('primary_product_page','retailer_category_page') THEN
    RAISE EXCEPTION 'benchmark_annotation_taxonomy_source_invalid';
  END IF;
  IF p_field_name='ean_visible_on_page'
     AND p_availability_status='present'
     AND jsonb_typeof(p_observed_value) <> 'boolean' THEN
    RAISE EXCEPTION 'benchmark_annotation_visible_ean_must_be_boolean';
  END IF;
  IF p_field_name='product_gtin_identity'
     AND p_availability_status='present'
     AND (
       jsonb_typeof(p_observed_value) <> 'string'
       OR (p_observed_value #>> '{}') !~ '^([0-9]{8}|[0-9]{12}|[0-9]{13}|[0-9]{14})$'
     ) THEN
    RAISE EXCEPTION 'benchmark_annotation_gtin_invalid';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM private.product_reference_field_labels l
    WHERE l.page_id=p_page_id AND l.field_name=p_field_name
  ) THEN
    RAISE EXCEPTION 'benchmark_annotation_field_already_finalized';
  END IF;

  INSERT INTO private.product_reference_field_annotations (
    page_id,field_name,annotator_id,annotation_round,availability_status,
    observed_value,normalized_value,source_scope,source_url,evidence_excerpt,
    evidence_locator,evidence_page_sha256,annotator_type,annotator_version,
    evaluation_only,reviewed_at
  ) VALUES (
    p_page_id,p_field_name,btrim(p_annotator_id),p_annotation_round,p_availability_status,
    p_observed_value,p_normalized_value,p_source_scope,p_source_url,btrim(p_evidence_excerpt),
    btrim(p_evidence_locator),p_evidence_page_sha256,p_annotator_type,p_annotator_version,
    v_evaluation_only,clock_timestamp()
  )
  RETURNING annotation_id INTO v_annotation_id;

  RETURN v_annotation_id;
END;
$function$;

CREATE OR REPLACE FUNCTION public.finalize_product_reference_field_label(
  p_page_id uuid,
  p_field_name text,
  p_annotation_round smallint DEFAULT 1,
  p_adjudicator_id text DEFAULT NULL,
  p_selected_annotation_id uuid DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = 'pg_catalog', 'private'
SET lock_timeout = '1500ms'
SET statement_timeout = '5s'
AS $function$
DECLARE
  v_page record;
  v_first private.product_reference_field_annotations%ROWTYPE;
  v_chosen private.product_reference_field_annotations%ROWTYPE;
  v_annotation_count integer;
  v_distinct_annotators integer;
  v_human_annotators integer;
  v_values_agree boolean;
  v_status text;
  v_final_count integer;
  v_label_evaluation_only boolean;
BEGIN
  IF p_page_id IS NULL
     OR p_field_name IS NULL
     OR p_annotation_round IS NULL
     OR p_annotation_round NOT BETWEEN 1 AND 5 THEN
    RAISE EXCEPTION 'benchmark_finalization_identity_invalid';
  END IF;

  SELECT p.page_id,p.partition_name,m.status AS manifest_status
  INTO v_page
  FROM private.product_reference_benchmark_pages p
  JOIN private.product_reference_benchmark_manifests m
    ON m.manifest_id=p.manifest_id
  WHERE p.page_id=p_page_id
  FOR UPDATE OF p FOR SHARE OF m;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'benchmark_finalization_page_not_found';
  END IF;
  IF v_page.manifest_status='frozen' OR v_page.manifest_status='retired' THEN
    RAISE EXCEPTION 'benchmark_finalization_manifest_closed';
  END IF;
  IF EXISTS (
    SELECT 1 FROM private.product_reference_field_labels l
    WHERE l.page_id=p_page_id AND l.field_name=p_field_name
  ) THEN
    RAISE EXCEPTION 'benchmark_field_label_already_finalized';
  END IF;

  SELECT a.*
  INTO v_first
  FROM private.product_reference_field_annotations a
  WHERE a.page_id=p_page_id
    AND a.field_name=p_field_name
    AND a.annotation_round=p_annotation_round
  ORDER BY a.created_at,a.annotation_id
  LIMIT 1;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'benchmark_finalization_annotations_missing';
  END IF;

  SELECT
    count(*)::integer,
    count(DISTINCT a.annotator_id)::integer,
    count(DISTINCT a.annotator_id) FILTER (WHERE a.annotator_type='human')::integer,
    bool_and(
      a.availability_status=v_first.availability_status
      AND a.observed_value IS NOT DISTINCT FROM v_first.observed_value
      AND a.normalized_value IS NOT DISTINCT FROM v_first.normalized_value
    )
  INTO v_annotation_count,v_distinct_annotators,v_human_annotators,v_values_agree
  FROM private.product_reference_field_annotations a
  WHERE a.page_id=p_page_id
    AND a.field_name=p_field_name
    AND a.annotation_round=p_annotation_round;

  IF v_page.partition_name='holdout' AND v_human_annotators < 2 THEN
    RAISE EXCEPTION 'benchmark_holdout_requires_two_human_annotators';
  END IF;

  IF v_values_agree THEN
    IF p_adjudicator_id IS NOT NULL OR p_selected_annotation_id IS NOT NULL THEN
      RAISE EXCEPTION 'benchmark_adjudicator_not_needed_for_agreement';
    END IF;
    v_chosen := v_first;
    v_status := CASE WHEN v_distinct_annotators >= 2 THEN 'dual_agreement' ELSE 'single_review' END;
    v_final_count := v_annotation_count;
  ELSE
    IF p_adjudicator_id IS NULL OR length(btrim(p_adjudicator_id)) NOT BETWEEN 1 AND 128
       OR p_selected_annotation_id IS NULL THEN
      RAISE EXCEPTION 'benchmark_annotation_conflict_requires_adjudicator';
    END IF;
    IF EXISTS (
      SELECT 1 FROM private.product_reference_field_annotations a
      WHERE a.page_id=p_page_id
        AND a.field_name=p_field_name
        AND a.annotation_round=p_annotation_round
        AND a.annotator_id=btrim(p_adjudicator_id)
    ) THEN
      RAISE EXCEPTION 'benchmark_adjudicator_must_be_independent';
    END IF;

    SELECT a.*
    INTO v_chosen
    FROM private.product_reference_field_annotations a
    WHERE a.annotation_id=p_selected_annotation_id
      AND a.page_id=p_page_id
      AND a.field_name=p_field_name
      AND a.annotation_round>p_annotation_round
      AND a.annotator_id=btrim(p_adjudicator_id)
      AND a.annotator_type='human'
    FOR KEY SHARE;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'benchmark_adjudicator_annotation_missing';
    END IF;
    v_status := 'adjudicated';
    v_final_count := v_annotation_count + 1;
  END IF;

  v_label_evaluation_only := v_chosen.evaluation_only
    OR v_page.partition_name='holdout';

  INSERT INTO private.product_reference_field_labels (
    page_id,field_name,availability_status,reference_value,normalized_value,
    source_scope,source_url,evidence_excerpt,evidence_locator,evidence_page_sha256,
    annotation_count,adjudication_status,adjudicator_id,adjudicated_at,evaluation_only
  ) VALUES (
    p_page_id,p_field_name,v_chosen.availability_status,v_chosen.observed_value,
    v_chosen.normalized_value,v_chosen.source_scope,v_chosen.source_url,
    v_chosen.evidence_excerpt,v_chosen.evidence_locator,v_chosen.evidence_page_sha256,
    v_final_count,v_status,
    CASE WHEN v_status='adjudicated' THEN btrim(p_adjudicator_id) ELSE NULL END,
    clock_timestamp(),v_label_evaluation_only
  );

  RETURN jsonb_build_object(
    'page_id',p_page_id,
    'field_name',p_field_name,
    'adjudication_status',v_status,
    'annotation_count',v_final_count,
    'evaluation_only',v_label_evaluation_only
  );
END;
$function$;

CREATE OR REPLACE FUNCTION public.freeze_product_reference_benchmark_manifest(
  p_manifest_id uuid,
  p_frozen_by text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = 'pg_catalog', 'private'
SET lock_timeout = '1500ms'
SET statement_timeout = '5s'
AS $function$
DECLARE
  v_manifest private.product_reference_benchmark_manifests%ROWTYPE;
  v_page_count integer;
  v_domain_count integer;
  v_missing_capture integer;
  v_missing_variant_review integer;
  v_missing_route_review integer;
  v_missing_labels integer;
  v_holdout_single_review integer;
  v_cross_split_gtin integer;
  v_cross_split_family integer;
  v_cross_split_family_variant integer;
  v_restricted_unmarked integer;
  v_label_count integer;
BEGIN
  IF p_manifest_id IS NULL
     OR p_frozen_by IS NULL
     OR length(btrim(p_frozen_by)) NOT BETWEEN 1 AND 128 THEN
    RAISE EXCEPTION 'benchmark_freeze_identity_invalid';
  END IF;

  SELECT * INTO v_manifest
  FROM private.product_reference_benchmark_manifests
  WHERE manifest_id=p_manifest_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'benchmark_freeze_manifest_not_found';
  END IF;
  IF v_manifest.status NOT IN ('candidate','annotating') THEN
    RAISE EXCEPTION 'benchmark_freeze_manifest_not_freezable';
  END IF;

  SELECT count(*)::integer,count(DISTINCT root_domain)::integer
  INTO v_page_count,v_domain_count
  FROM private.product_reference_benchmark_pages
  WHERE manifest_id=p_manifest_id;

  IF v_page_count=0
     OR v_page_count<>v_manifest.expected_page_count
     OR v_domain_count<>v_manifest.expected_domain_count THEN
    RAISE EXCEPTION 'benchmark_freeze_manifest_size_mismatch';
  END IF;

  SELECT count(*)::integer INTO v_missing_capture
  FROM private.product_reference_benchmark_pages p
  WHERE p.manifest_id=p_manifest_id
    AND (
      p.capture_status<>'captured'
      OR p.robots_status<>'allowed'
      OR p.page_sha256 IS NULL
    );
  IF v_missing_capture>0 THEN
    RAISE EXCEPTION 'benchmark_freeze_pages_not_captured';
  END IF;

  SELECT count(*)::integer INTO v_missing_variant_review
  FROM private.product_reference_benchmark_pages p
  WHERE p.manifest_id=p_manifest_id
    AND p.variant_review_status NOT IN ('confirmed','same_family_variant','not_applicable');
  IF v_missing_variant_review>0 THEN
    RAISE EXCEPTION 'benchmark_freeze_variant_review_incomplete';
  END IF;

  SELECT count(*)::integer INTO v_missing_route_review
  FROM private.product_reference_benchmark_pages p
  WHERE p.manifest_id=p_manifest_id
    AND (
      p.capture_metadata #>> '{product_page_url_review,classification}'
        IS DISTINCT FROM 'confirmed_product_detail'
      OR p.capture_metadata #>> '{url_type_review,classification}'
        IS DISTINCT FROM 'confirmed_product_detail'
    );
  IF v_missing_route_review>0 THEN
    RAISE EXCEPTION 'benchmark_freeze_product_route_review_incomplete';
  END IF;

  WITH required_fields(field_name) AS (
    VALUES
      ('name'),('brand'),('category'),('subcategory'),('price'),
      ('currency'),('image'),('ean_visible_on_page'),('product_gtin_identity')
  )
  SELECT count(*)::integer INTO v_missing_labels
  FROM private.product_reference_benchmark_pages p
  CROSS JOIN required_fields f
  LEFT JOIN private.product_reference_field_labels l
    ON l.page_id=p.page_id AND l.field_name=f.field_name
  WHERE p.manifest_id=p_manifest_id
    AND l.page_id IS NULL;
  IF v_missing_labels>0 THEN
    RAISE EXCEPTION 'benchmark_freeze_field_labels_incomplete';
  END IF;

  SELECT count(*)::integer INTO v_holdout_single_review
  FROM private.product_reference_benchmark_pages p
  JOIN private.product_reference_field_labels l ON l.page_id=p.page_id
  LEFT JOIN LATERAL (
    SELECT count(DISTINCT a.annotator_id)::integer AS reviewer_count
    FROM private.product_reference_field_annotations a
    WHERE a.page_id=l.page_id
      AND a.field_name=l.field_name
      AND a.annotator_type='human'
  ) reviewers ON true
  WHERE p.manifest_id=p_manifest_id
    AND p.partition_name='holdout'
    AND (
      l.annotation_count<2
      OR l.adjudication_status='single_review'
      OR coalesce(reviewers.reviewer_count,0)<2
    );
  IF v_holdout_single_review>0 THEN
    RAISE EXCEPTION 'benchmark_freeze_holdout_not_double_reviewed';
  END IF;

  SELECT count(*)::integer INTO v_cross_split_gtin
  FROM (
    SELECT reference_gtin
    FROM private.product_reference_benchmark_pages
    WHERE manifest_id=p_manifest_id AND reference_gtin IS NOT NULL
    GROUP BY reference_gtin
    HAVING count(DISTINCT partition_name)>1
  ) x;
  IF v_cross_split_gtin>0 THEN
    RAISE EXCEPTION 'benchmark_freeze_gtin_split_leakage';
  END IF;

  SELECT count(*)::integer INTO v_cross_split_family
  FROM (
    SELECT product_family_key
    FROM private.product_reference_benchmark_pages
    WHERE manifest_id=p_manifest_id AND product_family_key IS NOT NULL
    GROUP BY product_family_key
    HAVING count(DISTINCT partition_name)>1
  ) x;
  IF v_cross_split_family>0 THEN
    RAISE EXCEPTION 'benchmark_freeze_family_split_leakage';
  END IF;

  SELECT count(*)::integer INTO v_cross_split_family_variant
  FROM (
    SELECT product_family_key,variant_key
    FROM private.product_reference_benchmark_pages
    WHERE manifest_id=p_manifest_id
      AND product_family_key IS NOT NULL
      AND variant_key IS NOT NULL
    GROUP BY product_family_key,variant_key
    HAVING count(DISTINCT partition_name)>1
  ) x;
  IF v_cross_split_family_variant>0 THEN
    RAISE EXCEPTION 'benchmark_freeze_family_variant_split_leakage';
  END IF;

  SELECT count(*)::integer INTO v_restricted_unmarked
  FROM private.product_reference_benchmark_pages p
  JOIN private.product_reference_field_labels l ON l.page_id=p.page_id
  WHERE p.manifest_id=p_manifest_id
    AND (
      coalesce(p.capture_metadata #>> '{benchmark_capture,ai_train_no}','false')='true'
      OR coalesce(p.capture_metadata #>> '{benchmark_capture,ai_input_no}','false')='true'
      OR coalesce(p.capture_metadata #>> '{benchmark_capture,reference_only_signal}','false')='true'
      OR coalesce(p.capture_metadata #>> '{benchmark_capture,evaluation_only}','false')='true'
      OR EXISTS (
        SELECT 1
        FROM jsonb_array_elements_text(
          coalesce(p.capture_metadata #> '{benchmark_capture,content_signals_observed}','[]'::jsonb)
        ) AS signal(value)
        WHERE lower(signal.value) IN ('ai-train=no','ai-input=no','use=reference')
      )
      OR p.partition_name='holdout'
    )
    AND l.evaluation_only IS DISTINCT FROM true;
  IF v_restricted_unmarked>0 THEN
    RAISE EXCEPTION 'benchmark_freeze_restricted_labels_not_evaluation_only';
  END IF;

  SELECT count(*)::integer INTO v_label_count
  FROM private.product_reference_field_labels l
  JOIN private.product_reference_benchmark_pages p ON p.page_id=l.page_id
  WHERE p.manifest_id=p_manifest_id;

  UPDATE private.product_reference_benchmark_manifests
  SET status='frozen',
      metadata=metadata || jsonb_build_object(
        'benchmark_freeze',
        jsonb_build_object(
          'frozen_at',clock_timestamp(),
          'frozen_by',btrim(p_frozen_by),
          'page_count',v_page_count,
          'domain_count',v_domain_count,
          'field_label_count',v_label_count,
          'field_count_per_page',9,
          'holdout_double_review_required',true,
          'cross_split_gtin_leakage',0,
          'cross_split_family_leakage',0
        )
      ),
      updated_at=clock_timestamp()
  WHERE manifest_id=p_manifest_id;

  RETURN jsonb_build_object(
    'manifest_id',p_manifest_id,
    'status','frozen',
    'page_count',v_page_count,
    'domain_count',v_domain_count,
    'field_label_count',v_label_count
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.record_product_reference_field_annotation(
  uuid,text,text,smallint,text,jsonb,jsonb,text,text,text,text,text,text,text
) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.finalize_product_reference_field_label(
  uuid,text,smallint,text,uuid
) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.freeze_product_reference_benchmark_manifest(
  uuid,text
) FROM PUBLIC,anon,authenticated;

GRANT EXECUTE ON FUNCTION public.record_product_reference_field_annotation(
  uuid,text,text,smallint,text,jsonb,jsonb,text,text,text,text,text,text,text
) TO service_role;
GRANT EXECUTE ON FUNCTION public.finalize_product_reference_field_label(
  uuid,text,smallint,text,uuid
) TO service_role;
GRANT EXECUTE ON FUNCTION public.freeze_product_reference_benchmark_manifest(
  uuid,text
) TO service_role;

COMMENT ON FUNCTION public.record_product_reference_field_annotation(
  uuid,text,text,smallint,text,jsonb,jsonb,text,text,text,text,text,text,text
) IS
  'Records one blind evidence-backed annotation only for a captured, robots-allowed, route- and family-reviewed page. Does not accept extractor outputs. AI-input=no prohibits model annotation from site page content; holdout and AI-restricted annotations are evaluation-only.';
COMMENT ON FUNCTION public.finalize_product_reference_field_label(
  uuid,text,smallint,text,uuid
) IS
  'Finalizes one page-field label from independent annotations. Holdout requires two distinct human annotators; model and deterministic annotators are prohibited; conflicts require a separate human adjudicator annotation.';
COMMENT ON FUNCTION public.freeze_product_reference_benchmark_manifest(
  uuid,text
) IS
  'Freezes a complete multi-field benchmark only after all pages are captured and reviewed, all nine labels exist, holdout fields have independent double review, restricted labels are evaluation-only, and GTIN/family split leakage is zero.';
