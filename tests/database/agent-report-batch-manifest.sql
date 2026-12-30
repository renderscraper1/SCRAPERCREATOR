-- Durable report-batch manifest contracts.
-- Run after identity, shared-brain, assignment, acceptance, lifecycle,
-- coordinator-review and report-batch-manifest migrations.
-- All QA identities, tasks, manifests, events and write requests are rolled back.
BEGIN;

INSERT INTO auth.users(id) VALUES
  ('70000000-0000-4000-8000-000000000001'),
  ('70000000-0000-4000-8000-000000000002');

SET LOCAL ROLE service_role;

INSERT INTO private.agent_principals(agent_key,display_name,role_key)
VALUES
  ('batch-manifest-qa-worker','Report Manifest QA Worker','worker'),
  ('batch-manifest-qa-coordinator','Report Manifest QA Coordinator','coordinator');

INSERT INTO private.agent_connections(principal_id,auth_user_id,transport_kind,claimed_account_label)
SELECT p.principal_id,x.auth_user_id,'human_operator',x.label
FROM (VALUES
  ('batch-manifest-qa-worker','70000000-0000-4000-8000-000000000001'::uuid,'Manifest Worker QA'),
  ('batch-manifest-qa-coordinator','70000000-0000-4000-8000-000000000002'::uuid,'Manifest Coordinator QA')
) x(agent_key,auth_user_id,label)
JOIN private.agent_principals p ON p.agent_key=x.agent_key;

INSERT INTO private.agent_continuity_state(project_key)
VALUES ('scrapercreator')
ON CONFLICT (project_key) DO NOTHING;

INSERT INTO private.agent_continuity_tasks
(project_key,task_id,title,status,priority,objective,acceptance_gate,next_action,dependencies,source_refs,metadata,assigned_agent_key)
VALUES
('scrapercreator','REPORT-MANIFEST-QA-SUBMIT','Durable manifest submit QA','queued',1,'Test durable report manifest','Must submit only with finalized SHA-256 manifest','Resume browser upload',ARRAY[]::text[],'{}'::jsonb,'{}'::jsonb,'batch-manifest-qa-worker'),
('scrapercreator','REPORT-MANIFEST-QA-ABANDON','Durable manifest abandon QA','queued',2,'Test immutable abandoned report evidence','Abandon preserves report chunk','Abandon draft',ARRAY[]::text[],'{}'::jsonb,'{}'::jsonb,'batch-manifest-qa-worker'),
('scrapercreator','REPORT-MANIFEST-QA-FENCE','Durable manifest lease fencing QA','queued',2,'Test stale lease generations','Old lease must not append','Reclaim and resume',ARRAY[]::text[],'{}'::jsonb,'{}'::jsonb,'batch-manifest-qa-worker');

RESET ROLE;

DO $manifest_acl$
BEGIN
  IF has_function_privilege('anon','public.agent_get_active_report_batch(text,bigint)','EXECUTE')
     OR has_function_privilege('anon','public.agent_start_or_resume_report_batch(text,bigint,uuid,integer,text,text,text,uuid)','EXECUTE')
     OR has_function_privilege('anon','public.agent_append_report_batch_part(text,bigint,uuid,integer,integer,text,uuid)','EXECUTE')
     OR has_function_privilege('anon','public.agent_finalize_report_batch(text,bigint,uuid,uuid)','EXECUTE')
     OR has_function_privilege('anon','public.agent_abandon_report_batch(text,bigint,uuid,uuid)','EXECUTE')
     OR has_function_privilege('anon','private.agent_report_batch_payload(uuid)','EXECUTE') THEN
    RAISE EXCEPTION 'anon must not execute report manifest functions';
  END IF;
  IF NOT has_function_privilege('authenticated','public.agent_get_active_report_batch(text,bigint)','EXECUTE')
     OR NOT has_function_privilege('authenticated','public.agent_start_or_resume_report_batch(text,bigint,uuid,integer,text,text,text,uuid)','EXECUTE')
     OR NOT has_function_privilege('authenticated','public.agent_append_report_batch_part(text,bigint,uuid,integer,integer,text,uuid)','EXECUTE')
     OR NOT has_function_privilege('authenticated','public.agent_finalize_report_batch(text,bigint,uuid,uuid)','EXECUTE')
     OR NOT has_function_privilege('authenticated','public.agent_abandon_report_batch(text,bigint,uuid,uuid)','EXECUTE') THEN
    RAISE EXCEPTION 'authenticated must execute public report manifest RPCs';
  END IF;
  IF has_table_privilege('anon','private.agent_report_batches','SELECT')
     OR has_table_privilege('authenticated','private.agent_report_batches','SELECT')
     OR has_table_privilege('anon','private.agent_report_batch_parts','SELECT')
     OR has_table_privilege('authenticated','private.agent_report_batch_parts','SELECT') THEN
    RAISE EXCEPTION 'client roles must not read private report manifest tables directly';
  END IF;
  IF NOT has_table_privilege('agent_gateway_owner','private.agent_report_batches','SELECT')
     OR NOT has_table_privilege('agent_gateway_owner','private.agent_report_batches','INSERT')
     OR NOT has_table_privilege('agent_gateway_owner','private.agent_report_batch_parts','INSERT') THEN
    RAISE EXCEPTION 'gateway owner is missing required private table grants';
  END IF;
