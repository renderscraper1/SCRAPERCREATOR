-- Coordinator review queue contract tests.
-- Run after agent_identity_gateway, shared-brain API, acceptance, lifecycle and
-- agent_coordinator_review_queue migrations. All fixtures are rolled back.
BEGIN;

INSERT INTO auth.users(id) VALUES
  ('60000000-0000-4000-8000-000000000001'),
  ('60000000-0000-4000-8000-000000000002'),
  ('60000000-0000-4000-8000-000000000003');

SET LOCAL ROLE service_role;

INSERT INTO private.agent_principals(agent_key,display_name,role_key)
VALUES
  ('review-qa-coordinator','Review QA Coordinator','coordinator'),
  ('review-qa-worker','Review QA Worker','worker'),
  ('review-qa-observer','Review QA Observer','observer');

INSERT INTO private.agent_connections(principal_id,auth_user_id,transport_kind,claimed_account_label)
SELECT p.principal_id,x.auth_user_id,'human_operator',x.label
FROM (VALUES
  ('review-qa-coordinator','60000000-0000-4000-8000-000000000001'::uuid,'Coordinator QA'),
  ('review-qa-worker','60000000-0000-4000-8000-000000000002'::uuid,'Worker QA'),
  ('review-qa-observer','60000000-0000-4000-8000-000000000003'::uuid,'Observer QA')
) x(agent_key,auth_user_id,label)
JOIN private.agent_principals p ON p.agent_key=x.agent_key;

INSERT INTO private.agent_continuity_state(project_key)
VALUES ('scrapercreator')
ON CONFLICT (project_key) DO NOTHING;

INSERT INTO private.agent_continuity_tasks
(project_key,task_id,title,status,priority,objective,acceptance_gate,next_action,dependencies,source_refs,metadata,assigned_agent_key)
VALUES
('scrapercreator','REVIEW-QA-RETURN','Return test','submitted',1,'Test return','Must return to submitter','Review return',ARRAY[]::text[],'{}'::jsonb,'{}'::jsonb,'review-qa-worker'),
('scrapercreator','REVIEW-QA-ACCEPT','Accept test','submitted',1,'Test accept','Must accept','Review accept',ARRAY[]::text[],'{}'::jsonb,'{}'::jsonb,'review-qa-worker'),
('scrapercreator','REVIEW-QA-CHILD-RETURN','Child return','queued',2,'Return dependency gate','Must remain blocked','Wait parent',ARRAY['REVIEW-QA-RETURN']::text[],'{}'::jsonb,'{}'::jsonb,'review-qa-worker'),
('scrapercreator','REVIEW-QA-CHILD-ACCEPT','Child accept','queued',2,'Accept dependency gate','Must unlock after accept','Wait parent',ARRAY['REVIEW-QA-ACCEPT']::text[],'{}'::jsonb,'{}'::jsonb,'review-qa-worker'),
('scrapercreator','REVIEW-QA-INCOMPLETE','Incomplete report','submitted',3,'Reject partial report','Requires complete batch','Finish report',ARRAY[]::text[],'{}'::jsonb,'{}'::jsonb,'review-qa-worker'),
('scrapercreator','REVIEW-QA-SELF','Coordinator self-review test','submitted',1,'Reject same-principal review','Reviewer must differ from submitter','Deny self-review',ARRAY[]::text[],'{}'::jsonb,'{}'::jsonb,'review-qa-coordinator');

INSERT INTO private.agent_continuity_events
(event_id,project_key,task_id,event_type,importance,summary,details,source_refs,tags,created_at)
VALUES
('61000000-0000-4000-8000-000000000001','scrapercreator','REVIEW-QA-RETURN','progress','normal','Return report 1',
 jsonb_build_object('report','RETURN-REPORT-PART-1|','report_batch_id','62000000-0000-4000-8000-000000000001','report_part','1','report_parts_total','2'),
 '{}'::jsonb,ARRAY['free_bridge','report_chunk'],transaction_timestamp()-interval '3 seconds'),
