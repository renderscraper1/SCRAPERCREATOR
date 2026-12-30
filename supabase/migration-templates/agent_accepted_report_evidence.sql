-- Read-only metadata proof for reports accepted after the task leaves submitted state.
-- Never returns report text or individual report parts to the caller.

GRANT USAGE ON SCHEMA public, private, extensions TO agent_gateway_owner;
GRANT EXECUTE ON FUNCTION extensions.digest(bytea, text) TO agent_gateway_owner;

SET ROLE agent_gateway_owner;

CREATE OR REPLACE FUNCTION public.agent_read_accepted_report_evidence(
  p_task_id text,
  p_report_batch_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'private'
AS $function$
DECLARE
  v_actor jsonb;
  v_task private.agent_continuity_tasks%ROWTYPE;
  v_batch private.agent_report_batches%ROWTYPE;
  v_review jsonb;
  v_submitter_agent_key text;
  v_manifest_count integer;
  v_manifest_distinct integer;
  v_manifest_bad integer;
  v_manifest_bytes integer;
  v_manifest_chars integer;
  v_report text;
  v_actual_sha256 text;
  v_review_event_count integer;
  v_review_event_id uuid;
  v_review_event_details jsonb;
  v_review_event_created_at timestamptz;
  v_activity_count integer;
  v_activity_id uuid;
BEGIN
  v_actor := private.agent_require_capability('task.review.read');

  IF v_actor->>'role_key' IS DISTINCT FROM 'coordinator' THEN
    RAISE EXCEPTION 'accepted report evidence is restricted to coordinators'
      USING ERRCODE = '42501';
  END IF;

  IF nullif(btrim(p_task_id), '') IS NULL OR p_report_batch_id IS NULL THEN
    RAISE EXCEPTION 'task_id and report_batch_id are required'
      USING ERRCODE = '22023';
  END IF;

  SELECT *
    INTO v_task
  FROM private.agent_continuity_tasks
  WHERE project_key = 'scrapercreator'
    AND task_id = p_task_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'task % was not found', p_task_id
      USING ERRCODE = 'P0002';
  END IF;

  v_review := COALESCE(v_task.metadata->'review', '{}'::jsonb);

  IF v_task.status IS DISTINCT FROM 'completed'
     OR v_task.metadata->>'accepted_batch_id' IS DISTINCT FROM p_report_batch_id::text
     OR v_review->>'decision' IS DISTINCT FROM 'accepted'
     OR v_review->>'report_batch_id' IS DISTINCT FROM p_report_batch_id::text
     OR v_review->>'report_sha256' IS DISTINCT FROM v_task.metadata->>'accepted_report_sha256'
     OR v_review->>'integrity_level' IS DISTINCT FROM 'sha256_verified'
     OR v_review->>'reviewer_agent_key' IS NULL
     OR v_review->>'reviewer_principal_id' IS NULL
     OR v_review->>'reviewer_connection_id' IS NULL
     OR v_review->>'reviewed_at' IS NULL THEN
    RAISE EXCEPTION 'task does not contain a matching accepted report review'
      USING ERRCODE = '55000';
  END IF;

  SELECT *
    INTO v_batch
  FROM private.agent_report_batches
  WHERE project_key = 'scrapercreator'
    AND task_id = p_task_id
    AND batch_id = p_report_batch_id;

  IF NOT FOUND
     OR v_batch.status IS DISTINCT FROM 'submitted'
     OR v_batch.total_sha256 IS DISTINCT FROM v_task.metadata->>'accepted_report_sha256'
     OR v_batch.total_sha256 IS DISTINCT FROM v_review->>'report_sha256'
     OR v_batch.part_count IS DISTINCT FROM v_batch.expected_parts
     OR v_batch.total_chars IS NULL THEN
    RAISE EXCEPTION 'accepted report manifest is missing or inconsistent'
      USING ERRCODE = '55000';
  END IF;

  SELECT p.agent_key
    INTO v_submitter_agent_key
  FROM private.agent_principals AS p
  WHERE p.principal_id = v_batch.principal_id;

  IF v_submitter_agent_key IS NULL
     OR v_submitter_agent_key IS DISTINCT FROM v_review->>'submitter_agent_key' THEN
    RAISE EXCEPTION 'report submitter identity does not match accepted review metadata'
      USING ERRCODE = '55000';
  END IF;

  -- Reconstruct internally only to re-verify the exact UTF-8 digest.
  -- Neither report text nor part contents are returned by this RPC.
  SELECT
    count(*)::integer,
    count(DISTINCT p.part_number)::integer,
    count(*) FILTER (
      WHERE p.parts_total IS DISTINCT FROM v_batch.expected_parts
         OR p.part_bytes IS DISTINCT FROM octet_length(e.details->>'report')
         OR p.part_sha256 IS DISTINCT FROM encode(
              extensions.digest(convert_to(e.details->>'report', 'UTF8'), 'sha256'),
              'hex'
            )
         OR e.details->>'report_sha256' IS DISTINCT FROM p.part_sha256
         OR e.details->>'report_bytes' IS DISTINCT FROM p.part_bytes::text
         OR e.details->>'report_batch_id' IS DISTINCT FROM p_report_batch_id::text
         OR e.details->>'report_part' IS DISTINCT FROM p.part_number::text
         OR e.details->>'report_parts_total' IS DISTINCT FROM p.parts_total::text
         OR jsonb_typeof(e.details->'report') IS DISTINCT FROM 'string'
         OR NOT (e.tags @> ARRAY['report_chunk']::text[])
    )::integer,
    COALESCE(sum(p.part_bytes), 0)::integer,
    COALESCE(sum(char_length(e.details->>'report')), 0)::integer,
    string_agg(e.details->>'report', '' ORDER BY p.part_number)
  INTO
    v_manifest_count,
    v_manifest_distinct,
    v_manifest_bad,
    v_manifest_bytes,
    v_manifest_chars,
    v_report
  FROM private.agent_report_batch_parts AS p
  JOIN private.agent_continuity_events AS e
    ON e.event_id = p.event_id
   AND e.project_key = 'scrapercreator'
   AND e.task_id = p_task_id
  WHERE p.batch_id = p_report_batch_id;

  v_report := COALESCE(v_report, '');
  v_actual_sha256 := encode(
    extensions.digest(convert_to(v_report, 'UTF8'), 'sha256'),
    'hex'
  );

  IF v_manifest_count <> v_batch.expected_parts
     OR v_manifest_distinct <> v_batch.expected_parts
     OR v_manifest_bad <> 0
     OR v_manifest_bytes IS DISTINCT FROM v_batch.total_bytes
     OR v_manifest_chars IS DISTINCT FROM v_batch.total_chars
     OR v_actual_sha256 IS DISTINCT FROM v_batch.total_sha256
     OR v_actual_sha256 IS DISTINCT FROM v_task.metadata->>'accepted_report_sha256' THEN
    RAISE EXCEPTION 'accepted report parts or exact UTF-8 SHA-256 failed verification'
      USING ERRCODE = '22023';
  END IF;

  SELECT
    count(*)::integer,
    (array_agg(e.event_id ORDER BY e.created_at DESC))[1],
    (array_agg(e.details ORDER BY e.created_at DESC))[1],
    max(e.created_at)
  INTO
    v_review_event_count,
    v_review_event_id,
    v_review_event_details,
    v_review_event_created_at
  FROM private.agent_continuity_events AS e
  WHERE e.project_key = 'scrapercreator'
    AND e.task_id = p_task_id
    AND e.event_type = 'decision'
    AND e.details->>'decision' = 'accept'
    AND e.details->>'status' = 'completed'
    AND e.details->>'report_batch_id' = p_report_batch_id::text
    AND e.details->>'report_sha256' = v_actual_sha256
    AND e.details->>'integrity_level' = 'sha256_verified'
    AND e.details->>'reviewer_agent_key' = v_review->>'reviewer_agent_key'
    AND e.details->>'reviewer_principal_id' = v_review->>'reviewer_principal_id'
    AND e.details->>'reviewer_connection_id' = v_review->>'reviewer_connection_id'
    AND e.details->>'reviewed_at' = v_review->>'reviewed_at'
    AND e.details->>'submitter_agent_key' = v_submitter_agent_key
    AND e.details->>'submitter_principal_id' = v_batch.principal_id::text
    AND e.source_refs->>'reviewed_batch_id' = p_report_batch_id::text
    AND e.source_refs->>'reviewed_report_sha256' = v_actual_sha256;

  IF v_review_event_count <> 1 OR v_review_event_id IS NULL THEN
    RAISE EXCEPTION 'a unique matching accepted review event was not found'
      USING ERRCODE = '55000';
  END IF;

  SELECT
    count(*)::integer,
    (array_agg(a.activity_id ORDER BY a.created_at DESC))[1]
  INTO
    v_activity_count,
    v_activity_id
  FROM private.agent_activity_log AS a
  WHERE a.project_key = 'scrapercreator'
    AND a.task_id = p_task_id
    AND a.action = 'agent_review_submitted_task'
    AND a.outcome = 'success'
    AND a.principal_id = (v_review->>'reviewer_principal_id')::uuid
    AND a.connection_id = (v_review->>'reviewer_connection_id')::uuid
    AND a.details->>'decision' = 'accept'
    AND a.details->>'status' = 'completed'
    AND a.details->>'event_id' = v_review_event_id::text
    AND a.details->>'report_batch_id' = p_report_batch_id::text
    AND a.details->>'report_sha256' = v_actual_sha256
    AND a.details->>'integrity_level' = 'sha256_verified';

  IF v_activity_count <> 1 OR v_activity_id IS NULL THEN
    RAISE EXCEPTION 'a unique successful reviewer activity record was not found'
      USING ERRCODE = '55000';
  END IF;

  RETURN jsonb_build_object(
    'found', true,
    'accepted', true,
    'decision', 'accept',
    'task_id', p_task_id,
    'task_status', v_task.status,
    'report_batch_id', p_report_batch_id,
    'batch_status', v_batch.status,
    'part_count', v_manifest_count,
    'expected_parts', v_batch.expected_parts,
    'report_bytes', v_manifest_bytes,
    'report_chars', v_manifest_chars,
    'sha256', v_actual_sha256,
    'expected_sha256', v_batch.total_sha256,
    'integrity_level', 'sha256_verified',
    'submitter_agent_key', v_submitter_agent_key,
    'submitter_principal_id', v_batch.principal_id,
    'submitter_connection_id', v_batch.connection_id,
    'reviewer_agent_key', v_review->>'reviewer_agent_key',
    'reviewer_principal_id', v_review->>'reviewer_principal_id',
    'reviewer_connection_id', v_review->>'reviewer_connection_id',
    'reviewed_at', v_review->>'reviewed_at',
    'review_event_id', v_review_event_id,
    'review_event_created_at', v_review_event_created_at,
    'review_activity_id', v_activity_id,
    'review_activity_outcome', 'success'
  );
END;
$function$;

COMMENT ON FUNCTION public.agent_read_accepted_report_evidence(text, uuid) IS
  'Coordinator-only metadata readback for an already accepted manifest-backed report. Revalidates exact UTF-8 SHA-256 and reviewer event/activity, and never returns report body or parts.';

REVOKE ALL ON FUNCTION public.agent_read_accepted_report_evidence(text, uuid)
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.agent_read_accepted_report_evidence(text, uuid)
  TO authenticated;

RESET ROLE;