END;
$manifest_acl$;

DO $accepted_evidence_acl$
BEGIN
  IF NOT has_function_privilege('authenticated','public.agent_read_accepted_report_evidence(text,uuid)','EXECUTE')
     OR has_function_privilege('anon','public.agent_read_accepted_report_evidence(text,uuid)','EXECUTE')
     OR has_function_privilege('service_role','public.agent_read_accepted_report_evidence(text,uuid)','EXECUTE') THEN
    RAISE EXCEPTION 'accepted evidence RPC must be executable only by authenticated clients with the required coordinator capability';
  END IF;
END;
$accepted_evidence_acl$;

SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub','70000000-0000-4000-8000-000000000001',true);

DO $manifest_submit$
DECLARE
  claim jsonb;
  lease_generation bigint;
  initial_batch jsonb;
  resumed_batch jsonb;
  part_one jsonb;
  part_one_replay jsonb;
  finalized jsonb;
  repeat_finalize jsonb;
  submitted jsonb;
  expected_hash text;
  expected_report text;
BEGIN
  claim := public.agent_claim_task(
    'REPORT-MANIFEST-QA-SUBMIT','70000000-0000-4000-8000-000000000011'
  );
  IF claim->>'claimed' IS DISTINCT FROM 'true' THEN
    RAISE EXCEPTION 'worker could not claim the manifest submission fixture: %',claim;
  END IF;
  lease_generation := (claim->>'lease_generation')::bigint;

  initial_batch := public.agent_get_active_report_batch(
    'REPORT-MANIFEST-QA-SUBMIT',lease_generation
  );
  IF initial_batch->>'found' IS DISTINCT FROM 'false' THEN
    RAISE EXCEPTION 'new lease unexpectedly has an active report manifest';
  END IF;

  initial_batch := public.agent_start_or_resume_report_batch(
    'REPORT-MANIFEST-QA-SUBMIT',lease_generation,
    '71000000-0000-4000-8000-000000000001',3,
    'Reporte QA con partes y hash','Solicitar revisión al coordinador','submitted',
    '70000000-0000-4000-8000-000000000012'
  );
  IF initial_batch->>'status' IS DISTINCT FROM 'receiving'
     OR initial_batch->>'expected_parts' IS DISTINCT FROM '3'
     OR initial_batch->>'part_count' IS DISTINCT FROM '0' THEN
    RAISE EXCEPTION 'manifest did not start in receiving state: %',initial_batch;
  END IF;

  resumed_batch := public.agent_get_active_report_batch(
    'REPORT-MANIFEST-QA-SUBMIT',lease_generation
  );
  IF resumed_batch->>'batch_id' IS DISTINCT FROM '71000000-0000-4000-8000-000000000001'
     OR resumed_batch->>'status' IS DISTINCT FROM 'receiving'
     OR resumed_batch->>'lease_generation' IS DISTINCT FROM lease_generation::text THEN
    RAISE EXCEPTION 'receiving manifest was not recoverable from server state: %',resumed_batch;
  END IF;

  resumed_batch := public.agent_start_or_resume_report_batch(
    'REPORT-MANIFEST-QA-SUBMIT',lease_generation,
    '71000000-0000-4000-8000-000000000099',3,
    'Reporte QA con partes y hash','Solicitar revisión al coordinador','submitted',
    '70000000-0000-4000-8000-000000000025'
  );
  IF resumed_batch->>'batch_id' IS DISTINCT FROM '71000000-0000-4000-8000-000000000001'
     OR resumed_batch->>'status' IS DISTINCT FROM 'receiving' THEN
    RAISE EXCEPTION 'start_or_resume did not return the existing immutable manifest';
  END IF;

  part_one := public.agent_append_report_batch_part(
    'REPORT-MANIFEST-QA-SUBMIT',lease_generation,
    '71000000-0000-4000-8000-000000000001',
    1,3,'Parte uno: Ñandú 🧪',
    '70000000-0000-4000-8000-000000000013'
  );
  IF part_one->>'saved' IS DISTINCT FROM 'true'
     OR part_one->>'replayed_part' IS DISTINCT FROM 'false'
     OR part_one->>'part_sha256' !~ '^[0-9a-f]{64}$' THEN
    RAISE EXCEPTION 'first report part was not stored with server hash: %',part_one;
  END IF;

  part_one_replay := public.agent_append_report_batch_part(
    'REPORT-MANIFEST-QA-SUBMIT',lease_generation,
    '71000000-0000-4000-8000-000000000001',
    1,3,'Parte uno: Ñandú 🧪',
    '70000000-0000-4000-8000-000000000014'
  );
  IF part_one_replay->>'replayed_part' IS DISTINCT FROM 'true'
     OR part_one_replay->>'event_id' IS DISTINCT FROM part_one->>'event_id' THEN
    RAISE EXCEPTION 'same part replay created a second event: %',part_one_replay;
  END IF;

  part_one_replay := public.agent_append_report_batch_part(
    'REPORT-MANIFEST-QA-SUBMIT',lease_generation,
    '71000000-0000-4000-8000-000000000001',
    1,3,'Parte uno: Ñandú 🧪',
    '70000000-0000-4000-8000-000000000013'
  );
  IF part_one_replay->>'event_id' IS DISTINCT FROM part_one->>'event_id' THEN
    RAISE EXCEPTION 'same request id did not replay original append result';
  END IF;

  resumed_batch := public.agent_get_active_report_batch(
    'REPORT-MANIFEST-QA-SUBMIT',lease_generation
  );
  IF resumed_batch->>'part_count' IS DISTINCT FROM '1'
     OR jsonb_array_length(resumed_batch->'parts') <> 1
     OR resumed_batch->'parts'->0->>'part_sha256' IS DISTINCT FROM part_one->>'part_sha256' THEN
    RAISE EXCEPTION 'active manifest did not expose persisted part and hash: %',resumed_batch;
  END IF;

  BEGIN
    PERFORM public.agent_append_report_batch_part(
      'REPORT-MANIFEST-QA-SUBMIT',lease_generation,
      '71000000-0000-4000-8000-000000000001',
      1,3,'Contenido distinto no permitido',
      '70000000-0000-4000-8000-000000000015'
    );
    RAISE EXCEPTION 'different content reused an existing part index';
  EXCEPTION WHEN SQLSTATE '22023' THEN
    NULL;
  END;

  BEGIN
    PERFORM public.agent_append_report_batch_part(
      'REPORT-MANIFEST-QA-SUBMIT',lease_generation,
      '71000000-0000-4000-8000-000000000001',
      2,3,repeat('x',8001),
      '70000000-0000-4000-8000-000000000016'
    );
    RAISE EXCEPTION 'oversized report part was accepted';
  EXCEPTION WHEN SQLSTATE '22023' THEN
    NULL;
  END;

  BEGIN
    PERFORM public.agent_finalize_report_batch(
      'REPORT-MANIFEST-QA-SUBMIT',lease_generation,
      '71000000-0000-4000-8000-000000000001',
      '70000000-0000-4000-8000-000000000017'
    );
    RAISE EXCEPTION 'incomplete report manifest was finalized';
  EXCEPTION WHEN SQLSTATE '22023' THEN
    NULL;
  END;

  BEGIN
    PERFORM public.agent_update_task_status(
      'REPORT-MANIFEST-QA-SUBMIT','submitted',NULL,lease_generation,
      '70000000-0000-4000-8000-000000000018'
    );
    RAISE EXCEPTION 'task submitted while its report manifest was incomplete';
  EXCEPTION WHEN SQLSTATE '55000' THEN
    NULL;
  END;

  PERFORM public.agent_append_report_batch_part(
    'REPORT-MANIFEST-QA-SUBMIT',lease_generation,
    '71000000-0000-4000-8000-000000000001',
    2,3,'Parte dos: evidencia y lectura de vuelta',
    '70000000-0000-4000-8000-000000000019'
  );
  PERFORM public.agent_append_report_batch_part(
    'REPORT-MANIFEST-QA-SUBMIT',lease_generation,
    '71000000-0000-4000-8000-000000000001',
    3,3,'Parte tres: cierre 🟢',
    '70000000-0000-4000-8000-000000000020'
  );

  expected_report := 'Parte uno: Ñandú 🧪Parte dos: evidencia y lectura de vueltaParte tres: cierre 🟢';
  -- Independently precomputed SHA-256 of the exact UTF-8 report above.
  expected_hash := '0b06b73651d7bff51e22f55da069a6a303166a7f53c700cfd3e22f78d7e68c84';
  finalized := public.agent_finalize_report_batch(
    'REPORT-MANIFEST-QA-SUBMIT',lease_generation,
    '71000000-0000-4000-8000-000000000001',
    '70000000-0000-4000-8000-000000000021'
  );
  IF finalized->>'status' IS DISTINCT FROM 'complete'
     OR finalized->>'integrity_level' IS DISTINCT FROM 'sha256_verified'
     OR finalized->>'total_sha256' IS DISTINCT FROM expected_hash
     OR finalized->>'part_count' IS DISTINCT FROM '3' THEN
    RAISE EXCEPTION 'finalized report digest/manifest is wrong: % expected %',finalized,expected_hash;
  END IF;

  repeat_finalize := public.agent_finalize_report_batch(
    'REPORT-MANIFEST-QA-SUBMIT',lease_generation,
    '71000000-0000-4000-8000-000000000001',
    '70000000-0000-4000-8000-000000000022'
  );
  IF repeat_finalize->>'status' IS DISTINCT FROM 'complete'
     OR repeat_finalize->>'total_sha256' IS DISTINCT FROM expected_hash THEN
    RAISE EXCEPTION 'repeat finalize did not verify the stored completed digest';
  END IF;

  submitted := public.agent_update_task_status(
    'REPORT-MANIFEST-QA-SUBMIT','submitted',NULL,lease_generation,
    '70000000-0000-4000-8000-000000000023'
  );
  IF submitted->>'status' IS DISTINCT FROM 'submitted'
     OR submitted->>'report_sha256' IS DISTINCT FROM expected_hash THEN
    RAISE EXCEPTION 'task submission was not bound to verified manifest: %',submitted;
  END IF;