('61000000-0000-4000-8000-000000000002','scrapercreator','REVIEW-QA-RETURN','test_result','high','Return report 2',
 jsonb_build_object('report','RETURN-REPORT-PART-2','report_batch_id','62000000-0000-4000-8000-000000000001','report_part','2','report_parts_total','2'),
 '{}'::jsonb,ARRAY['free_bridge','report_chunk'],transaction_timestamp()-interval '2 seconds'),
('61000000-0000-4000-8000-000000000003','scrapercreator','REVIEW-QA-ACCEPT','progress','normal','Accept report 1',
 jsonb_build_object('report','ACCEPT-REPORT-PART-1|','report_batch_id','62000000-0000-4000-8000-000000000002','report_part','1','report_parts_total','2'),
 '{}'::jsonb,ARRAY['free_bridge','report_chunk'],transaction_timestamp()-interval '3 seconds'),
('61000000-0000-4000-8000-000000000004','scrapercreator','REVIEW-QA-ACCEPT','test_result','high','Accept report 2',
 jsonb_build_object('report','ACCEPT-REPORT-PART-2','report_batch_id','62000000-0000-4000-8000-000000000002','report_part','2','report_parts_total','2'),
 '{}'::jsonb,ARRAY['free_bridge','report_chunk'],transaction_timestamp()-interval '2 seconds'),
('61000000-0000-4000-8000-000000000005','scrapercreator','REVIEW-QA-INCOMPLETE','test_result','high','Incomplete report',
 jsonb_build_object('report','ONLY-ONE-PART','report_batch_id','62000000-0000-4000-8000-000000000003','report_part','1','report_parts_total','2'),
 '{}'::jsonb,ARRAY['free_bridge','report_chunk'],transaction_timestamp()-interval '2 seconds'),
('61000000-0000-4000-8000-000000000006','scrapercreator','REVIEW-QA-SELF','test_result','high','Coordinator self-review report',
 jsonb_build_object('report','SELF-REVIEW-REPORT','report_batch_id','62000000-0000-4000-8000-000000000004','report_part','1','report_parts_total','1'),
 '{}'::jsonb,ARRAY['free_bridge','report_chunk'],transaction_timestamp()-interval '2 seconds');

INSERT INTO private.agent_activity_log
(principal_id,connection_id,transport_kind,action,project_key,task_id,request_id,outcome,details,source_refs)
SELECT p.principal_id,c.connection_id,'human_operator','agent_update_task_status','scrapercreator',x.task_id,x.request_id,'success',
       jsonb_build_object('status','submitted','event_id',x.final_event_id,'previous_status','in_progress'),
       '{}'::jsonb
FROM (VALUES
  ('REVIEW-QA-RETURN','60000000-0000-4000-8000-000000000011'::uuid,'61000000-0000-4000-8000-000000000002'::uuid),
  ('REVIEW-QA-ACCEPT','60000000-0000-4000-8000-000000000012'::uuid,'61000000-0000-4000-8000-000000000004'::uuid),
  ('REVIEW-QA-INCOMPLETE','60000000-0000-4000-8000-000000000013'::uuid,'61000000-0000-4000-8000-000000000005'::uuid)
) x(task_id,request_id,final_event_id)
JOIN private.agent_principals p ON p.agent_key='review-qa-worker'
JOIN private.agent_connections c ON c.principal_id=p.principal_id AND c.auth_user_id='60000000-0000-4000-8000-000000000002';

INSERT INTO private.agent_activity_log
(principal_id,connection_id,transport_kind,action,project_key,task_id,request_id,outcome,details,source_refs)
SELECT p.principal_id,c.connection_id,'human_operator','agent_update_task_status',
       'scrapercreator','REVIEW-QA-SELF','60000000-0000-4000-8000-000000000014','success',
       jsonb_build_object('status','submitted','event_id','61000000-0000-4000-8000-000000000006','previous_status','in_progress'),
       '{}'::jsonb
