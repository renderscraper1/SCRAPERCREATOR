-- Independent EAN label and strategy-candidate regression.
-- Runs only in the disposable PostgreSQL service used by GitHub Actions.

INSERT INTO public.product_extractions(
  url,domain,ean,ean_verified,name,brand,platform,identity_status,evidence
)
SELECT
  CASE
    WHEN reference_domain='centraloeste.com.ar'
      THEN replace(reference_url,'://www.','://')
    ELSE reference_url
  END,
  reference_domain,
  '7794626013317',
  false,
  'Fixture product ' || reference_domain,
  NULL,
  reference_platform,
  'unmatched',
  jsonb_build_object(
    'ean',jsonb_build_object('method','legacy_selected_method','confidence',0.70),
    '_strategy_shadow',jsonb_build_object(
      'version',1,'mode','shadow','sampled',true,'sample_rate',0.25,'selection_changed',false
    ),
    '_strategy_trials',jsonb_build_object(
      'version',1,'mode','shadow','selection_changed',false,
      'trials',
      CASE reference_domain
        WHEN 'elahorroonline.com.ar' THEN jsonb_build_array(
          jsonb_build_object(
            'field','ean','strategy_id','ean:script_variable','strategy_kind','embedded_script',
            'attempted',true,'candidate_found',true,'candidate_count',1,'valid_candidate_count',1,'selected',false,
            'candidate_values',jsonb_build_array(jsonb_build_object(
              'value','7791293045863','valid',true,'selected',false,'corroborated',false,'reason',null
            ))
          ),
          -- Deliberately repeat the same wrong valid GTIN in a separate parser family.
          jsonb_build_object(
            'field','ean','strategy_id','ean:json_ld_or_embedded_product','strategy_kind','structured_product_data',
            'attempted',true,'candidate_found',true,'candidate_count',1,'valid_candidate_count',1,'selected',false,
            'candidate_values',jsonb_build_array(jsonb_build_object(
              'value','7791293045863','valid',true,'selected',false,'corroborated',false,'reason',null
            ))
          ),
          jsonb_build_object(
            'field','ean','strategy_id','ean:visible_labelled_barcode','strategy_kind','visible_dom',
            'attempted',true,'candidate_found',true,'candidate_count',1,'valid_candidate_count',1,'selected',false,
            'candidate_values',jsonb_build_array(jsonb_build_object(
              'value','7790895000270','valid',true,'selected',false,'corroborated',true,'reason',null
            ))
          )
        )
        WHEN 'centraloeste.com.ar' THEN jsonb_build_array(
          jsonb_build_object(
            'field','ean','strategy_id','ean:script_variable','strategy_kind','embedded_script',
            'attempted',true,'candidate_found',true,'candidate_count',1,'valid_candidate_count',1,'selected',false,
            'candidate_values',jsonb_build_array(jsonb_build_object(
              'value','7791293045863','valid',true,'selected',false,'corroborated',false,'reason',null
            ))
          ),
          jsonb_build_object(
            'field','ean','strategy_id','ean:visible_labelled_barcode','strategy_kind','visible_dom',
            'attempted',true,'candidate_found',true,'candidate_count',1,'valid_candidate_count',1,'selected',false,
            'candidate_values',jsonb_build_array(jsonb_build_object(
              'value','7791293045863','valid',true,'selected',false,'corroborated',true,'reason',null
            ))
          )
        )
        WHEN 'farmanor.com.ar' THEN jsonb_build_array(
          jsonb_build_object(
            'field','ean','strategy_id','ean:script_variable','strategy_kind','embedded_script',
            'attempted',true,'candidate_found',true,'candidate_count',4,'valid_candidate_count',4,'selected',false,
            'candidate_values',jsonb_build_array(
              jsonb_build_object('value','7790895000270','valid',true,'selected',false,'corroborated',false,'reason',null),
              jsonb_build_object('value','7791293045863','valid',true,'selected',false,'corroborated',false,'reason',null),
              jsonb_build_object('value','7791290796683','valid',true,'selected',false,'corroborated',false,'reason',null)
            )
          ),
          jsonb_build_object(
            'field','ean','strategy_id','ean:visible_labelled_barcode','strategy_kind','visible_dom',
            'attempted',true,'candidate_found',false,'candidate_count',0,'valid_candidate_count',0,'selected',false,
            'candidate_values','[]'::jsonb
          )
        )
      END
    )
  )