END;
$manifest_submit$;

RESET ROLE;
DO $manifest_submit_readback$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM private.agent_report_batches
    WHERE batch_id='71000000-0000-4000-8000-000000000001'
      AND status='submitted'
      AND total_sha256=encode(extensions.digest(convert_to('Parte uno: Ñandú 🧪Parte dos: evidencia y lectura de vueltaParte tres: cierre 🟢','UTF8'),'sha256'),'hex')
      AND part_count=3
  ) THEN
    RAISE EXCEPTION 'submitted manifest did not persist exact digest and state';
  END IF;
  IF (SELECT count(*) FROM private.agent_report_batch_parts
      WHERE batch_id='71000000-0000-4000-8000-000000000001') <> 3 THEN
    RAISE EXCEPTION 'manifest parts were not persisted exactly once';
  END IF;
  IF (SELECT status FROM private.agent_continuity_tasks
      WHERE project_key='scrapercreator' AND task_id='REPORT-MANIFEST-QA-SUBMIT') <> 'submitted' THEN
    RAISE EXCEPTION 'task did not enter submitted after manifest finalization';
  END IF;
END;
$manifest_submit_readback$;

SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub','70000000-0000-4000-8000-000000000002',true);

DO $manifest_coordinator_review$
DECLARE
  visible_batch jsonb;
  review_result jsonb;
  expected_report text := 'Parte uno: Ñandú 🧪Parte dos: evidencia y lectura de vueltaParte tres: cierre 🟢';
  expected_hash text;