FROM private.agent_principals p
JOIN private.agent_connections c ON c.principal_id=p.principal_id
WHERE p.agent_key='review-qa-coordinator'
  AND c.auth_user_id='60000000-0000-4000-8000-000000000001';

DO $review_acl$
BEGIN
  IF has_function_privilege('anon', 'private.agent_reconstruct_report_batch(text, uuid)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.agent_list_submitted_tasks(integer)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.agent_read_report_batch(text, uuid)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.agent_review_submitted_task(text, uuid, text, text, uuid)', 'EXECUTE') THEN
    RAISE EXCEPTION 'anonymous role must not have EXECUTE on any coordinator review function';
  END IF;
  IF NOT has_function_privilege('authenticated', 'public.agent_list_submitted_tasks(integer)', 'EXECUTE')
     OR NOT has_function_privilege('authenticated', 'public.agent_read_report_batch(text, uuid)', 'EXECUTE')
     OR NOT has_function_privilege('authenticated', 'public.agent_review_submitted_task(text, uuid, text, text, uuid)', 'EXECUTE') THEN
    RAISE EXCEPTION 'authenticated role must have EXECUTE on the public coordinator review RPCs';
  END IF;
  IF has_function_privilege('service_role', 'public.agent_review_submitted_task(text, uuid, text, text, uuid)', 'EXECUTE') THEN
    RAISE EXCEPTION 'service_role must not have EXECUTE on the authenticated coordinator decision RPC';
  END IF;
  IF has_function_privilege('service_role', 'public.agent_review_submitted_task(text, uuid, text, text, uuid)', 'EXECUTE') THEN
    RAISE EXCEPTION 'service_role must not have EXECUTE on the authenticated coordinator decision RPC';
  END IF;
END;
$review_acl$;

SET LOCAL ROLE anon;
DO $review_acl$
BEGIN
  BEGIN
    PERFORM public.agent_list_submitted_tasks(50);
    RAISE EXCEPTION 'anonymous caller executed the coordinator review queue';
  EXCEPTION WHEN insufficient_privilege THEN
    NULL;
  END;
END;
$review_acl$;
RESET ROLE;

SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub','60000000-0000-4000-8000-000000000001',true);

DO $$
DECLARE
  q jsonb;
  batch jsonb;
  result_return jsonb;
  result_return_replay jsonb;
  result_accept jsonb;