FROM private.ean_reference_corpus
WHERE source_blob_sha='44d430eccac54ee11b61931f24de1aca5647ca00'
  AND normalized_url IN (
    'https://elahorroonline.com.ar/producto/gaseosa-sprite-354ml/',
    'https://centraloeste.com.ar/7791293045863-acondicionador-sedal-crema-balance-x190ml.html',
    'https://farmanor.com.ar/shop/product/gaseosa-sprite-lata-x354-ml-ws2130736'
  );

-- The fourth fixture is deliberately unsampled and must not enter the joined benchmark.
INSERT INTO public.product_extractions(
  url,domain,ean,ean_verified,name,platform,identity_status,evidence
)
SELECT
  reference_url,reference_domain,'7794626013317',false,
  'Unsampled fixture product',reference_platform,'unmatched',
  jsonb_build_object(
    '_strategy_shadow',jsonb_build_object(
      'version',1,'mode','shadow','sampled',false,'sample_rate',0.25,'selection_changed',false
    ),
    '_strategy_trials',jsonb_build_object(
      'version',1,'mode','shadow','selection_changed',false,'trials',jsonb_build_array(
        jsonb_build_object(
          'field','ean','strategy_id','ean:visible_labelled_barcode','strategy_kind','visible_dom',
          'attempted',true,'candidate_found',true,'candidate_count',1,'valid_candidate_count',1,'selected',false,
          'candidate_values',jsonb_build_array(jsonb_build_object(
            'value','7791293045863','valid',true,'selected',false,'corroborated',true,'reason',null
          ))
        )
      )
    )
  )
FROM private.ean_reference_corpus
WHERE source_blob_sha='44d430eccac54ee11b61931f24de1aca5647ca00'
  AND normalized_url='https://farmamix.com.ar/productos/acondicionador-sedal-crema-balance-x-190-ml/';

DO $reference_integrity$
DECLARE
  v_rows integer;
  v_domains integer;
  v_current_sources integer;
  v_page_rows integer;
  v_script_attempts bigint;
  v_script_scored bigint;
  v_script_correct bigint;
  v_script_false_pages bigint;
  v_script_incomplete bigint;
  v_script_valid_values bigint;
  v_script_correct_values bigint;
  v_script_false_values bigint;
  v_barcode_attempts bigint;
  v_barcode_scored bigint;
  v_barcode_correct bigint;
  v_barcode_false_values bigint;
  v_barcode_precision numeric;