BEGIN
  -- Independently precomputed SHA-256 of the exact UTF-8 report above.
  expected_hash := '0b06b73651d7bff51e22f55da069a6a303166a7f53c700cfd3e22f78d7e68c84';
  visible_batch := public.agent_read_report_batch(
    'REPORT-MANIFEST-QA-SUBMIT','71000000-0000-4000-8000-000000000001'
  );
  IF visible_batch->>'report' IS DISTINCT FROM expected_report
     OR visible_batch->>'integrity_level' IS DISTINCT FROM 'sha256_verified'
     OR visible_batch->>'sha256' IS DISTINCT FROM expected_hash THEN
    RAISE EXCEPTION 'coordinator review reader did not verify the durable report manifest';
  END IF;

  review_result := public.agent_review_submitted_task(
    'REPORT-MANIFEST-QA-SUBMIT','71000000-0000-4000-8000-000000000001',
    'accept',NULL,'70000000-0000-4000-8000-000000000024'
  );
  IF review_result->>'status' IS DISTINCT FROM 'completed'
     OR review_result->>'integrity_level' IS DISTINCT FROM 'sha256_verified'
     OR review_result->>'report_sha256' IS DISTINCT FROM expected_hash THEN
    RAISE EXCEPTION 'coordinator review did not accept the manifest-backed report: %',review_result;
  END IF;