BEGIN
  q := public.agent_list_submitted_tasks(50);
  IF NOT (q->'tasks' @> '[{"task_id":"REVIEW-QA-RETURN"}]'::jsonb)
     OR NOT (q->'tasks' @> '[{"task_id":"REVIEW-QA-ACCEPT"}]'::jsonb) THEN
    RAISE EXCEPTION 'coordinator queue did not include submitted fixtures';
  END IF;

  BEGIN
    PERFORM public.agent_review_submitted_task(
      'REVIEW-QA-SELF','62000000-0000-4000-8000-000000000004',
      'accept',NULL,'60000000-0000-4000-8000-000000000041'
    );
    RAISE EXCEPTION 'coordinator accepted its own submission';
  EXCEPTION WHEN SQLSTATE '42501' THEN
    NULL;
  END;

  BEGIN
    PERFORM public.agent_review_submitted_task(
      'REVIEW-QA-SELF','62000000-0000-4000-8000-000000000004',
      'return_for_revision','Self-review must be prohibited','60000000-0000-4000-8000-000000000042'
    );
    RAISE EXCEPTION 'coordinator returned its own submission';
  EXCEPTION WHEN SQLSTATE '42501' THEN
    NULL;
  END;

  batch := public.agent_read_report_batch(
    'REVIEW-QA-RETURN','62000000-0000-4000-8000-000000000001'
  );
  IF batch->>'report' IS DISTINCT FROM 'RETURN-REPORT-PART-1|RETURN-REPORT-PART-2'
     OR batch->>'integrity_level' IS DISTINCT FROM 'legacy_sequence_only'
     OR batch->>'part_count' IS DISTINCT FROM '2'
     OR batch->>'sha256' !~ '^[0-9a-f]{64}$' THEN
    RAISE EXCEPTION 'report reconstruction or integrity labeling failed: %', batch;
  END IF;

  BEGIN
    PERFORM public.agent_read_report_batch(
      'REVIEW-QA-INCOMPLETE','62000000-0000-4000-8000-000000000003'
    );
    RAISE EXCEPTION 'incomplete batch was accepted';
  EXCEPTION WHEN SQLSTATE '22023' THEN
    NULL;
  END;

  BEGIN
    PERFORM public.agent_review_submitted_task(
      'REVIEW-QA-RETURN','62000000-0000-4000-8000-000000000001',
      'return_for_revision',NULL,'60000000-0000-4000-8000-000000000021'
    );
    RAISE EXCEPTION 'return without reason was accepted';
  EXCEPTION WHEN SQLSTATE '22023' THEN
    NULL;
  END;

  result_return := public.agent_review_submitted_task(
    'REVIEW-QA-RETURN','62000000-0000-4000-8000-000000000001',
    'return_for_revision','Falta evidencia reproducible y capturas de prueba.',
    '60000000-0000-4000-8000-000000000022'
  );
  IF result_return->>'status' IS DISTINCT FROM 'queued'
     OR result_return->>'submitter_agent_key' IS DISTINCT FROM 'review-qa-worker' THEN
    RAISE EXCEPTION 'return-for-revision did not requeue to the verified submitter';
  END IF;

  result_return_replay := public.agent_review_submitted_task(
    'REVIEW-QA-RETURN','62000000-0000-4000-8000-000000000001',
    'return_for_revision','Falta evidencia reproducible y capturas de prueba.',
    '60000000-0000-4000-8000-000000000022'
  );
  IF result_return_replay IS DISTINCT FROM result_return THEN
    RAISE EXCEPTION 'same request id did not replay the same review response';
  END IF;

  BEGIN
    PERFORM public.agent_review_submitted_task(
      'REVIEW-QA-RETURN','62000000-0000-4000-8000-000000000001',
      'return_for_revision','Different reason with same request id',
      '60000000-0000-4000-8000-000000000022'
    );
    RAISE EXCEPTION 'idempotency payload conflict was accepted';
  EXCEPTION WHEN SQLSTATE '22023' THEN
    NULL;
  END;

  result_accept := public.agent_review_submitted_task(
    'REVIEW-QA-ACCEPT','62000000-0000-4000-8000-000000000002',
    'accept',NULL,'60000000-0000-4000-8000-000000000023'
  );
  IF result_accept->>'status' IS DISTINCT FROM 'completed'
     OR result_accept->>'integrity_level' IS DISTINCT FROM 'legacy_sequence_only' THEN
    RAISE EXCEPTION 'acceptance did not complete the verified submitted batch';
  END IF;
END;
$$;

SELECT set_config('request.jwt.claim.sub','60000000-0000-4000-8000-000000000002',true);
DO $$
DECLARE
  claimable jsonb;
BEGIN
  BEGIN
    PERFORM public.agent_list_submitted_tasks(50);
    RAISE EXCEPTION 'worker read review queue';
  EXCEPTION WHEN SQLSTATE '42501' THEN
    NULL;
  END;

  BEGIN
    PERFORM public.agent_read_report_batch(
      'REVIEW-QA-RETURN','62000000-0000-4000-8000-000000000001'
    );
    RAISE EXCEPTION 'worker read review report';
  EXCEPTION WHEN SQLSTATE '42501' THEN
    NULL;
  END;

  BEGIN
    PERFORM public.agent_review_submitted_task(
      'REVIEW-QA-INCOMPLETE','62000000-0000-4000-8000-000000000003',
      'accept',NULL,'60000000-0000-4000-8000-000000000031'
    );
    RAISE EXCEPTION 'worker made review decision';
  EXCEPTION WHEN SQLSTATE '42501' THEN
    NULL;
  END;

  claimable := public.agent_list_claimable_tasks(50);
  IF NOT (claimable @> '[{"task_id":"REVIEW-QA-RETURN"}]'::jsonb) THEN
    RAISE EXCEPTION 'returned task was not claimable by the verified submitter';
  END IF;
  IF claimable @> '[{"task_id":"REVIEW-QA-CHILD-RETURN"}]'::jsonb THEN
    RAISE EXCEPTION 'returning a task incorrectly unlocked its dependent child';
  END IF;
  IF NOT (claimable @> '[{"task_id":"REVIEW-QA-CHILD-ACCEPT"}]'::jsonb) THEN
    RAISE EXCEPTION 'acceptance did not unlock its dependent child';
  END IF;