BEGIN
  SELECT count(*) INTO v_rows
  FROM private.ean_reference_corpus
  WHERE source_blob_sha='44d430eccac54ee11b61931f24de1aca5647ca00';

  SELECT count(DISTINCT reference_domain) INTO v_domains
  FROM private.ean_reference_corpus
  WHERE source_blob_sha='44d430eccac54ee11b61931f24de1aca5647ca00';

  SELECT count(*) INTO v_current_sources
  FROM private.ean_reference_corpus_sources
  WHERE is_current=true;

  IF v_rows <> 5467 OR v_domains <> 992 OR v_current_sources <> 1 THEN
    RAISE EXCEPTION 'Reference source integrity mismatch: rows=% domains=% current=%',
      v_rows,v_domains,v_current_sources;
  END IF;

  IF EXISTS (
    SELECT 1 FROM private.ean_reference_corpus
    WHERE source_blob_sha='44d430eccac54ee11b61931f24de1aca5647ca00'
      AND NOT private.is_valid_reference_gtin(reference_ean)
  ) THEN
    RAISE EXCEPTION 'A reference GTIN label failed its checksum';
  END IF;

  SELECT count(*) INTO v_page_rows
  FROM private.ean_shadow_ground_truth_pages;

  IF v_page_rows <> 3 THEN
    RAISE EXCEPTION 'Only three sampled fixture pages should join to the reference corpus; got %',v_page_rows;
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM private.ean_shadow_ground_truth_pages
    WHERE normalized_url='https://centraloeste.com.ar/7791293045863-acondicionador-sedal-crema-balance-x190ml.html'
      AND extraction_url='https://centraloeste.com.ar/7791293045863-acondicionador-sedal-crema-balance-x190ml.html'
  ) THEN
    RAISE EXCEPTION 'www-normalized reference URL did not join to the extraction';
  END IF;

  IF EXISTS (
    SELECT 1 FROM private.ean_shadow_ground_truth_pages
    WHERE normalized_url='https://farmamix.com.ar/productos/acondicionador-sedal-crema-balance-x-190-ml/'
  ) THEN
    RAISE EXCEPTION 'Unsampled shadow rows must not enter the ground-truth pages';
  END IF;

  SELECT
    coalesce(sum(attempts),0),
    coalesce(sum(scored_candidate_pages),0),
    coalesce(sum(correct_candidate_pages),0),
    coalesce(sum(false_positive_pages),0),
    coalesce(sum(incomplete_candidate_preview_pages),0),
    coalesce(sum(valid_candidate_values),0),
    coalesce(sum(correct_candidate_values),0),
    coalesce(sum(false_candidate_values),0)
  INTO
    v_script_attempts,v_script_scored,v_script_correct,v_script_false_pages,
    v_script_incomplete,v_script_valid_values,v_script_correct_values,v_script_false_values
  FROM private.ean_shadow_ground_truth_method_stats
  WHERE scope='domain'
    AND strategy_id='ean:script_variable'
    AND partition_name IN ('train','holdout');

  IF v_script_attempts <> 3
     OR v_script_scored <> 2
     OR v_script_correct <> 1
     OR v_script_false_pages <> 1
     OR v_script_incomplete <> 1
     OR v_script_valid_values <> 2
     OR v_script_correct_values <> 1
     OR v_script_false_values <> 1 THEN
    RAISE EXCEPTION 'Script-variable ground-truth metrics mismatch: attempts=% scored=% correct_pages=% false_pages=% incomplete=% valid_values=% correct_values=% false_values=%',
      v_script_attempts,v_script_scored,v_script_correct,v_script_false_pages,
      v_script_incomplete,v_script_valid_values,v_script_correct_values,v_script_false_values;
  END IF;

  SELECT
    coalesce(sum(attempts),0),
    coalesce(sum(scored_candidate_pages),0),
    coalesce(sum(correct_candidate_pages),0),
    coalesce(sum(false_candidate_values),0),
    CASE WHEN sum(scored_candidate_pages)=0 THEN NULL
         ELSE sum(correct_candidate_pages)::numeric / sum(scored_candidate_pages) END
  INTO v_barcode_attempts,v_barcode_scored,v_barcode_correct,v_barcode_false_values,v_barcode_precision
  FROM private.ean_shadow_ground_truth_method_stats
  WHERE scope='domain'
    AND strategy_id='ean:visible_labelled_barcode'
    AND partition_name IN ('train','holdout');

  IF v_barcode_attempts <> 3
     OR v_barcode_scored <> 2
     OR v_barcode_correct <> 2
     OR v_barcode_false_values <> 0
     OR v_barcode_precision <> 1 THEN
    RAISE EXCEPTION 'Visible-barcode labelled metrics mismatch: attempts=% scored=% correct=% false_values=% precision=%',
      v_barcode_attempts,v_barcode_scored,v_barcode_correct,v_barcode_false_values,v_barcode_precision;
  END IF;

  IF EXISTS (
    SELECT 1
    FROM private.ean_shadow_ground_truth_splits holdout
    JOIN private.ean_shadow_ground_truth_splits training
      ON training.scope=holdout.scope
     AND training.scope_key=holdout.scope_key
     AND training.reference_gtin_key=holdout.reference_gtin_key
    WHERE holdout.partition_name='holdout'
      AND training.partition_name='train'
      AND holdout.scope IN ('domain','platform','global')
  ) THEN
    RAISE EXCEPTION 'GTIN leakage found between train and holdout partitions';
  END IF;

  IF EXISTS (
    SELECT 1 FROM private.ean_shadow_ground_truth_method_stats
    WHERE partition_name='holdout'
      AND evidence_status='advisory_candidate_for_manual_review'
  ) THEN
    RAISE EXCEPTION 'Three labelled fixtures cannot satisfy a production recommendation gate';
  END IF;

  IF has_table_privilege('anon','private.ean_reference_corpus','SELECT')
     OR has_table_privilege('authenticated','private.ean_reference_corpus','SELECT')
     OR has_table_privilege('anon','private.ean_shadow_ground_truth_pages','SELECT')
     OR has_table_privilege('authenticated','private.ean_shadow_ground_truth_method_stats','SELECT') THEN
    RAISE EXCEPTION 'Reference corpus or benchmark views are accessible to client roles';
  END IF;

  IF NOT has_table_privilege('service_role','private.ean_reference_corpus','SELECT')
     OR NOT has_table_privilege('service_role','private.ean_shadow_ground_truth_pages','SELECT')
     OR NOT has_table_privilege('service_role','private.ean_shadow_ground_truth_splits','SELECT')
     OR NOT has_table_privilege('service_role','private.ean_shadow_ground_truth_method_stats','SELECT') THEN
    RAISE EXCEPTION 'service_role cannot read all benchmark objects';
  END IF;
END;
$reference_integrity$;

SELECT 'independent EAN reference corpus and shadow trial benchmark regression passed' AS result;