END;
$manifest_coordinator_review$;

RESET ROLE;
DO $manifest_review_readback$
BEGIN
  IF (SELECT status FROM private.agent_continuity_tasks
      WHERE project_key='scrapercreator' AND task_id='REPORT-MANIFEST-QA-SUBMIT') <> 'completed' THEN
    RAISE EXCEPTION 'coordinator did not persist report acceptance';
  END IF;
  IF (SELECT metadata->>'accepted_report_sha256' FROM private.agent_continuity_tasks
      WHERE project_key='scrapercreator' AND task_id='REPORT-MANIFEST-QA-SUBMIT')
     <> encode(extensions.digest(convert_to('Parte uno: Ñandú 🧪Parte dos: evidencia y lectura de vueltaParte tres: cierre 🟢','UTF8'),'sha256'),'hex') THEN
    RAISE EXCEPTION 'accepted manifest digest was not persisted on task metadata';
  END IF;
END;
$manifest_review_readback$;

SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub','70000000-0000-4000-8000-000000000002',true);

DO $manifest_accepted_evidence$
DECLARE
  task_readback jsonb;
  evidence jsonb;
  review_event jsonb;
BEGIN
  task_readback := public.agent_read_task('REPORT-MANIFEST-QA-SUBMIT');
  evidence := public.agent_read_accepted_report_evidence(
    'REPORT-MANIFEST-QA-SUBMIT','71000000-0000-4000-8000-000000000001'
  );
  IF task_readback->>'status' IS DISTINCT FROM 'completed'
     OR evidence->>'found' IS DISTINCT FROM 'true'
     OR evidence->>'accepted' IS DISTINCT FROM 'true'
     OR evidence->>'decision' IS DISTINCT FROM 'accept'
     OR evidence->>'task_status' IS DISTINCT FROM 'completed'
     OR evidence->>'batch_status' IS DISTINCT FROM 'submitted'
     OR evidence->>'integrity_level' IS DISTINCT FROM 'sha256_verified'
     OR evidence->>'sha256' IS DISTINCT FROM evidence->>'expected_sha256'
     OR evidence->>'sha256' IS DISTINCT FROM '0b06b73651d7bff51e22f55da069a6a303166a7f53c700cfd3e22f78d7e68c84' THEN
    RAISE EXCEPTION 'accepted metadata RPC did not verify task, manifest and exact digest: %', evidence;
  END IF;
  IF evidence ? 'report' OR evidence ? 'parts' THEN
    RAISE EXCEPTION 'accepted metadata RPC must never return report text or report parts';
  END IF;

  review_event := public.agent_read_event((evidence->>'review_event_id')::uuid);
  IF review_event->>'event_type' IS DISTINCT FROM 'decision'
     OR review_event->>'task_id' IS DISTINCT FROM 'REPORT-MANIFEST-QA-SUBMIT'
     OR review_event->'details'->>'decision' IS DISTINCT FROM 'accept'
     OR review_event->'details'->>'report_batch_id' IS DISTINCT FROM '71000000-0000-4000-8000-000000000001'
     OR review_event->'details'->>'report_sha256' IS DISTINCT FROM evidence->>'sha256'
     OR review_event->'details'->>'reviewer_principal_id' IS DISTINCT FROM evidence->>'reviewer_principal_id'
     OR review_event->'details'->>'reviewer_connection_id' IS DISTINCT FROM evidence->>'reviewer_connection_id'
     OR review_event->'details'->>'reviewed_at' IS DISTINCT FROM evidence->>'reviewed_at' THEN
    RAISE EXCEPTION 'accepted report evidence does not match its authenticated review event';
  END IF;

  BEGIN
    PERFORM public.agent_read_accepted_report_evidence(
      'REPORT-MANIFEST-QA-ABANDON','71000000-0000-4000-8000-000000000001'
    );
    RAISE EXCEPTION 'unaccepted task unexpectedly returned accepted report evidence';
  EXCEPTION WHEN SQLSTATE '55000' THEN
    NULL;
  END;
