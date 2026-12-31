\set ON_ERROR_STOP on

-- Disposable PostgreSQL 17 fixture for SCRAPERCREATOR WP-01 / WP-02.
-- Synthetic identities only. This file never connects to Supabase.
CREATE SCHEMA IF NOT EXISTS private;
CREATE SCHEMA IF NOT EXISTS extensions;
CREATE EXTENSION IF NOT EXISTS pgcrypto WITH SCHEMA extensions;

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
DO $roles$
BEGIN
  CREATE ROLE service_role NOLOGIN BYPASSRLS;
EXCEPTION WHEN duplicate_object THEN NULL;
END;
$roles$;
DO $roles$
BEGIN
  CREATE ROLE agent_gateway_owner NOLOGIN;
EXCEPTION WHEN duplicate_object THEN NULL;
END;
$roles$;

-- Minimal Bridge table shapes: columns used by the actual reviewer, queue and lease helper.
CREATE TABLE private.agent_continuity_tasks (
  project_key text NOT NULL,
  task_id text NOT NULL,
  title text NOT NULL,
  status text NOT NULL DEFAULT 'queued',
  priority smallint NOT NULL DEFAULT 3,
  objective text NOT NULL DEFAULT '',
  acceptance_gate text NOT NULL DEFAULT '',
  next_action text NOT NULL DEFAULT '',
  blocker text,
  dependencies text[] NOT NULL DEFAULT ARRAY[]::text[],
  source_refs jsonb NOT NULL DEFAULT '{}'::jsonb,
  metadata jsonb NOT NULL DEFAULT '{}'::jsonb,
  started_at timestamptz,
  completed_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  assigned_agent_key text,
  PRIMARY KEY (project_key, task_id)
);

CREATE TABLE private.agent_task_leases (
  project_key text NOT NULL,
  task_id text NOT NULL,
  connection_id uuid NOT NULL,
  lease_generation bigint NOT NULL DEFAULT 1,
  claimed_at timestamptz NOT NULL DEFAULT now(),
  heartbeat_at timestamptz NOT NULL DEFAULT now(),
  expires_at timestamptz NOT NULL,
  released_at timestamptz,
  PRIMARY KEY (project_key, task_id, connection_id, lease_generation)
);

