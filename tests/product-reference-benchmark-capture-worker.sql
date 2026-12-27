\set ON_ERROR_STOP on

CREATE SCHEMA IF NOT EXISTS private;

DO $roles$
BEGIN
  CREATE ROLE service_role NOLOGIN;
EXCEPTION WHEN duplicate_object THEN NULL;
END;
$roles$;
DO $roles$
BEGIN
  CREATE ROLE anon NOLOGIN;
EXCEPTION WHEN duplicate_object THEN NULL;
END;
$roles$;
DO $roles$
BEGIN
  CREATE ROLE authenticated NOLOGIN;
EXCEPTION WHEN duplicate_object THEN NULL;
END;
$roles$;

CREATE TABLE public.scraper_cluster_domain_routes (
  domain text PRIMARY KEY,
  shard_id text NOT NULL,
  status text NOT NULL
);

CREATE TABLE private.product_reference_benchmark_manifests (
  manifest_id uuid PRIMARY KEY,
  status text NOT NULL
);

CREATE TABLE private.product_reference_benchmark_pages (
  page_id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  manifest_id uuid NOT NULL REFERENCES private.product_reference_benchmark_manifests(manifest_id),
  reference_url text NOT NULL,
  root_domain text NOT NULL,
  partition_name text NOT NULL,
  reference_gtin text,
  product_family_key text,
  variant_key text,
  variant_review_status text NOT NULL,
  capture_status text NOT NULL DEFAULT 'pending',
  robots_status text NOT NULL,
  final_url text,
  captured_at timestamptz,
  http_status integer,
  page_sha256 text,
  capture_metadata jsonb NOT NULL DEFAULT '{}'::jsonb,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

\ir ../supabase/migrations/20261227034000_product_reference_benchmark_capture_worker.sql
-- Applying twice proves the additive migration is re-runnable on the same schema.
\ir ../supabase/migrations/20261227034000_product_reference_benchmark_capture_worker.sql

INSERT INTO private.product_reference_benchmark_manifests(manifest_id, status)
VALUES
  ('00000000-0000-4000-8000-000000000001', 'candidate'),
  ('00000000-0000-4000-8000-000000000002', 'archived');

INSERT INTO public.scraper_cluster_domain_routes(domain, shard_id, status)
VALUES ('routed.example.test', 'worker-8991', 'active');

INSERT INTO private.product_reference_benchmark_pages
  (page_id, manifest_id, reference_url, root_domain, partition_name,
   variant_review_status, capture_status, robots_status, capture_metadata)
VALUES
  ('00000000-0000-4000-8000-000000000011', '00000000-0000-4000-8000-000000000001',
   'https://alpha.example.test/product/1', 'alpha.example.test', 'holdout',
   'confirmed', 'pending', 'allowed',
   '{"product_page_url_review":{"classification":"confirmed_product_detail"},"url_type_review":{"classification":"confirmed_product_detail"}}'),
  ('00000000-0000-4000-8000-000000000012', '00000000-0000-4000-8000-000000000001',
   'https://alpha.example.test/product/2', 'alpha.example.test', 'holdout',
   'confirmed', 'pending', 'allowed',
   '{"product_page_url_review":{"classification":"confirmed_product_detail"},"url_type_review":{"classification":"confirmed_product_detail"}}'),
  ('00000000-0000-4000-8000-000000000013', '00000000-0000-4000-8000-000000000001',
   'https://beta.example.test/product/1', 'beta.example.test', 'holdout',
   'same_family_variant', 'pending', 'allowed',
   '{"product_page_url_review":{"classification":"confirmed_product_detail"},"url_type_review":{"classification":"confirmed_product_detail"}}'),
  ('00000000-0000-4000-8000-000000000014', '00000000-0000-4000-8000-000000000001',
   'https://unknown.example.test/product/1', 'unknown.example.test', 'holdout',
   'confirmed', 'pending', 'unknown',
   '{"product_page_url_review":{"classification":"confirmed_product_detail"},"url_type_review":{"classification":"confirmed_product_detail"}}'),
  ('00000000-0000-4000-8000-000000000015', '00000000-0000-4000-8000-000000000001',
   'https://listing.example.test/category/a', 'listing.example.test', 'holdout',
   'confirmed', 'pending', 'allowed',
   '{"product_page_url_review":{"classification":"confirmed_product_detail"},"url_type_review":{"classification":"confirmed_category_listing"}}'),
  ('00000000-0000-4000-8000-000000000016', '00000000-0000-4000-8000-000000000001',
   'https://ambiguous.example.test/product/1', 'ambiguous.example.test', 'holdout',
   'ambiguous', 'pending', 'allowed',
   '{"product_page_url_review":{"classification":"confirmed_product_detail"},"url_type_review":{"classification":"confirmed_product_detail"}}'),
  ('00000000-0000-4000-8000-000000000017', '00000000-0000-4000-8000-000000000002',
   'https://archived.example.test/product/1', 'archived.example.test', 'holdout',
   'confirmed', 'pending', 'allowed',
   '{"product_page_url_review":{"classification":"confirmed_product_detail"},"url_type_review":{"classification":"confirmed_product_detail"}}'),
  ('00000000-0000-4000-8000-000000000018', '00000000-0000-4000-8000-000000000001',
   'https://routed.example.test/product/1', 'routed.example.test', 'holdout',
   'confirmed', 'pending', 'allowed',
   '{"product_page_url_review":{"classification":"confirmed_product_detail"},"url_type_review":{"classification":"confirmed_product_detail"}}');

CREATE TEMP TABLE benchmark_claimed_test AS
SELECT * FROM public.claim_product_reference_benchmark_capture_jobs(5, 600, 'integration-test-worker', NULL);

CREATE TEMP TABLE benchmark_wrong_shard_claim_test AS
SELECT * FROM public.claim_product_reference_benchmark_capture_jobs(1, 600, 'wrong-shard-test', 'worker-9991');

CREATE TEMP TABLE benchmark_owner_claim_test AS
SELECT * FROM public.claim_product_reference_benchmark_capture_jobs(1, 600, 'owner-shard-test', 'worker-8991');

DO $test$
DECLARE
  v_count integer;
  v_domains integer;
  v_first record;
  v_second record;
  v_result jsonb;
  v_rejected boolean := false;
  v_has_privilege boolean;
  v_resume_url text;
  v_routed record;
  v_retry record;
  v_claim_count integer;
BEGIN
  SELECT count(*), count(DISTINCT root_domain)
    INTO v_count, v_domains
  FROM benchmark_claimed_test;

  IF v_count <> 2 OR v_domains <> 2 THEN
    RAISE EXCEPTION 'benchmark_claim_batch_domain_isolation_failed: count %, domains %', v_count, v_domains;
  END IF;

  IF EXISTS (
    SELECT 1
    FROM private.product_reference_benchmark_pages p
    WHERE p.page_id IN (
      '00000000-0000-4000-8000-000000000014',
      '00000000-0000-4000-8000-000000000015',
      '00000000-0000-4000-8000-000000000016',
      '00000000-0000-4000-8000-000000000017'
    )
    AND p.capture_lease_token IS NOT NULL
  ) THEN
    RAISE EXCEPTION 'benchmark_ineligible_page_was_claimed';
  END IF;

  SELECT count(*) INTO v_claim_count FROM benchmark_wrong_shard_claim_test;
  IF v_claim_count <> 0 THEN
    RAISE EXCEPTION 'benchmark_wrong_shard_claimed_foreign_domain';
  END IF;

  SELECT count(*) INTO v_claim_count FROM benchmark_owner_claim_test;
  IF v_claim_count <> 1 THEN
    RAISE EXCEPTION 'benchmark_owner_shard_did_not_claim_its_domain';
  END IF;
  SELECT * INTO v_routed FROM benchmark_owner_claim_test;
  IF v_routed.root_domain <> 'routed.example.test' THEN
    RAISE EXCEPTION 'benchmark_owner_shard_claimed_wrong_domain: %', v_routed.root_domain;
  END IF;

  SELECT * INTO v_first FROM benchmark_claimed_test ORDER BY page_id LIMIT 1;
  SELECT * INTO v_second FROM benchmark_claimed_test WHERE page_id <> v_first.page_id LIMIT 1;

  BEGIN
    PERFORM public.record_product_reference_benchmark_capture_result(
      p_page_id => v_second.page_id,
      p_lease_token => v_second.lease_token,
      p_capture_status => 'blocked',
      p_robots_status => 'allowed',
      p_error_code => 'unsafe_metadata_test',
      p_result_metadata => '{}'::jsonb
    );
    RAISE EXCEPTION 'benchmark_capture_accepted_missing_training_prohibition';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM <> 'benchmark_capture_training_ingestion_must_be_prohibited' THEN
      RAISE;
    END IF;
    v_rejected := true;
  END;

  IF NOT v_rejected THEN
    RAISE EXCEPTION 'benchmark_capture_metadata_guard_did_not_reject';
  END IF;

  v_result := public.record_product_reference_benchmark_capture_result(
    p_page_id => v_first.page_id,
    p_lease_token => v_first.lease_token,
    p_capture_status => 'captured',
    p_robots_status => 'allowed',
    p_final_url => 'https://alpha.example.test/product/1',
    p_http_status => 200,
    p_page_sha256 => repeat('a', 64),
    p_result_metadata => jsonb_build_object(
      'training_ingestion', 'prohibited',
      'html_retained', false,
      'body_retained', false,
      'product_extractions_written', false
    )
  );

  IF v_result->>'capture_status' <> 'captured' THEN
    RAISE EXCEPTION 'benchmark_capture_success_record_failed';
  END IF;

  v_rejected := false;
  BEGIN
    PERFORM public.record_product_reference_benchmark_capture_result(
      p_page_id => v_first.page_id,
      p_lease_token => v_first.lease_token,
      p_capture_status => 'captured',
      p_robots_status => 'allowed',
      p_final_url => 'https://alpha.example.test/product/1',
      p_http_status => 200,
      p_page_sha256 => repeat('a', 64),
      p_result_metadata => jsonb_build_object(
        'training_ingestion', 'prohibited',
        'html_retained', false,
        'body_retained', false
      )
    );
    RAISE EXCEPTION 'benchmark_capture_replayed_lease_was_accepted';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM <> 'benchmark_capture_lease_lost' THEN
      RAISE;
    END IF;
    v_rejected := true;
  END;

  IF NOT v_rejected THEN
    RAISE EXCEPTION 'benchmark_capture_lease_replay_guard_failed';
  END IF;

  PERFORM public.record_product_reference_benchmark_capture_result(
    p_page_id => v_second.page_id,
    p_lease_token => v_second.lease_token,
    p_capture_status => 'failed',
    p_robots_status => 'allowed',
    p_error_code => 'unit_test_origin_rate_limited',
    p_retry_after_seconds => 3600,
    p_result_metadata => jsonb_build_object(
      'training_ingestion', 'prohibited',
      'html_retained', false,
      'body_retained', false,
      'product_extractions_written', false,
      'resume_url', 'https://beta.example.test/product/1',
      'ai_train_no', true,
      'ai_input_no', false,
      'evaluation_only', true,
      'content_signals_observed', jsonb_build_array('ai-train=no')
    )
  );

  SELECT p.capture_metadata #>> '{benchmark_capture,resume_url}'
    INTO v_resume_url
  FROM private.product_reference_benchmark_pages p
  WHERE p.page_id = v_second.page_id;

  IF v_resume_url IS DISTINCT FROM 'https://beta.example.test/product/1' THEN
    RAISE EXCEPTION 'benchmark_capture_resume_url_was_not_persisted: %', v_resume_url;
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM private.product_reference_benchmark_pages p
    WHERE p.page_id = v_second.page_id
      AND p.capture_metadata #>> '{benchmark_capture,ai_train_no}' = 'true'
      AND p.capture_metadata #>> '{benchmark_capture,evaluation_only}' = 'true'
  ) THEN
    RAISE EXCEPTION 'benchmark_capture_content_signal_was_not_persisted';
  END IF;

  IF NOT has_function_privilege('service_role',
    'public.claim_product_reference_benchmark_capture_jobs(integer,integer,text,text)', 'EXECUTE') THEN
    RAISE EXCEPTION 'benchmark_service_role_claim_permission_missing';
  END IF;
  IF has_function_privilege('anon',
    'public.claim_product_reference_benchmark_capture_jobs(integer,integer,text,text)', 'EXECUTE') THEN
    RAISE EXCEPTION 'benchmark_anon_claim_permission_must_be_revoked';
  END IF;

  PERFORM public.record_product_reference_benchmark_capture_result(
    p_page_id => v_routed.page_id,
    p_lease_token => v_routed.lease_token,
    p_capture_status => 'blocked',
    p_robots_status => 'allowed',
    p_error_code => 'route_owned_by_worker',
    p_result_metadata => jsonb_build_object(
      'training_ingestion', 'prohibited',
      'html_retained', false,
      'body_retained', false,
      'product_extractions_written', false,
      'content_signals_observed', '[]'::jsonb
    )
  );

  -- Make the deferred beta page due and prevent the still-pending alpha page from being selected first.
  UPDATE private.product_reference_benchmark_pages
  SET capture_status = 'blocked', updated_at = now()
  WHERE page_id = '00000000-0000-4000-8000-000000000012';

  UPDATE private.product_reference_benchmark_pages
  SET capture_next_attempt_at = now() - interval '1 second'
  WHERE page_id = v_second.page_id;

  SELECT * INTO v_retry
  FROM public.claim_product_reference_benchmark_capture_jobs(1, 600, 'integration-test-retry', NULL);

  IF v_retry.page_id IS DISTINCT FROM v_second.page_id THEN
    RAISE EXCEPTION 'benchmark_retry_claim_did_not_resume_deferred_page';
  END IF;

  v_result := public.record_product_reference_benchmark_capture_result(
    p_page_id => v_retry.page_id,
    p_lease_token => v_retry.lease_token,
    p_capture_status => 'captured',
    p_robots_status => 'allowed',
    p_final_url => 'https://beta.example.test/product/1',
    p_http_status => 200,
    p_page_sha256 => repeat('b', 64),
    p_result_metadata => jsonb_build_object(
      'training_ingestion', 'prohibited',
      'html_retained', false,
      'body_retained', false,
      'product_extractions_written', false,
      'ai_train_no', false,
      'ai_input_no', false,
      'evaluation_only', false,
      'content_signals_observed', '[]'::jsonb
    )
  );

  IF v_result->>'capture_status' <> 'captured' THEN
    RAISE EXCEPTION 'benchmark_retry_success_record_failed';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM private.product_reference_benchmark_pages p
    WHERE p.page_id = v_second.page_id
      AND p.capture_metadata #>> '{benchmark_capture,ai_train_no}' = 'true'
      AND p.capture_metadata #>> '{benchmark_capture,evaluation_only}' = 'true'
      AND p.capture_metadata #>> '{benchmark_capture,training_ingestion}' = 'prohibited'
      AND p.capture_metadata #> '{benchmark_capture,content_signals_observed}' @> '["ai-train=no"]'::jsonb
  ) THEN
    RAISE EXCEPTION 'benchmark_retry_overwrote_training_restrictions';
  END IF;
END;
$test$;

DO $assert$
DECLARE
  v_status jsonb;
BEGIN
  v_status := public.get_product_reference_benchmark_capture_status();
  IF (v_status->>'captured')::integer <> 2
     OR (v_status->>'failed')::integer <> 0
     OR (v_status->>'blocked')::integer <> 2
     OR (v_status->>'leased')::integer <> 0 THEN
    RAISE EXCEPTION 'benchmark_capture_status_aggregate_failed: %', v_status;
  END IF;
  IF (v_status->>'evaluation_only_ai_train_no')::integer <> 1 THEN
    RAISE EXCEPTION 'benchmark_capture_ai_train_no_status_count_failed: %', v_status;
  END IF;
  RAISE NOTICE 'benchmark capture migration and lease integration tests passed: %', v_status;
END;
$assert$;