END;
$manifest_accepted_evidence$;

RESET ROLE;

SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub','70000000-0000-4000-8000-000000000001',true);

DO $manifest_abandon$
DECLARE
  claim jsonb;
  generation bigint;
  abandoned jsonb;
BEGIN
  claim := public.agent_claim_task(
    'REPORT-MANIFEST-QA-ABANDON','70000000-0000-4000-8000-000000000031'
  );
  generation := (claim->>'lease_generation')::bigint;
  PERFORM public.agent_start_or_resume_report_batch(
    'REPORT-MANIFEST-QA-ABANDON',generation,
    '71000000-0000-4000-8000-000000000002',2,
    'Abandon QA','Abandon with evidence preserved','submitted',
    '70000000-0000-4000-8000-000000000032'
  );
  PERFORM public.agent_append_report_batch_part(
    'REPORT-MANIFEST-QA-ABANDON',generation,
    '71000000-0000-4000-8000-000000000002',
    1,2,'Abandon this saved fragment',
    '70000000-0000-4000-8000-000000000033'
  );
  abandoned := public.agent_abandon_report_batch(
    'REPORT-MANIFEST-QA-ABANDON',generation,
    '71000000-0000-4000-8000-000000000002',
    '70000000-0000-4000-8000-000000000034'
  );
  IF abandoned->>'abandoned' IS DISTINCT FROM 'true'
     OR abandoned->>'preserved_parts' IS DISTINCT FROM '1' THEN
    RAISE EXCEPTION 'abandon did not report preserved fragment count';
  END IF;
END;
$manifest_abandon$;

RESET ROLE;
DO $manifest_abandon_readback$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM private.agent_report_batches
    WHERE batch_id='71000000-0000-4000-8000-000000000002'
      AND status='abandoned' AND part_count=1
  ) THEN
    RAISE EXCEPTION 'abandoned manifest state or saved part count was lost';
  END IF;
  IF (SELECT count(*) FROM private.agent_continuity_events
      WHERE task_id='REPORT-MANIFEST-QA-ABANDON'
        AND tags @> ARRAY['durable_manifest_v1']) <> 1 THEN
    RAISE EXCEPTION 'abandon deleted or altered append-only report event evidence';
  END IF;
END;
$manifest_abandon_readback$;

SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub','70000000-0000-4000-8000-000000000001',true);

DO $manifest_fencing_start$
DECLARE
  claim jsonb;
  generation bigint;
