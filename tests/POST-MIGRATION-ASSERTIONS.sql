-- Read-only catalog assertions. Run only AFTER an authorized migration
-- in the isolated acceptance database. This file makes no data/schema changes.
DO $assertions$
DECLARE
  v_review text;
  v_queue text;
  v_lease text;
  v_task_lock integer;
  v_lease_lock integer;
BEGIN
  SELECT pg_get_functiondef(
    'public.agent_review_submitted_task(text, uuid, text, text, uuid)'::regprocedure
  ) INTO v_review;

  IF position('submit_report_batch_id' in v_review) = 0
     OR position('submit_report_sha256' in v_review) = 0
     OR position('submit_activity_id' in v_review) = 0
     OR position('v_submit_event' in v_review) = 0
     OR position('v_submit_connection' in v_review) = 0
     OR position('v_reviewer_principal' in v_review) = 0
     OR position('v_reviewer_connection' in v_review) = 0
     OR position('v_manifest' in v_review) = 0
     OR position('agent_report_batch_parts' in v_review) = 0
     OR position('FOR SHARE' in v_review) = 0
     OR position('report_chunk' in v_review) > 0 THEN
    RAISE EXCEPTION 'WP-01 reviewer exact-binding assertion failed';
  END IF;

  SELECT pg_get_functiondef(
    'public.agent_list_submitted_tasks(integer)'::regprocedure
  ) INTO v_queue;

  IF position('submit_report_batch_id' in v_queue) = 0
     OR position('submit_report_sha256' in v_queue) = 0
     OR position('submitter_connection_id' in v_queue) = 0
     OR position('submission_activity_id' in v_queue) = 0
     OR position('report_chunk' in v_queue) > 0 THEN
    RAISE EXCEPTION 'WP-01 review-queue exact-binding assertion failed';
  END IF;

  SELECT pg_get_functiondef(
    'private.agent_assert_task_lease(text, bigint, uuid)'::regprocedure
  ) INTO v_lease;

  v_task_lock := position('FROM private.agent_continuity_tasks' in v_lease);
  v_lease_lock := position('FROM private.agent_task_leases' in v_lease);

  IF v_task_lock = 0 OR v_lease_lock = 0 OR v_task_lock >= v_lease_lock THEN
    RAISE EXCEPTION 'WP-02 task-before-lease lock-order assertion failed';
  END IF;
END;
$assertions$;

-- The live pre-change snapshot is the baseline: public reviewer is executable by
-- authenticated only; the queue by authenticated and service_role; helper owner only.
DO $metadata_assertions$
BEGIN
  IF EXISTS (
    SELECT 1 FROM pg_proc p
    WHERE p.oid IN (
      'public.agent_review_submitted_task(text,uuid,text,text,uuid)'::regprocedure,
      'public.agent_list_submitted_tasks(integer)'::regprocedure,
      'private.agent_assert_task_lease(text,bigint,uuid)'::regprocedure
    )
      AND (pg_get_userbyid(p.proowner) IS DISTINCT FROM 'agent_gateway_owner'
        OR NOT p.prosecdef
        OR p.proconfig IS DISTINCT FROM ARRAY['search_path=pg_catalog, private']::text[]
        OR p.proparallel IS DISTINCT FROM 'u'
        OR p.proleakproof IS DISTINCT FROM false)
  ) THEN
    RAISE EXCEPTION 'target function owner/SECURITY DEFINER/search_path/parallel metadata differs from live baseline';
  END IF;
  IF pg_get_function_arguments(
       'public.agent_list_submitted_tasks(integer)'::regprocedure
     ) IS DISTINCT FROM 'p_limit integer DEFAULT 25'
     OR pg_get_function_result(
       'public.agent_review_submitted_task(text,uuid,text,text,uuid)'::regprocedure
     ) IS DISTINCT FROM 'jsonb'
     OR pg_get_function_result(
       'public.agent_list_submitted_tasks(integer)'::regprocedure
     ) IS DISTINCT FROM 'jsonb'
     OR pg_get_function_result(
       'private.agent_assert_task_lease(text,bigint,uuid)'::regprocedure
     ) IS DISTINCT FROM 'void'
     OR (SELECT provolatile FROM pg_proc
         WHERE oid='public.agent_list_submitted_tasks(integer)'::regprocedure) IS DISTINCT FROM 's'
     OR (SELECT provolatile FROM pg_proc
         WHERE oid='public.agent_review_submitted_task(text,uuid,text,text,uuid)'::regprocedure) IS DISTINCT FROM 'v'
     OR (SELECT provolatile FROM pg_proc
         WHERE oid='private.agent_assert_task_lease(text,bigint,uuid)'::regprocedure) IS DISTINCT FROM 'v' THEN
    RAISE EXCEPTION 'target function arguments, defaults, result types or volatility differ from live baseline';
  END IF;
  IF has_schema_privilege('agent_gateway_owner','public','CREATE')
     OR has_schema_privilege('agent_gateway_owner','private','CREATE') THEN
    RAISE EXCEPTION 'agent_gateway_owner retained temporary schema CREATE';
  END IF;
  IF NOT has_function_privilege('authenticated',
       'public.agent_review_submitted_task(text,uuid,text,text,uuid)','EXECUTE')
     OR has_function_privilege('service_role',
       'public.agent_review_submitted_task(text,uuid,text,text,uuid)','EXECUTE')
     OR NOT has_function_privilege('authenticated',
       'public.agent_list_submitted_tasks(integer)','EXECUTE')
     OR NOT has_function_privilege('service_role',
       'public.agent_list_submitted_tasks(integer)','EXECUTE')
     OR has_function_privilege('authenticated',
       'private.agent_assert_task_lease(text,bigint,uuid)','EXECUTE')
     OR has_function_privilege('service_role',
       'private.agent_assert_task_lease(text,bigint,uuid)','EXECUTE') THEN
    RAISE EXCEPTION 'target function EXECUTE ACL differs from live baseline';
  END IF;
END;
$metadata_assertions$;

SELECT
  n.nspname AS schema_name,
  p.proname AS function_name,
  pg_get_function_identity_arguments(p.oid) AS identity_args,
  pg_get_userbyid(p.proowner) AS owner,
  p.prosecdef AS security_definer,
  p.proconfig AS function_settings,
  coalesce(array_to_string(p.proacl, E'\n'), '(default ACL)') AS acl
FROM pg_proc AS p
JOIN pg_namespace AS n ON n.oid = p.pronamespace
WHERE (n.nspname = 'public' AND p.proname IN (
    'agent_review_submitted_task', 'agent_list_submitted_tasks'
  ))
   OR (n.nspname = 'private' AND p.proname = 'agent_assert_task_lease')
ORDER BY n.nspname, p.proname, pg_get_function_identity_arguments(p.oid);

SELECT has_schema_privilege('agent_gateway_owner', 'public', 'CREATE')
  AS owner_still_has_public_create; -- Must be false.