CREATE TABLE private.agent_principals (
  principal_id uuid PRIMARY KEY,
  agent_key text NOT NULL,
  display_name text NOT NULL,
  role_key text NOT NULL,
  status text NOT NULL DEFAULT 'active',
  description text NOT NULL DEFAULT '',
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE private.agent_connections (
  connection_id uuid PRIMARY KEY,
  principal_id uuid NOT NULL REFERENCES private.agent_principals(principal_id),
  auth_user_id uuid,
  transport_kind text NOT NULL,
  claimed_account_label text,
  provider_issuer text,
  provider_subject text,
  provider_verified_at timestamptz,
  status text NOT NULL DEFAULT 'active',
  created_at timestamptz NOT NULL DEFAULT now(),
  last_seen_at timestamptz,
  revoked_at timestamptz
);

CREATE TABLE private.agent_activity_log (
  activity_id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  principal_id uuid NOT NULL,
  connection_id uuid NOT NULL,
  transport_kind text NOT NULL,
  action text NOT NULL,
  project_key text NOT NULL,
  task_id text,
  request_id uuid,
  outcome text NOT NULL,
  payload_sha256 text,
  details jsonb NOT NULL DEFAULT '{}'::jsonb,
  source_refs jsonb NOT NULL DEFAULT '{}'::jsonb,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE private.agent_continuity_events (
  event_id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  project_key text NOT NULL,
  task_id text,
  event_type text NOT NULL,
  importance text NOT NULL DEFAULT 'normal',
  summary text NOT NULL,
  details jsonb NOT NULL DEFAULT '{}'::jsonb,
  source_refs jsonb NOT NULL DEFAULT '{}'::jsonb,
  tags text[] NOT NULL DEFAULT ARRAY[]::text[],
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE private.agent_continuity_state (
  project_key text PRIMARY KEY,
  protocol_version smallint NOT NULL DEFAULT 1,
  bootstrap_payload jsonb NOT NULL DEFAULT '{}'::jsonb,
  last_session_started_at timestamptz,
  last_checkpoint_at timestamptz,
  last_event_id uuid,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE private.agent_report_batches (
  batch_id uuid PRIMARY KEY,
  project_key text NOT NULL DEFAULT 'scrapercreator',
  task_id text NOT NULL,
  principal_id uuid NOT NULL,
  connection_id uuid NOT NULL,
  lease_generation bigint NOT NULL,
  expected_parts smallint NOT NULL,
  summary text NOT NULL DEFAULT '',
  next_action text NOT NULL DEFAULT '',
  target_status text NOT NULL,
  status text NOT NULL DEFAULT 'receiving',
  part_count smallint NOT NULL DEFAULT 0,
  total_bytes integer NOT NULL DEFAULT 0,
  total_chars integer,
  total_sha256 text,
  created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  updated_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  completed_at timestamptz,
  submitted_at timestamptz,
  abandoned_at timestamptz
);

CREATE TABLE private.agent_report_batch_parts (
  batch_id uuid NOT NULL REFERENCES private.agent_report_batches(batch_id),
  part_number smallint NOT NULL,
  parts_total smallint NOT NULL,
  event_id uuid NOT NULL REFERENCES private.agent_continuity_events(event_id),
  part_bytes integer NOT NULL,
  part_sha256 text NOT NULL,
  created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  PRIMARY KEY (batch_id, part_number)
);

-- Only the Bridge auth/idempotency boundary is stubbed. Actor comes from a test-only GUC.
CREATE OR REPLACE FUNCTION private.agent_require_capability(p_capability text)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SET search_path TO 'pg_catalog', 'private'
AS $function$
DECLARE
  v_actor jsonb;
BEGIN
  v_actor := nullif(current_setting('test.actor', true), '')::jsonb;
  IF v_actor IS NULL OR v_actor->>'principal_id' IS NULL OR v_actor->>'connection_id' IS NULL THEN
    RAISE EXCEPTION 'test actor is not configured' USING ERRCODE = '42501';
  END IF;
  IF p_capability IN ('task.review.decide', 'task.status.accept', 'task.review.read')
     AND v_actor->>'role_key' IS DISTINCT FROM 'coordinator' THEN
    RAISE EXCEPTION 'coordinator role required for %', p_capability USING ERRCODE = '42501';
  END IF;
  RETURN v_actor;
END;
$function$;

CREATE OR REPLACE FUNCTION private.agent_begin_write_request(
  p_connection_id uuid, p_request_id uuid, p_action text, p_payload jsonb
)
RETURNS jsonb
LANGUAGE sql
STABLE
SET search_path TO 'pg_catalog', 'private'
AS $function$
  SELECT NULL::jsonb;
$function$;

CREATE OR REPLACE FUNCTION private.agent_complete_write_request(
  p_connection_id uuid, p_request_id uuid, p_response jsonb
)
RETURNS void
LANGUAGE plpgsql
SET search_path TO 'pg_catalog', 'private'
AS $function$
BEGIN
  RETURN;
END;
$function$;

-- Test double for the separate reconstruction dependency. It uses real persisted
-- part/event rows and computes SHA-256; it is not a replacement for production helper testing.
CREATE OR REPLACE FUNCTION private.agent_reconstruct_report_batch(
  p_task_id text, p_report_batch_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'private'
AS $function$
DECLARE
  v_manifest private.agent_report_batches%ROWTYPE;
  v_report text;
  v_count integer;
  v_distinct integer;
  v_bad integer;
  v_hash text;
  v_bytes integer;
  v_chars integer;
BEGIN
  SELECT * INTO v_manifest
  FROM private.agent_report_batches b
  WHERE b.project_key='scrapercreator'
    AND b.task_id=p_task_id
    AND b.batch_id=p_report_batch_id;
  IF NOT FOUND OR v_manifest.status IS DISTINCT FROM 'submitted' THEN
    RETURN jsonb_build_object('found', false);
  END IF;

  SELECT count(*)::integer,
         count(DISTINCT p.part_number)::integer,
         count(*) FILTER (
           WHERE p.parts_total IS DISTINCT FROM v_manifest.expected_parts
              OR p.part_bytes IS DISTINCT FROM octet_length(e.details->>'report')
              OR p.part_sha256 IS DISTINCT FROM encode(
                   extensions.digest(convert_to(e.details->>'report','UTF8'),'sha256'),'hex'
                 )
              OR e.details->>'report_sha256' IS DISTINCT FROM p.part_sha256
              OR e.details->>'report_part' IS DISTINCT FROM p.part_number::text
              OR e.details->>'report_parts_total' IS DISTINCT FROM p.parts_total::text
              OR jsonb_typeof(e.details->'report') IS DISTINCT FROM 'string'
         )::integer,
         string_agg(e.details->>'report', '' ORDER BY p.part_number)
    INTO v_count, v_distinct, v_bad, v_report
  FROM private.agent_report_batch_parts p
  JOIN private.agent_continuity_events e ON e.event_id=p.event_id
  WHERE p.batch_id=p_report_batch_id;

  v_bytes := octet_length(v_report);
  v_chars := char_length(v_report);
  v_hash := encode(extensions.digest(convert_to(v_report,'UTF8'),'sha256'),'hex');
  IF v_count <> v_manifest.expected_parts
     OR v_distinct <> v_manifest.expected_parts
     OR v_bad <> 0
     OR v_count <> v_manifest.part_count
     OR v_bytes <> v_manifest.total_bytes
     OR v_chars IS DISTINCT FROM v_manifest.total_chars
     OR v_hash IS DISTINCT FROM v_manifest.total_sha256 THEN
    RAISE EXCEPTION 'stored report manifest or SHA-256 verification failed' USING ERRCODE='22023';
  END IF;
  RETURN jsonb_build_object(
    'found', true, 'task_id', p_task_id, 'report_batch_id', p_report_batch_id,
    'part_count', v_count, 'report_chars', v_chars, 'report_bytes', v_bytes,
    'sha256', v_hash, 'expected_sha256', v_manifest.total_sha256,
    'integrity_level', 'sha256_verified', 'report', v_report
  );
END;
$function$;

-- WP-02 proposed helper. This is the actual function under test: task row first, lease row second.
CREATE OR REPLACE FUNCTION private.agent_assert_task_lease(
  p_task_id text, p_lease_generation bigint, p_connection_id uuid
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'private'
AS $function$
BEGIN
  IF nullif(btrim(p_task_id), '') IS NULL
     OR p_lease_generation IS NULL
     OR p_lease_generation <= 0
     OR p_connection_id IS NULL THEN
    RAISE EXCEPTION 'task_id, positive lease_generation and authenticated connection are required'
      USING ERRCODE = '22023';
  END IF;

  PERFORM 1
  FROM private.agent_continuity_tasks AS t
  WHERE t.project_key = 'scrapercreator'
    AND t.task_id = p_task_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'task was not found' USING ERRCODE = 'P0002';
  END IF;

  PERFORM 1
  FROM private.agent_task_leases AS l
  WHERE l.project_key = 'scrapercreator'
    AND l.task_id = p_task_id
    AND l.connection_id = p_connection_id
    AND l.lease_generation = p_lease_generation
    AND l.released_at IS NULL
    AND l.expires_at > clock_timestamp()
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'task lease is absent, expired, released or fenced by a newer owner'
      USING ERRCODE = '55000';
  END IF;
END;
$function$;

-- WP-01 actual reviewer function body with exact activity -> event -> manifest binding.
CREATE OR REPLACE FUNCTION public.agent_review_submitted_task(
  p_task_id text,
  p_report_batch_id uuid,
  p_decision text,
  p_reason text,
  p_request_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'private'
AS $function$
DECLARE
  v_actor jsonb;
  v_connection_id uuid;
  v_payload jsonb;
  v_replay jsonb;
  v_task private.agent_continuity_tasks%ROWTYPE;
  v_batch jsonb;
  v_submit record;
  v_submit_event private.agent_continuity_events%ROWTYPE;
  v_submit_connection private.agent_connections%ROWTYPE;
  v_reviewer_principal private.agent_principals%ROWTYPE;
  v_reviewer_connection private.agent_connections%ROWTYPE;
  v_manifest private.agent_report_batches%ROWTYPE;
  v_submitter_agent_key text;
  v_submitter_principal_id uuid;
  v_submit_activity_id uuid;
  v_event_id uuid;
  v_now timestamptz;
  v_reason text;
  v_response jsonb;
  v_new_status text;
BEGIN
  v_actor := private.agent_require_capability('task.review.decide');
  v_connection_id := (v_actor->>'connection_id')::uuid;

  -- Freeze the authenticated reviewer's DB identity/connection through commit.
  -- service_role can otherwise mutate these attribution rows during the review.
  SELECT * INTO v_reviewer_principal
  FROM private.agent_principals AS p
  WHERE p.principal_id=(v_actor->>'principal_id')::uuid
  FOR SHARE;
  IF NOT FOUND
     OR v_reviewer_principal.status IS DISTINCT FROM 'active'
     OR v_reviewer_principal.agent_key IS DISTINCT FROM v_actor->>'agent_key'
     OR v_reviewer_principal.role_key IS DISTINCT FROM v_actor->>'role_key' THEN
    RAISE EXCEPTION 'authenticated reviewer principal is missing, inactive or mismatched'
      USING ERRCODE='42501';
  END IF;

  SELECT * INTO v_reviewer_connection
  FROM private.agent_connections AS c
  WHERE c.connection_id=v_connection_id
    AND c.principal_id=v_reviewer_principal.principal_id
  FOR SHARE;
  IF NOT FOUND
     OR v_reviewer_connection.status IS DISTINCT FROM 'active'
     OR v_reviewer_connection.transport_kind IS DISTINCT FROM v_actor->>'transport_kind' THEN
    RAISE EXCEPTION 'authenticated reviewer connection is missing, inactive or mismatched'
      USING ERRCODE='42501';
  END IF;

  IF nullif(btrim(p_task_id), '') IS NULL
     OR p_report_batch_id IS NULL
     OR p_decision IS NULL
     OR p_decision NOT IN ('accept', 'return_for_revision')
     OR p_request_id IS NULL
     OR length(COALESCE(p_reason, '')) > 1500 THEN
    RAISE EXCEPTION 'task, batch, decision, request_id and valid reason are required'
      USING ERRCODE = '22023';
  END IF;

  v_reason := nullif(btrim(p_reason), '');
  IF p_decision = 'return_for_revision' AND v_reason IS NULL THEN
    RAISE EXCEPTION 'return_for_revision requires a non-empty reason'
      USING ERRCODE = '22023';
  END IF;
  IF p_decision = 'accept' THEN
    PERFORM private.agent_require_capability('task.status.accept');
  END IF;

  v_payload := jsonb_build_object(
    'task_id', p_task_id, 'report_batch_id', p_report_batch_id,
    'decision', p_decision, 'reason', v_reason
  );
  v_replay := private.agent_begin_write_request(
    v_connection_id, p_request_id, 'agent_review_submitted_task', v_payload
  );
  IF v_replay IS NOT NULL THEN RETURN v_replay; END IF;

  SELECT * INTO v_task
  FROM private.agent_continuity_tasks AS t
  WHERE t.project_key='scrapercreator' AND t.task_id=p_task_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'task % was not found', p_task_id USING ERRCODE='P0002';
  END IF;
  IF v_task.status IS DISTINCT FROM 'submitted' THEN
    RAISE EXCEPTION 'only a submitted task can be reviewed' USING ERRCODE='55000';
  END IF;

  SELECT
    l.activity_id,
    l.principal_id,
    l.connection_id,
    l.created_at,
    l.details,
    l.details->>'event_id' AS status_event_id,
    l.details->>'report_batch_id' AS submit_report_batch_id,
    l.details->>'report_sha256' AS submit_report_sha256,
    p.agent_key,
    p.status AS principal_status,
    p.principal_id AS submitter_principal_id,
    EXISTS (
      SELECT 1 FROM private.agent_connections AS c
      WHERE c.principal_id=p.principal_id AND c.status='active'
    ) AS has_active_connection
  INTO v_submit
  FROM private.agent_activity_log AS l
  JOIN private.agent_principals AS p ON p.principal_id=l.principal_id
  WHERE l.project_key='scrapercreator'
    AND l.task_id=p_task_id
    AND l.action='agent_update_task_status'
    AND l.outcome='success'
    AND l.details->>'status'='submitted'
  ORDER BY l.created_at DESC
  LIMIT 1
  FOR SHARE OF p;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'verified submitter activity was not found' USING ERRCODE='55000';
  END IF;
  IF v_submit.details->>'status' IS DISTINCT FROM 'submitted'
     OR v_submit.submit_report_batch_id IS DISTINCT FROM p_report_batch_id::text
     OR v_submit.submit_report_sha256 IS NULL
     OR v_submit.submit_report_sha256 !~ '^[0-9a-f]{64}$'
     OR v_submit.status_event_id IS NULL
     OR v_submit.status_event_id !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN
    RAISE EXCEPTION 'submission activity does not bind the requested report batch and digest'
      USING ERRCODE='55000';
  END IF;

  IF v_task.assigned_agent_key IS NOT NULL
     AND v_task.assigned_agent_key IS DISTINCT FROM v_submit.agent_key THEN
    RAISE EXCEPTION 'latest submitter does not match the task assignee' USING ERRCODE='42501';
  END IF;
  IF (v_actor->>'principal_id')::uuid IS NOT DISTINCT FROM v_submit.submitter_principal_id THEN
    RAISE EXCEPTION 'reviewer and submitter must be different principals' USING ERRCODE='42501';
  END IF;

  -- Lock the exact submitter connection too: service_role can otherwise change or
  -- delete identity/connection rows after the attribution checks but before commit.
  SELECT * INTO v_submit_connection
  FROM private.agent_connections AS c
  WHERE c.connection_id=v_submit.connection_id
    AND c.principal_id=v_submit.principal_id
  FOR SHARE;
  IF NOT FOUND OR v_submit_connection.status IS DISTINCT FROM 'active' THEN
    RAISE EXCEPTION 'submitter connection is missing, mismatched or inactive'
      USING ERRCODE='55000';
  END IF;

  SELECT * INTO v_submit_event
  FROM private.agent_continuity_events AS e
  WHERE e.project_key='scrapercreator'
    AND e.event_id::text=v_submit.status_event_id
  FOR SHARE;
  IF NOT FOUND
     OR v_submit_event.task_id IS DISTINCT FROM p_task_id
     OR v_submit_event.event_type IS DISTINCT FROM 'task_updated'
     OR v_submit_event.details->>'status' IS DISTINCT FROM 'submitted'
     OR v_submit_event.details->>'report_batch_id' IS DISTINCT FROM p_report_batch_id::text
     OR v_submit_event.details->>'report_sha256' IS DISTINCT FROM v_submit.submit_report_sha256 THEN
    RAISE EXCEPTION 'submission activity does not reference its exact task_updated event'
      USING ERRCODE='55000';
  END IF;

  SELECT * INTO v_manifest
  FROM private.agent_report_batches AS b
  WHERE b.project_key='scrapercreator'
    AND b.task_id=p_task_id
    AND b.batch_id=p_report_batch_id
  FOR SHARE;
  IF NOT FOUND
     OR v_manifest.status IS DISTINCT FROM 'submitted'
     OR v_manifest.target_status IS DISTINCT FROM 'submitted'
     OR v_manifest.principal_id IS DISTINCT FROM v_submit.principal_id
     OR v_manifest.connection_id IS DISTINCT FROM v_submit.connection_id
     OR v_manifest.part_count IS DISTINCT FROM v_manifest.expected_parts
     OR v_manifest.total_sha256 IS DISTINCT FROM v_submit.submit_report_sha256
     OR v_manifest.submitted_at IS NULL THEN
    RAISE EXCEPTION 'the exact report manifest is incomplete or not attributable to the submitter activity'
      USING ERRCODE='55000';
  END IF;

  PERFORM 1
  FROM private.agent_report_batch_parts AS p
  WHERE p.batch_id=p_report_batch_id
  ORDER BY p.part_number
  FOR SHARE;

  PERFORM 1
  FROM private.agent_continuity_events AS e
  JOIN private.agent_report_batch_parts AS p ON p.event_id=e.event_id
  WHERE p.batch_id=p_report_batch_id
  ORDER BY e.event_id
  FOR SHARE OF e;

  v_batch := private.agent_reconstruct_report_batch(p_task_id,p_report_batch_id);
  IF v_batch->>'found' IS DISTINCT FROM 'true'
     OR v_batch->>'integrity_level' IS DISTINCT FROM 'sha256_verified'
     OR v_batch->>'sha256' IS DISTINCT FROM v_manifest.total_sha256 THEN
    RAISE EXCEPTION 'the exact submitted report failed manifest reconstruction or SHA-256 verification'
      USING ERRCODE='22023';
  END IF;

  v_now := clock_timestamp();
  v_submitter_agent_key := v_submit.agent_key;
  v_submitter_principal_id := v_submit.submitter_principal_id;
  v_submit_activity_id := v_submit.activity_id;

  IF p_decision='accept' THEN
    v_new_status := 'completed';
    UPDATE private.agent_continuity_tasks
    SET status='completed', blocker=NULL, completed_at=v_now, updated_at=v_now,
        metadata=metadata || jsonb_build_object(
          'accepted_batch_id',p_report_batch_id,
          'accepted_report_sha256',v_batch->>'sha256',
          'review',jsonb_build_object(
            'decision','accepted','report_batch_id',p_report_batch_id,
            'report_sha256',v_batch->>'sha256','integrity_level',v_batch->>'integrity_level',
            'reviewer_agent_key',v_actor->>'agent_key','reviewer_principal_id',v_actor->>'principal_id',
            'reviewer_connection_id',v_connection_id,'submitter_agent_key',v_submitter_agent_key,
            'submit_activity_id',v_submit_activity_id,'reviewed_at',v_now,'reason',v_reason
          )
        )
    WHERE project_key='scrapercreator' AND task_id=p_task_id;
    UPDATE private.agent_task_leases
    SET released_at=v_now
    WHERE project_key='scrapercreator' AND task_id=p_task_id AND released_at IS NULL;
  ELSE
    IF v_submit.principal_status IS DISTINCT FROM 'active' OR NOT v_submit.has_active_connection THEN
      RAISE EXCEPTION 'submitter identity has no active connection; refusing to reassign the task'
        USING ERRCODE='55000';
    END IF;
    v_new_status := 'queued';
    UPDATE private.agent_continuity_tasks
    SET status='queued', blocker=NULL, completed_at=NULL,
        assigned_agent_key=v_submitter_agent_key,
        next_action='Corregir la entrega devuelta por revisión. Motivo: ' || left(v_reason,1200),
        updated_at=v_now,
        metadata=metadata || jsonb_build_object(
          'review',jsonb_build_object(
            'decision','returned_for_revision','report_batch_id',p_report_batch_id,
            'report_sha256',v_batch->>'sha256','integrity_level',v_batch->>'integrity_level',
            'reviewer_agent_key',v_actor->>'agent_key','reviewer_principal_id',v_actor->>'principal_id',
            'reviewer_connection_id',v_connection_id,'submitter_agent_key',v_submitter_agent_key,
            'submitter_principal_id',v_submitter_principal_id,'submit_activity_id',v_submit_activity_id,
            'reviewed_at',v_now,'reason',v_reason
          )
        )
    WHERE project_key='scrapercreator' AND task_id=p_task_id;
  END IF;

  INSERT INTO private.agent_continuity_events(
    project_key,task_id,event_type,importance,summary,details,source_refs
  ) VALUES (
    'scrapercreator',p_task_id,'decision','high',
    CASE WHEN p_decision='accept'
      THEN 'Coordinator accepted report batch for task ' || p_task_id
      ELSE 'Coordinator returned task ' || p_task_id || ' for revision' END,
    jsonb_build_object(
      'decision',p_decision,'reason',v_reason,'previous_status','submitted','status',v_new_status,
      'report_batch_id',p_report_batch_id,'report_sha256',v_batch->>'sha256',
      'integrity_level',v_batch->>'integrity_level','submitter_agent_key',v_submitter_agent_key,
      'submitter_principal_id',v_submitter_principal_id,'submit_activity_id',v_submit_activity_id,
      'reviewer_agent_key',v_actor->>'agent_key','reviewer_principal_id',v_actor->>'principal_id',
      'reviewer_connection_id',v_connection_id,'reviewed_at',v_now
    ),
    v_task.source_refs || jsonb_build_object('reviewed_batch_id',p_report_batch_id,
      'reviewed_report_sha256',v_batch->>'sha256')
  ) RETURNING event_id INTO v_event_id;

  UPDATE private.agent_continuity_state
  SET last_event_id=v_event_id,updated_at=v_now
  WHERE project_key='scrapercreator';

  INSERT INTO private.agent_activity_log(
    principal_id,connection_id,transport_kind,action,project_key,task_id,request_id,
    outcome,details,source_refs
  ) VALUES (
    (v_actor->>'principal_id')::uuid,v_connection_id,v_actor->>'transport_kind',
    'agent_review_submitted_task','scrapercreator',p_task_id,p_request_id,'success',
    jsonb_build_object('decision',p_decision,'reason',v_reason,'status',v_new_status,
      'report_batch_id',p_report_batch_id,'report_sha256',v_batch->>'sha256',
      'integrity_level',v_batch->>'integrity_level','submitter_agent_key',v_submitter_agent_key,
      'submit_activity_id',v_submit_activity_id,'event_id',v_event_id),
    v_task.source_refs || jsonb_build_object('report_batch_id',p_report_batch_id)
  );

  v_response := jsonb_build_object(
    'reviewed',true,'task_id',p_task_id,'decision',p_decision,'status',v_new_status,
    'report_batch_id',p_report_batch_id,'report_sha256',v_batch->>'sha256',
    'integrity_level',v_batch->>'integrity_level','submitter_agent_key',v_submitter_agent_key,
    'submit_activity_id',v_submit_activity_id,
    'reviewer_agent_key',v_actor->>'agent_key','event_id',v_event_id
  );
  PERFORM private.agent_complete_write_request(v_connection_id,p_request_id,v_response);
  RETURN v_response;
END;
$function$;

-- WP-01 review queue. Exact submit event + manifest association; no chunk-time heuristic.
CREATE OR REPLACE FUNCTION public.agent_list_submitted_tasks(p_limit integer DEFAULT 25)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'private'
AS $function$
DECLARE
  v_actor jsonb;
  v_items jsonb;
BEGIN
  v_actor := private.agent_require_capability('task.review.read');
  IF p_limit IS NULL OR p_limit<1 OR p_limit>50 THEN
    RAISE EXCEPTION 'limit must be between 1 and 50' USING ERRCODE='22023';
  END IF;

  WITH submitted_tasks AS (
    SELECT
      t.task_id,t.title,t.priority,t.objective,t.acceptance_gate,t.next_action,
      t.assigned_agent_key,t.updated_at,
      submit.created_at AS submitted_at,
      submit.activity_id AS submission_activity_id,
      submit.principal_id AS submitter_principal_id,
      submit.connection_id AS submitter_connection_id,
      submit.details AS submit_details,
      submit.details->>'event_id' AS submission_event_id,
      submit.details->>'report_batch_id' AS submit_report_batch_id,
      submit.details->>'report_sha256' AS submit_report_sha256,
      submitter.agent_key AS submitter_agent_key,
      submitter.status AS submitter_status
    FROM private.agent_continuity_tasks AS t
    LEFT JOIN LATERAL (
      SELECT l.activity_id,l.created_at,l.principal_id,l.connection_id,l.details
      FROM private.agent_activity_log AS l
      WHERE l.project_key='scrapercreator' AND l.task_id=t.task_id
        AND l.action='agent_update_task_status' AND l.outcome='success'
        AND l.details->>'status'='submitted'
      ORDER BY l.created_at DESC LIMIT 1
    ) AS submit ON true
    LEFT JOIN private.agent_principals AS submitter
      ON submitter.principal_id=submit.principal_id
    WHERE t.project_key='scrapercreator' AND t.status='submitted'
    ORDER BY t.priority ASC,t.updated_at DESC
    LIMIT p_limit
  )
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
    'task_id',s.task_id,'title',s.title,'priority',s.priority,'objective',s.objective,
    'acceptance_gate',s.acceptance_gate,'next_action',s.next_action,
    'assigned_agent_key',s.assigned_agent_key,'submitted_at',s.submitted_at,
    'submitter_agent_key',s.submitter_agent_key,'submitter_principal_id',s.submitter_principal_id,
    'submitter_status',s.submitter_status,'submission_activity_id',s.submission_activity_id,
    'submission_event_id',s.submission_event_id,
    'report_batch_id',latest_batch.report_batch_id,'report_parts_total',latest_batch.parts_total,
    'report_parts_stored',latest_batch.parts_stored,'report_last_part_at',latest_batch.last_part_at,
    'updated_at',s.updated_at
  ) ORDER BY s.priority ASC,s.updated_at DESC),'[]'::jsonb)
  INTO v_items
  FROM submitted_tasks AS s
  LEFT JOIN LATERAL (
    SELECT b.batch_id AS report_batch_id,b.expected_parts AS parts_total,
      b.part_count AS parts_stored,b.submitted_at AS last_part_at
    FROM private.agent_report_batches AS b
    JOIN private.agent_continuity_events AS e
      ON e.project_key=b.project_key AND e.task_id=b.task_id
     AND e.event_id::text=s.submission_event_id
     AND e.event_type='task_updated'
     AND e.details->>'status'='submitted'
     AND e.details->>'report_batch_id'=b.batch_id::text
     AND e.details->>'report_sha256'=b.total_sha256
    WHERE b.project_key='scrapercreator' AND b.task_id=s.task_id
      AND b.batch_id::text=s.submit_report_batch_id
      AND b.principal_id=s.submitter_principal_id
      AND b.connection_id=s.submitter_connection_id
      AND b.status='submitted' AND b.target_status='submitted'
      AND b.part_count=b.expected_parts
      AND b.total_sha256=s.submit_report_sha256
      AND b.submitted_at IS NOT NULL
    LIMIT 1
  ) AS latest_batch ON true;

  RETURN jsonb_build_object('tasks',v_items,'count',jsonb_array_length(v_items));
END;
$function$;

-- Give the function owner exactly the table access needed in this isolated harness.
GRANT USAGE ON SCHEMA private, extensions TO agent_gateway_owner;
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA private TO agent_gateway_owner;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA private TO agent_gateway_owner;
GRANT USAGE ON SCHEMA private TO service_role;
GRANT SELECT, INSERT, UPDATE, DELETE ON private.agent_continuity_events, private.agent_principals, private.agent_connections, private.agent_continuity_tasks TO service_role;
GRANT SELECT, INSERT ON private.agent_activity_log TO service_role;
-- Live Bridge service_role has no report batch/parts privileges at all.

-- PostgreSQL requires the target owner to hold CREATE on a function's schema
-- while ownership changes. Mirror the production migration's temporary grant.
GRANT CREATE ON SCHEMA public, private TO agent_gateway_owner;
ALTER FUNCTION public.agent_review_submitted_task(text,uuid,text,text,uuid) OWNER TO agent_gateway_owner;
ALTER FUNCTION public.agent_list_submitted_tasks(integer) OWNER TO agent_gateway_owner;
ALTER FUNCTION private.agent_assert_task_lease(text,bigint,uuid) OWNER TO agent_gateway_owner;
REVOKE CREATE ON SCHEMA public, private FROM agent_gateway_owner;

-- Match the live production ACLs captured before editing this harness.
REVOKE ALL ON FUNCTION public.agent_review_submitted_task(text,uuid,text,text,uuid)
  FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.agent_review_submitted_task(text,uuid,text,text,uuid)
  TO authenticated;
REVOKE ALL ON FUNCTION public.agent_list_submitted_tasks(integer)
  FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.agent_list_submitted_tasks(integer)
  TO authenticated, service_role;
REVOKE ALL ON FUNCTION private.agent_assert_task_lease(text,bigint,uuid)
  FROM PUBLIC, anon, authenticated, service_role;

-- Test data: coordinator and operator principals are intentionally different.
INSERT INTO private.agent_principals(principal_id,agent_key,display_name,role_key,status)
VALUES
 ('10000000-0000-4000-8000-000000000001','operador_a','Synthetic operator','operator','active'),
 ('10000000-0000-4000-8000-000000000002','rey','Synthetic coordinator','coordinator','active');
INSERT INTO private.agent_connections(connection_id,principal_id,transport_kind,status)
VALUES
 ('20000000-0000-4000-8000-000000000001','10000000-0000-4000-8000-000000000001','test','active'),
 ('20000000-0000-4000-8000-000000000002','10000000-0000-4000-8000-000000000002','test','active');
INSERT INTO private.agent_continuity_state(project_key) VALUES ('scrapercreator');

-- A helper builds a one-part report fixture with a correct digest and linked submit activity.
CREATE OR REPLACE FUNCTION public.test_seed_manifest_task(
  p_task_id text,
  p_batch_id uuid,
  p_report text,
  p_principal_id uuid DEFAULT '10000000-0000-4000-8000-000000000001',
  p_connection_id uuid DEFAULT '20000000-0000-4000-8000-000000000001'
)
RETURNS void
LANGUAGE plpgsql
AS $function$
DECLARE
  v_hash text;
  v_event_id uuid := gen_random_uuid();
  v_now timestamptz := clock_timestamp();
BEGIN
  v_hash := encode(extensions.digest(convert_to(p_report,'UTF8'),'sha256'),'hex');
  INSERT INTO private.agent_continuity_tasks(
    project_key,task_id,title,status,priority,objective,acceptance_gate,next_action,assigned_agent_key
  ) VALUES ('scrapercreator',p_task_id,'Synthetic task','submitted',1,'test','test','review',
            (SELECT agent_key FROM private.agent_principals WHERE principal_id=p_principal_id));
  INSERT INTO private.agent_report_batches(
    batch_id,project_key,task_id,principal_id,connection_id,lease_generation,
    expected_parts,target_status,status,part_count,total_bytes,total_chars,total_sha256,submitted_at
  ) VALUES (
    p_batch_id,'scrapercreator',p_task_id,p_principal_id,p_connection_id,1,
    1,'submitted','submitted',1,octet_length(p_report),char_length(p_report),v_hash,v_now
  );
  INSERT INTO private.agent_continuity_events(
    event_id,project_key,task_id,event_type,summary,details,created_at
  ) VALUES (
    v_event_id,'scrapercreator',p_task_id,'task_updated','Synthetic submit event',
    jsonb_build_object('status','submitted','report_batch_id',p_batch_id,'report_sha256',v_hash),v_now - interval '3 seconds'
  );
  INSERT INTO private.agent_continuity_events(
    project_key,task_id,event_type,summary,details,tags,created_at
  ) VALUES (
    'scrapercreator',p_task_id,'progress','Synthetic report part',
    jsonb_build_object('report',p_report,'report_batch_id',p_batch_id,'report_part','1','report_parts_total','1','report_sha256',v_hash),
    ARRAY['report_chunk']::text[],v_now
  );
  -- Resolve the most recent report_chunk event to the event linked by the part row.
  INSERT INTO private.agent_report_batch_parts(batch_id,part_number,parts_total,event_id,part_bytes,part_sha256)
  SELECT p_batch_id,1,1,e.event_id,octet_length(p_report),v_hash
  FROM private.agent_continuity_events e
  WHERE e.project_key='scrapercreator' AND e.task_id=p_task_id
    AND e.tags @> ARRAY['report_chunk']::text[];
  INSERT INTO private.agent_activity_log(
    principal_id,connection_id,transport_kind,action,project_key,task_id,outcome,details,created_at
  ) VALUES (
    p_principal_id,p_connection_id,'test','agent_update_task_status','scrapercreator',p_task_id,'success',
    jsonb_build_object('status','submitted','event_id',v_event_id,'report_batch_id',p_batch_id,'report_sha256',v_hash),v_now
  );
END;
$function$;

-- Four manifest-backed submissions: positive, older/wrong batch, wrong principal, wrong connection.
SELECT public.test_seed_manifest_task(
  'TASK-VALID','30000000-0000-4000-8000-000000000001','{"report":"valid"}'
);
SELECT public.test_seed_manifest_task(
  'TASK-WRONG-PRINCIPAL','30000000-0000-4000-8000-000000000002','{"report":"principal"}',
  '10000000-0000-4000-8000-000000000001','20000000-0000-4000-8000-000000000001'
);
SELECT public.test_seed_manifest_task(
  'TASK-WRONG-CONNECTION','30000000-0000-4000-8000-000000000003','{"report":"connection"}',
  '10000000-0000-4000-8000-000000000001','20000000-0000-4000-8000-000000000001'
);
SELECT public.test_seed_manifest_task(
  'TASK-EVIDENCE-LOCK','30000000-0000-4000-8000-000000000005','{"report":"lock-protected"}'
);
SELECT public.test_seed_manifest_task(
  'TASK-RETURN-VALID','30000000-0000-4000-8000-000000000006','{"report":"return-flow"}'
);
SELECT public.test_seed_manifest_task(
  'TASK-SELF-REVIEW','30000000-0000-4000-8000-000000000007','{"report":"self-review"}',
  '10000000-0000-4000-8000-000000000002','20000000-0000-4000-8000-000000000002'
);

-- Wrong-batch task: add a complete earlier batch, but submission points only to the second.
SELECT public.test_seed_manifest_task(
  'TASK-WRONG-BATCH','30000000-0000-4000-8000-000000000004','{"report":"current"}'
);
-- A second, complete older batch exists on the same task. The latest submit activity
-- still points to batch ...0004, so a review request for this older batch must fail.
DO $older_batch$
DECLARE
  v_report text := '{"report":"older"}';
  v_hash text;
  v_event_id uuid := gen_random_uuid();
BEGIN
  v_hash := encode(extensions.digest(convert_to(v_report,'UTF8'),'sha256'),'hex');
  INSERT INTO private.agent_report_batches(
    batch_id,project_key,task_id,principal_id,connection_id,lease_generation,
    expected_parts,target_status,status,part_count,total_bytes,total_chars,total_sha256,submitted_at
  ) VALUES (
    '30000000-0000-4000-8000-000000000099','scrapercreator','TASK-WRONG-BATCH',
    '10000000-0000-4000-8000-000000000001','20000000-0000-4000-8000-000000000001',1,
    1,'submitted','submitted',1,octet_length(v_report),char_length(v_report),v_hash,now()-interval '1 minute'
  );
  INSERT INTO private.agent_continuity_events(
    event_id,project_key,task_id,event_type,summary,details,tags,created_at
  ) VALUES (
    v_event_id,'scrapercreator','TASK-WRONG-BATCH','progress','Older report chunk',
    jsonb_build_object('report',v_report,'report_batch_id','30000000-0000-4000-8000-000000000099',
      'report_part','1','report_parts_total','1','report_sha256',v_hash),
    ARRAY['report_chunk']::text[],now()-interval '2 minutes'
  );
  INSERT INTO private.agent_report_batch_parts(batch_id,part_number,parts_total,event_id,part_bytes,part_sha256)
  VALUES ('30000000-0000-4000-8000-000000000099',1,1,v_event_id,octet_length(v_report),v_hash);
END;
$older_batch$;

-- Create true manifest-identity mismatch cases; all other linkage remains valid.
UPDATE private.agent_report_batches
SET principal_id='10000000-0000-4000-8000-000000000002'
WHERE batch_id='30000000-0000-4000-8000-000000000002';
UPDATE private.agent_report_batches
SET connection_id='20000000-0000-4000-8000-000000000002'
WHERE batch_id='30000000-0000-4000-8000-000000000003';

-- The existing service-role gap is an expected failing-security condition until its separate P1 fix.
GRANT UPDATE, DELETE ON private.agent_continuity_events TO service_role;
REVOKE UPDATE, DELETE ON private.agent_report_batches, private.agent_report_batch_parts FROM service_role;

-- Legacy task: queue must not infer a batch from a nearby report chunk.
INSERT INTO private.agent_continuity_tasks(project_key,task_id,title,status,priority,assigned_agent_key)
VALUES ('scrapercreator','TASK-LEGACY','Legacy task','submitted',2,'operador_a');
INSERT INTO private.agent_activity_log(
  principal_id,connection_id,transport_kind,action,project_key,task_id,outcome,details,created_at
) VALUES (
 '10000000-0000-4000-8000-000000000001','20000000-0000-4000-8000-000000000001','test',
 'agent_update_task_status','scrapercreator','TASK-LEGACY','success',
 jsonb_build_object('status','submitted','event_id','40000000-0000-4000-8000-000000000001'),now()
);
INSERT INTO private.agent_continuity_events(project_key,task_id,event_type,summary,details,tags)
VALUES ('scrapercreator','TASK-LEGACY','progress','legacy nearby fragment',
 jsonb_build_object('report_batch_id','30000000-0000-4000-8000-000000000001','report_parts_total','1'),
 ARRAY['report_chunk']::text[]);

-- Validate queue: valid tasks resolve to their exact batch, legacy task remains unassociated.
DO $queue_tests$
DECLARE v_queue jsonb; v_legacy jsonb;
BEGIN
  PERFORM set_config('test.actor',jsonb_build_object(
    'principal_id','10000000-0000-4000-8000-000000000002',
    'connection_id','20000000-0000-4000-8000-000000000002',
    'agent_key','rey','role_key','coordinator','transport_kind','test'
  )::text,true);
  v_queue := public.agent_list_submitted_tasks(50);
  SELECT item.value INTO v_legacy FROM jsonb_array_elements(v_queue->'tasks') AS item(value)
  WHERE item.value->>'task_id'='TASK-LEGACY';
  IF v_legacy IS NULL OR v_legacy->>'report_batch_id' IS NOT NULL THEN
    RAISE EXCEPTION 'legacy queue row must not be linked to a nearby report chunk';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM jsonb_array_elements(v_queue->'tasks') AS item(value)
    WHERE item.value->>'task_id'='TASK-VALID'
      AND item.value->>'report_batch_id'='30000000-0000-4000-8000-000000000001'
      AND item.value->>'submission_activity_id' IS NOT NULL
      AND item.value->>'submission_event_id' IS NOT NULL
  ) THEN
    RAISE EXCEPTION 'manifest-backed task missing from exact review queue';
  END IF;
END;
$queue_tests$;

-- Positive review, rejection cases and state preservation.
DO $review_tests$
DECLARE
  v_result jsonb;
  v_rejected boolean;
  v_actor jsonb := jsonb_build_object(
    'principal_id','10000000-0000-4000-8000-000000000002',
    'connection_id','20000000-0000-4000-8000-000000000002',
    'agent_key','rey','role_key','coordinator','transport_kind','test'
  );
BEGIN
  PERFORM set_config('test.actor',v_actor::text,true);
  v_result := public.agent_review_submitted_task(
    'TASK-VALID','30000000-0000-4000-8000-000000000001','accept',NULL,
    '50000000-0000-4000-8000-000000000001'
  );
  IF v_result->>'status' IS DISTINCT FROM 'completed'
     OR v_result->>'integrity_level' IS DISTINCT FROM 'sha256_verified'
     OR v_result->>'submit_activity_id' IS NULL
     OR (SELECT metadata->'review'->>'submit_activity_id' FROM private.agent_continuity_tasks
         WHERE task_id='TASK-VALID') IS DISTINCT FROM v_result->>'submit_activity_id' THEN
    RAISE EXCEPTION 'valid exact-batch review did not complete';
  END IF;

  -- Wrong batch ID for the current submit is rejected.
  v_rejected := false;
  BEGIN
    PERFORM public.agent_review_submitted_task(
      'TASK-WRONG-BATCH','30000000-0000-4000-8000-000000000099','accept',NULL,
      '50000000-0000-4000-8000-000000000002'
    );
  EXCEPTION WHEN OTHERS THEN v_rejected := true; END;
  IF NOT v_rejected THEN RAISE EXCEPTION 'wrong requested batch was accepted'; END IF;

  -- Manifest principal and connection cannot be substituted for the submitter activity.
  v_rejected := false;
  BEGIN
    PERFORM public.agent_review_submitted_task(
      'TASK-WRONG-PRINCIPAL','30000000-0000-4000-8000-000000000002','accept',NULL,
      '50000000-0000-4000-8000-000000000012'
    );
  EXCEPTION WHEN OTHERS THEN v_rejected := true; END;
  IF NOT v_rejected THEN RAISE EXCEPTION 'manifest principal mismatch was accepted'; END IF;

  v_rejected := false;
  BEGIN
    PERFORM public.agent_review_submitted_task(
      'TASK-WRONG-CONNECTION','30000000-0000-4000-8000-000000000003','accept',NULL,
      '50000000-0000-4000-8000-000000000013'
    );
  EXCEPTION WHEN OTHERS THEN v_rejected := true; END;
  IF NOT v_rejected THEN RAISE EXCEPTION 'manifest connection mismatch was accepted'; END IF;

  -- Activity event_id and activity digest are authoritative, not nearby chunk order.
  UPDATE private.agent_activity_log
  SET details=jsonb_set(details,'{event_id}',to_jsonb('40000000-0000-4000-8000-000000000099'::text))
  WHERE task_id='TASK-WRONG-BATCH' AND action='agent_update_task_status';
  v_rejected := false;
  BEGIN
    PERFORM public.agent_review_submitted_task(
      'TASK-WRONG-BATCH','30000000-0000-4000-8000-000000000004','accept',NULL,
      '50000000-0000-4000-8000-000000000014'
    );
  EXCEPTION WHEN OTHERS THEN v_rejected := true; END;
  IF NOT v_rejected THEN RAISE EXCEPTION 'wrong submit event_id was accepted'; END IF;
  UPDATE private.agent_activity_log
  SET details=jsonb_set(details,'{event_id}',to_jsonb((
    SELECT event_id::text FROM private.agent_continuity_events
    WHERE task_id='TASK-WRONG-BATCH' AND event_type='task_updated'  )))
  WHERE task_id='TASK-WRONG-BATCH' AND action='agent_update_task_status';

  UPDATE private.agent_activity_log
  SET details=jsonb_set(details,'{report_sha256}',to_jsonb(repeat('f',64)))
  WHERE task_id='TASK-WRONG-BATCH' AND action='agent_update_task_status';
  v_rejected := false;
  BEGIN
    PERFORM public.agent_review_submitted_task(
      'TASK-WRONG-BATCH','30000000-0000-4000-8000-000000000004','accept',NULL,
      '50000000-0000-4000-8000-000000000015'
    );
  EXCEPTION WHEN OTHERS THEN v_rejected := true; END;
  IF NOT v_rejected THEN RAISE EXCEPTION 'activity SHA-256 mismatch was accepted'; END IF;
  UPDATE private.agent_activity_log
  SET details=jsonb_set(details,'{report_sha256}',to_jsonb((
    SELECT total_sha256 FROM private.agent_report_batches
    WHERE batch_id='30000000-0000-4000-8000-000000000004'
  )))
  WHERE task_id='TASK-WRONG-BATCH' AND action='agent_update_task_status';

  -- A status/event payload mismatch is rejected even when the event UUID exists.
  UPDATE private.agent_continuity_events SET details=jsonb_set(details,'{status}',to_jsonb('in_progress'::text))
  WHERE task_id='TASK-WRONG-BATCH' AND event_type='task_updated';
  v_rejected := false;
  BEGIN
    PERFORM public.agent_review_submitted_task(
      'TASK-WRONG-BATCH','30000000-0000-4000-8000-000000000004','accept',NULL,
      '50000000-0000-4000-8000-000000000016'
    );
  EXCEPTION WHEN OTHERS THEN v_rejected := true; END;
  IF NOT v_rejected THEN RAISE EXCEPTION 'mismatched task_updated status was accepted'; END IF;
  UPDATE private.agent_continuity_events SET details=jsonb_set(details,'{status}',to_jsonb('submitted'::text))
  WHERE task_id='TASK-WRONG-BATCH' AND event_type='task_updated';

  -- Exact event task, event type, batch and digest are all bound.
  UPDATE private.agent_continuity_events SET task_id='TASK-OTHER'
  WHERE task_id='TASK-WRONG-BATCH' AND event_type='task_updated';
  v_rejected := false;
  BEGIN
    PERFORM public.agent_review_submitted_task(
      'TASK-WRONG-BATCH','30000000-0000-4000-8000-000000000004','accept',NULL,
      '50000000-0000-4000-8000-000000000017'
    );
  EXCEPTION WHEN OTHERS THEN v_rejected := true; END;
  IF NOT v_rejected THEN RAISE EXCEPTION 'wrong task on submit event was accepted'; END IF;
  UPDATE private.agent_continuity_events SET task_id='TASK-WRONG-BATCH'
  WHERE task_id='TASK-OTHER' AND event_type='task_updated';

  -- Event and activity timestamps are intentionally not required to be equal.
  -- The immutable activity event_id is the binding; the valid seeded case above
  -- also uses a different event timestamp and remains reviewable.

  UPDATE private.agent_continuity_events
  SET details=jsonb_set(details,'{report_batch_id}',to_jsonb('30000000-0000-4000-8000-000000000099'::text))
  WHERE task_id='TASK-WRONG-BATCH' AND event_type='task_updated';
  v_rejected := false;
  BEGIN
    PERFORM public.agent_review_submitted_task(
      'TASK-WRONG-BATCH','30000000-0000-4000-8000-000000000004','accept',NULL,
      '50000000-0000-4000-8000-000000000019'
    );
  EXCEPTION WHEN OTHERS THEN v_rejected := true; END;
  IF NOT v_rejected THEN RAISE EXCEPTION 'submit event batch mismatch was accepted'; END IF;
  UPDATE private.agent_continuity_events
  SET details=jsonb_set(details,'{report_batch_id}',to_jsonb('30000000-0000-4000-8000-000000000004'::text))
  WHERE task_id='TASK-WRONG-BATCH' AND event_type='task_updated';

  -- A complete report with matching binding but altered part bytes/hash is rejected.
  UPDATE private.agent_continuity_events
  SET details=jsonb_set(details,'{report}',to_jsonb('{"report":"tampered"}'::text))
  WHERE event_id=(SELECT event_id FROM private.agent_report_batch_parts
    WHERE batch_id='30000000-0000-4000-8000-000000000004' AND part_number=1);
  v_rejected := false;
  BEGIN
    PERFORM public.agent_review_submitted_task(
      'TASK-WRONG-BATCH','30000000-0000-4000-8000-000000000004','accept',NULL,
      '50000000-0000-4000-8000-000000000020'
    );
  EXCEPTION WHEN OTHERS THEN v_rejected := true; END;
  IF NOT v_rejected THEN RAISE EXCEPTION 'tampered report part was accepted'; END IF;
  UPDATE private.agent_continuity_events
  SET details=jsonb_set(details,'{report}',to_jsonb('{"report":"current"}'::text))
  WHERE event_id=(SELECT event_id FROM private.agent_report_batch_parts
    WHERE batch_id='30000000-0000-4000-8000-000000000004' AND part_number=1);

  -- A coordinator principal cannot review its own submission.
  v_rejected := false;
  PERFORM set_config('test.actor',v_actor::text,true);
  BEGIN
    PERFORM public.agent_review_submitted_task(
      'TASK-SELF-REVIEW','30000000-0000-4000-8000-000000000007','accept',NULL,
      '50000000-0000-4000-8000-000000000003'
    );
  EXCEPTION WHEN SQLSTATE '42501' THEN v_rejected := true; END;
  IF NOT v_rejected THEN RAISE EXCEPTION 'same-principal coordinator review was accepted'; END IF;

  -- Coordinator can review, but return requires a non-empty reason.
  v_rejected := false;
  BEGIN
    PERFORM public.agent_review_submitted_task(
      'TASK-WRONG-CONNECTION','30000000-0000-4000-8000-000000000003','return_for_revision','  ',
      '50000000-0000-4000-8000-000000000004'
    );
  EXCEPTION WHEN OTHERS THEN v_rejected := true; END;
  IF NOT v_rejected THEN RAISE EXCEPTION 'empty return reason was accepted'; END IF;
  IF EXISTS (
    SELECT 1 FROM private.agent_continuity_tasks
    WHERE task_id='TASK-WRONG-CONNECTION' AND metadata ? 'accepted_batch_id'
  ) THEN
    RAISE EXCEPTION 'rejected return created accepted metadata';
  END IF;

  -- Authenticated reviewer identity values must match the active DB principal.
  PERFORM set_config('test.actor',jsonb_build_object(
    'principal_id','10000000-0000-4000-8000-000000000002',
    'connection_id','20000000-0000-4000-8000-000000000002',
    'agent_key','rey-forged','role_key','coordinator','transport_kind','test'
  )::text,true);
  v_rejected := false;
  BEGIN
    PERFORM public.agent_review_submitted_task(
      'TASK-RETURN-VALID','30000000-0000-4000-8000-000000000006','accept',NULL,
      '50000000-0000-4000-8000-000000000022'
    );
  EXCEPTION WHEN SQLSTATE '42501' THEN v_rejected := true; END;
  IF NOT v_rejected THEN RAISE EXCEPTION 'forged reviewer agent_key was accepted'; END IF;
  -- Actor connection must belong to the authenticated reviewer principal.
  PERFORM set_config('test.actor',jsonb_build_object(
    'principal_id','10000000-0000-4000-8000-000000000002',
    'connection_id','20000000-0000-4000-8000-000000000001',
    'agent_key','rey','role_key','coordinator','transport_kind','test'
  )::text,true);
  v_rejected := false;
  BEGIN
    PERFORM public.agent_review_submitted_task(
      'TASK-RETURN-VALID','30000000-0000-4000-8000-000000000006','accept',NULL,
      '50000000-0000-4000-8000-000000000023'
    );
  EXCEPTION WHEN SQLSTATE '42501' THEN v_rejected := true; END;
  IF NOT v_rejected THEN RAISE EXCEPTION 'reviewer connection belonging to another principal was accepted'; END IF;
  PERFORM set_config('test.actor',v_actor::text,true);

  -- A valid return preserves the submitting agent assignment and records its reason.
  v_result := public.agent_review_submitted_task(
    'TASK-RETURN-VALID','30000000-0000-4000-8000-000000000006','return_for_revision',
    'Falta el detalle de validación.', '50000000-0000-4000-8000-000000000021'
  );
  IF v_result->>'status' IS DISTINCT FROM 'queued'
     OR (SELECT assigned_agent_key FROM private.agent_continuity_tasks
         WHERE task_id='TASK-RETURN-VALID') IS DISTINCT FROM 'operador_a'
     OR (SELECT metadata->'review'->>'decision' FROM private.agent_continuity_tasks
         WHERE task_id='TASK-RETURN-VALID') IS DISTINCT FROM 'returned_for_revision'
     OR (SELECT metadata->'review'->>'reason' FROM private.agent_continuity_tasks
         WHERE task_id='TASK-RETURN-VALID') IS DISTINCT FROM 'Falta el detalle de validación.' THEN
    RAISE EXCEPTION 'valid return-for-revision transition did not preserve submitter assignment/reason';
  END IF;
END;
$review_tests$;

-- WP-02 helper validates its lease after acquiring the task row.
INSERT INTO private.agent_continuity_tasks(project_key,task_id,title,status)
VALUES ('scrapercreator','TASK-LOCK-ORDER','Lease lock order test','in_progress');
INSERT INTO private.agent_task_leases(project_key,task_id,connection_id,lease_generation,expires_at)
VALUES ('scrapercreator','TASK-LOCK-ORDER','20000000-0000-4000-8000-000000000001',1,now()+interval '30 minutes');

DO $lease_helper_tests$
DECLARE v_rejected boolean;
BEGIN
  v_rejected := false;
  BEGIN
    PERFORM private.agent_assert_task_lease(
      'TASK-LOCK-ORDER',99,'20000000-0000-4000-8000-000000000001'
    );
  EXCEPTION WHEN SQLSTATE '55000' THEN v_rejected := true; END;
  IF NOT v_rejected THEN RAISE EXCEPTION 'stale lease generation was accepted'; END IF;

  v_rejected := false;
  BEGIN
    PERFORM private.agent_assert_task_lease(
      'TASK-DOES-NOT-EXIST',1,'20000000-0000-4000-8000-000000000001'
    );
  EXCEPTION WHEN SQLSTATE 'P0002' THEN v_rejected := true; END;
  IF NOT v_rejected THEN RAISE EXCEPTION 'lease for missing task was accepted'; END IF;

  v_rejected := false;
  BEGIN
    PERFORM private.agent_assert_task_lease(
      'TASK-LOCK-ORDER',0,'20000000-0000-4000-8000-000000000001'
    );
  EXCEPTION WHEN SQLSTATE '22023' THEN v_rejected := true; END;
  IF NOT v_rejected THEN RAISE EXCEPTION 'invalid lease generation argument was accepted'; END IF;
END;
$lease_helper_tests$;

-- Catalog-level checks are intentionally structural; runtime two-session lock check is in the shell harness.
DO $catalog_tests$
DECLARE v_review text; v_queue text; v_helper text;
BEGIN
  SELECT pg_get_functiondef('public.agent_review_submitted_task(text,uuid,text,text,uuid)'::regprocedure) INTO v_review;
  SELECT pg_get_functiondef('public.agent_list_submitted_tasks(integer)'::regprocedure) INTO v_queue;
  SELECT pg_get_functiondef('private.agent_assert_task_lease(text,bigint,uuid)'::regprocedure) INTO v_helper;
  IF position('submit_report_batch_id' IN v_review)=0
     OR position('v_submit_event' IN v_review)=0
     OR position('v_submit_connection' IN v_review)=0
     OR position('v_reviewer_principal' IN v_review)=0
     OR position('v_reviewer_connection' IN v_review)=0
     OR position('FOR SHARE' IN v_review)=0
     OR position('v_manifest' IN v_review)=0
     OR position('report_chunk' IN v_review)>0 THEN
    RAISE EXCEPTION 'WP-01 reviewer exact-binding static check failed';
  END IF;
  IF position('submit_report_batch_id' IN v_queue)=0
     OR position('submit_report_sha256' IN v_queue)=0
     OR position('submission_activity_id' IN v_queue)=0
     OR position('report_chunk' IN v_queue)>0 THEN
    RAISE EXCEPTION 'WP-01 queue exact-binding static check failed';
  END IF;
  IF position('FROM private.agent_continuity_tasks' IN v_helper)=0
     OR position('FROM private.agent_task_leases' IN v_helper)=0
     OR position('FROM private.agent_continuity_tasks' IN v_helper) >= position('FROM private.agent_task_leases' IN v_helper) THEN
    RAISE EXCEPTION 'WP-02 task-before-lease static check failed';
  END IF;
  IF NOT has_table_privilege('service_role','private.agent_continuity_events','UPDATE')
     OR NOT has_table_privilege('service_role','private.agent_continuity_events','DELETE')
     OR NOT has_table_privilege('service_role','private.agent_principals','UPDATE')
     OR NOT has_table_privilege('service_role','private.agent_connections','DELETE')
     OR NOT has_table_privilege('service_role','private.agent_continuity_tasks','INSERT')
     OR has_table_privilege('service_role','private.agent_activity_log','UPDATE')
     OR has_table_privilege('service_role','private.agent_activity_log','DELETE')
     OR has_table_privilege('service_role','private.agent_report_batches','SELECT')
     OR has_table_privilege('service_role','private.agent_report_batches','INSERT')
     OR has_table_privilege('service_role','private.agent_report_batches','UPDATE')
     OR has_table_privilege('service_role','private.agent_report_batches','DELETE')
     OR has_table_privilege('service_role','private.agent_report_batch_parts','SELECT')
     OR has_table_privilege('service_role','private.agent_report_batch_parts','INSERT')
     OR has_table_privilege('service_role','private.agent_report_batch_parts','UPDATE')
     OR has_table_privilege('service_role','private.agent_report_batch_parts','DELETE') THEN
    RAISE EXCEPTION 'fixture no longer represents the separately tracked service-role evidence-retention P1';
  END IF;
  IF has_schema_privilege('agent_gateway_owner','public','CREATE')
     OR has_schema_privilege('agent_gateway_owner','private','CREATE') THEN
    RAISE EXCEPTION 'dedicated function owner retained temporary schema CREATE';
  END IF;
  IF NOT has_function_privilege('authenticated',
       'public.agent_review_submitted_task(text,uuid,text,text,uuid)','EXECUTE')
     OR has_function_privilege('service_role',
       'public.agent_review_submitted_task(text,uuid,text,text,uuid)','EXECUTE')
     OR NOT has_function_privilege('service_role',
       'public.agent_list_submitted_tasks(integer)','EXECUTE')
     OR has_function_privilege('authenticated',
       'private.agent_assert_task_lease(text,bigint,uuid)','EXECUTE')
     OR has_function_privilege('service_role',
       'private.agent_assert_task_lease(text,bigint,uuid)','EXECUTE') THEN
    RAISE EXCEPTION 'target function EXECUTE ACL drifted from the live Bridge baseline';
  END IF;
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
    RAISE EXCEPTION 'target owner/SECURITY DEFINER/search_path/parallel metadata drifted';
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
END;
$catalog_tests$;

-- Concurrency scripts use the lease/task rows seeded before the helper assertions.
DO $finish$ BEGIN RAISE NOTICE 'WP-01/WP-02 synthetic PostgreSQL fixture passed'; END $finish$;