BEGIN
  claim := public.agent_claim_task(
    'REPORT-MANIFEST-QA-FENCE','70000000-0000-4000-8000-000000000041'
  );
  generation := (claim->>'lease_generation')::bigint;
  PERFORM public.agent_start_or_resume_report_batch(
    'REPORT-MANIFEST-QA-FENCE',generation,
    '71000000-0000-4000-8000-000000000003',2,
    'Fence old batch','Reclaim old generation','submitted',
    '70000000-0000-4000-8000-000000000042'
  );
  PERFORM public.agent_append_report_batch_part(
    'REPORT-MANIFEST-QA-FENCE',generation,
    '71000000-0000-4000-8000-000000000003',
    1,2,'Saved before lease reclaim',
    '70000000-0000-4000-8000-000000000043'
  );
END;
$manifest_fencing_start$;

RESET ROLE;
UPDATE private.agent_task_leases
SET heartbeat_at=clock_timestamp()-interval '2 minutes',
    expires_at=clock_timestamp()-interval '1 minute'
WHERE project_key='scrapercreator'
  AND task_id='REPORT-MANIFEST-QA-FENCE';

SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub','70000000-0000-4000-8000-000000000001',true);

DO $manifest_fencing_reclaim$
DECLARE
  reclaimed jsonb;
  new_generation bigint;
  current_batch jsonb;
BEGIN
  reclaimed := public.agent_claim_task(
    'REPORT-MANIFEST-QA-FENCE','70000000-0000-4000-8000-000000000044'
  );
  new_generation := (reclaimed->>'lease_generation')::bigint;
  IF new_generation <> 2 THEN
    RAISE EXCEPTION 'lease reclaim did not increment fencing generation: %',reclaimed;
  END IF;

  BEGIN
    PERFORM public.agent_append_report_batch_part(
      'REPORT-MANIFEST-QA-FENCE',1,
      '71000000-0000-4000-8000-000000000003',
      2,2,'Stale generation must fail',
      '70000000-0000-4000-8000-000000000045'
    );
    RAISE EXCEPTION 'stale lease generation appended report part';
  EXCEPTION WHEN SQLSTATE '55000' THEN
    NULL;
  END;

  current_batch := public.agent_start_or_resume_report_batch(
    'REPORT-MANIFEST-QA-FENCE',new_generation,
    '71000000-0000-4000-8000-000000000004',2,
    'New generation batch','Continue with new lease','submitted',
    '70000000-0000-4000-8000-000000000046'
  );
  IF current_batch->>'batch_id' IS DISTINCT FROM '71000000-0000-4000-8000-000000000004'
     OR current_batch->>'status' IS DISTINCT FROM 'receiving' THEN
    RAISE EXCEPTION 'new lease could not create replacement receiving manifest: %',current_batch;
  END IF;
END;
$manifest_fencing_reclaim$;

RESET ROLE;
DO $manifest_fencing_readback$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM private.agent_report_batches
    WHERE batch_id='71000000-0000-4000-8000-000000000003'
      AND status='abandoned' AND part_count=1
  ) THEN
    RAISE EXCEPTION 'lease reclaim did not preserve and abandon stale receiving manifest';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM private.agent_report_batches
    WHERE batch_id='71000000-0000-4000-8000-000000000004'
      AND status='receiving' AND lease_generation=2
  ) THEN
    RAISE EXCEPTION 'new fencing generation does not own replacement manifest';
  END IF;
  IF (SELECT count(*) FROM private.agent_continuity_events
      WHERE task_id='REPORT-MANIFEST-QA-FENCE'
        AND tags @> ARRAY['durable_manifest_v1']) <> 1 THEN
    RAISE EXCEPTION 'stale manifest report event was deleted';
  END IF;
END;
$manifest_fencing_readback$;

SET LOCAL ROLE anon;
DO $manifest_anon$
BEGIN
  BEGIN
    PERFORM public.agent_get_active_report_batch('REPORT-MANIFEST-QA-SUBMIT',1);
    RAISE EXCEPTION 'anon executed report manifest RPC';
  EXCEPTION WHEN insufficient_privilege THEN
    NULL;
  END;
END;
$manifest_anon$;

ROLLBACK;
SELECT 'PASS: durable manifest create/resume, server part hashes, UTF-8 total digest, replay/conflict, oversized/missing part rejection, submit gating, coordinator read/accept, abandon evidence retention, lease generation fencing, replacement manifest, private ACL and RLS' AS result;
