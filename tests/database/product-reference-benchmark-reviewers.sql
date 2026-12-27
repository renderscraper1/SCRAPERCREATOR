BEGIN;

DO $preflight$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_roles WHERE rolname='authenticated'
  ) OR NOT EXISTS (
    SELECT 1 FROM pg_roles WHERE rolname='anon'
  ) OR NOT EXISTS (
    SELECT 1 FROM pg_roles WHERE rolname='service_role'
  ) THEN
    RAISE EXCEPTION 'benchmark_reviewer_test_roles_missing';
  END IF;
END;
$preflight$;

INSERT INTO auth.users(id) VALUES
  ('10000000-0000-4000-8000-000000000001'),
  ('10000000-0000-4000-8000-000000000002'),
  ('10000000-0000-4000-8000-000000000003')
ON CONFLICT (id) DO NOTHING;

INSERT INTO private.product_reference_benchmark_reviewers(auth_user_id,reviewer_role,is_active)
VALUES
  ('10000000-0000-4000-8000-000000000001','annotator',true),
  ('10000000-0000-4000-8000-000000000002','adjudicator',true),
  ('10000000-0000-4000-8000-000000000003','annotator',false);

DO $permissions$
BEGIN
  IF NOT (
    SELECT c.relrowsecurity
    FROM pg_class c
    JOIN pg_namespace n ON n.oid=c.relnamespace
    WHERE n.nspname='private'
      AND c.relname='product_reference_benchmark_reviewers'
  ) THEN
    RAISE EXCEPTION 'benchmark_reviewer_rls_not_enabled';
  END IF;

  IF has_table_privilege('anon','private.product_reference_benchmark_reviewers','SELECT')
     OR has_table_privilege('authenticated','private.product_reference_benchmark_reviewers','SELECT')
     OR has_table_privilege('authenticated','private.product_reference_benchmark_reviewers','INSERT')
     OR has_table_privilege('authenticated','private.product_reference_benchmark_reviewers','UPDATE') THEN
    RAISE EXCEPTION 'benchmark_reviewer_table_exposed_to_client_roles';
  END IF;

  IF NOT has_table_privilege('service_role','private.product_reference_benchmark_reviewers','SELECT')
     OR NOT has_column_privilege('service_role','private.product_reference_benchmark_reviewers','auth_user_id','INSERT')
     OR has_column_privilege('service_role','private.product_reference_benchmark_reviewers','auth_user_id','UPDATE')
     OR NOT has_column_privilege('service_role','private.product_reference_benchmark_reviewers','reviewer_role','UPDATE')
     OR NOT has_column_privilege('service_role','private.product_reference_benchmark_reviewers','is_active','UPDATE') THEN
    RAISE EXCEPTION 'benchmark_reviewer_service_role_access_missing_or_identity_mutable';
  END IF;

  IF has_function_privilege('anon','public.get_current_product_reference_benchmark_reviewer()','EXECUTE')
     OR has_function_privilege('service_role','public.get_current_product_reference_benchmark_reviewer()','EXECUTE')
     OR NOT has_function_privilege('authenticated','public.get_current_product_reference_benchmark_reviewer()','EXECUTE')
     OR has_function_privilege('anon','public.list_product_reference_field_annotations_for_adjudication(uuid,text,smallint)','EXECUTE')
     OR has_function_privilege('authenticated','public.list_product_reference_field_annotations_for_adjudication(uuid,text,smallint)','EXECUTE')
     OR NOT has_function_privilege('service_role','public.list_product_reference_field_annotations_for_adjudication(uuid,text,smallint)','EXECUTE') THEN
    RAISE EXCEPTION 'benchmark_reviewer_rpc_grants_invalid';
  END IF;

  IF (
    SELECT count(DISTINCT annotator_id)
    FROM private.product_reference_benchmark_reviewers
    WHERE auth_user_id IN (
      '10000000-0000-4000-8000-000000000001',
      '10000000-0000-4000-8000-000000000002'
    )
  ) <> 2 THEN
    RAISE EXCEPTION 'benchmark_reviewer_ids_not_distinct';
  END IF;
END;
$permissions$;

SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub','10000000-0000-4000-8000-000000000001',true);

DO $current_reviewer$
DECLARE
  v_reviewer record;
BEGIN
  SELECT * INTO v_reviewer
  FROM public.get_current_product_reference_benchmark_reviewer();

  IF NOT FOUND
     OR v_reviewer.annotator_id <> 'auth:10000000-0000-4000-8000-000000000001'
     OR v_reviewer.reviewer_role <> 'annotator' THEN
    RAISE EXCEPTION 'benchmark_current_reviewer_resolution_failed';
  END IF;

  BEGIN
    PERFORM 1 FROM private.product_reference_benchmark_reviewers;
    RAISE EXCEPTION 'benchmark_reviewer_table_should_not_be_directly_readable';
  EXCEPTION WHEN insufficient_privilege THEN
    NULL;
  END;
END;
$current_reviewer$;

RESET ROLE;
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub','10000000-0000-4000-8000-000000000003',true);

DO $inactive_reviewer$
BEGIN
  IF EXISTS (SELECT 1 FROM public.get_current_product_reference_benchmark_reviewer()) THEN
    RAISE EXCEPTION 'benchmark_inactive_reviewer_was_authorized';
  END IF;
END;
$inactive_reviewer$;

RESET ROLE;
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub','10000000-0000-4000-8000-000000000099',true);

DO $unlisted_user$
BEGIN
  IF EXISTS (SELECT 1 FROM public.get_current_product_reference_benchmark_reviewer()) THEN
    RAISE EXCEPTION 'benchmark_unlisted_user_was_authorized';
  END IF;
END;
$unlisted_user$;

RESET ROLE;
ROLLBACK;

SELECT 'authenticated benchmark reviewer identity boundary passed' AS result;