END;
$$;

SELECT set_config('request.jwt.claim.sub','60000000-0000-4000-8000-000000000003',true);
DO $$
BEGIN
  BEGIN
    PERFORM public.agent_list_submitted_tasks(50);
    RAISE EXCEPTION 'observer read review queue';
  EXCEPTION WHEN SQLSTATE '42501' THEN
    NULL;
  END;
END;
$$;

RESET ROLE;
DO $$
DECLARE
  t_return private.agent_continuity_tasks%ROWTYPE;
  t_accept private.agent_continuity_tasks%ROWTYPE;
  t_incomplete private.agent_continuity_tasks%ROWTYPE;
  t_self private.agent_continuity_tasks%ROWTYPE;
  count_report_chunks integer;
BEGIN
  SELECT * INTO t_return FROM private.agent_continuity_tasks
  WHERE project_key='scrapercreator' AND task_id='REVIEW-QA-RETURN';
  IF t_return.status IS DISTINCT FROM 'queued'
     OR t_return.assigned_agent_key IS DISTINCT FROM 'review-qa-worker'
     OR t_return.metadata->'review'->>'decision' IS DISTINCT FROM 'returned_for_revision'
     OR t_return.completed_at IS NOT NULL THEN
    RAISE EXCEPTION 'return result was not persisted correctly';
  END IF;

  SELECT * INTO t_accept FROM private.agent_continuity_tasks
  WHERE project_key='scrapercreator' AND task_id='REVIEW-QA-ACCEPT';
  IF t_accept.status IS DISTINCT FROM 'completed'
     OR t_accept.completed_at IS NULL
     OR t_accept.metadata->>'accepted_batch_id' IS DISTINCT FROM '62000000-0000-4000-8000-000000000002'
     OR t_accept.metadata->>'accepted_report_sha256' !~ '^[0-9a-f]{64}$' THEN
    RAISE EXCEPTION 'accept result/hash was not persisted correctly';
  END IF;

  SELECT count(*) INTO count_report_chunks
  FROM private.agent_continuity_events
  WHERE task_id='REVIEW-QA-RETURN' AND tags @> ARRAY['report_chunk']::text[];
  IF count_report_chunks <> 2 THEN
    RAISE EXCEPTION 'review return altered immutable report evidence';
  END IF;

  SELECT * INTO t_incomplete FROM private.agent_continuity_tasks
  WHERE project_key='scrapercreator' AND task_id='REVIEW-QA-INCOMPLETE';
  IF t_incomplete.status IS DISTINCT FROM 'submitted' THEN
    RAISE EXCEPTION 'incomplete report review changed task status';
  END IF;

  SELECT * INTO t_self FROM private.agent_continuity_tasks
  WHERE project_key='scrapercreator' AND task_id='REVIEW-QA-SELF';
  IF t_self.status IS DISTINCT FROM 'submitted'
     OR t_self.metadata ? 'review' THEN
    RAISE EXCEPTION 'coordinator self-review changed task status or metadata';
  END IF;
END;
$$;

ROLLBACK;
SELECT 'PASS: coordinator review queue, report reconstruction, incomplete batch rejection, accept/return, self-review denial, submitter reassignment, idempotency, worker/observer denial and dependency gates' AS result;
