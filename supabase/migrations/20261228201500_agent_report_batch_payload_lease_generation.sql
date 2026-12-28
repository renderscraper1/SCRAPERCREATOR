-- Include the fenced lease generation in the durable report-batch recovery payload.
-- The browser compares this value with its authenticated active lease before resuming.
-- Sandbox / PR branch only.

GRANT USAGE ON SCHEMA private TO agent_gateway_owner;
GRANT CREATE ON SCHEMA private TO agent_gateway_owner;

SET ROLE agent_gateway_owner;

CREATE OR REPLACE FUNCTION private.agent_report_batch_payload(
  p_batch_id uuid
)
RETURNS jsonb
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'private'
AS $function$
  SELECT jsonb_build_object(
    'found', true,
    'batch_id', b.batch_id,
    'task_id', b.task_id,
    'lease_generation', b.lease_generation,
    'expected_parts', b.expected_parts,
    'part_count', b.part_count,
    'summary', b.summary,
    'next_action', b.next_action,
    'target_status', b.target_status,
    'status', b.status,
    'total_bytes', b.total_bytes,
    'total_chars', b.total_chars,
    'total_sha256', b.total_sha256,
    'created_at', b.created_at,
    'updated_at', b.updated_at,
    'completed_at', b.completed_at,
    'submitted_at', b.submitted_at,
    'parts', COALESCE((
      SELECT jsonb_agg(
        jsonb_build_object(
          'part_number', p.part_number,
          'parts_total', p.parts_total,
          'event_id', p.event_id,
          'part_bytes', p.part_bytes,
          'part_sha256', p.part_sha256,
          'created_at', p.created_at
        )
        ORDER BY p.part_number
      )
      FROM private.agent_report_batch_parts AS p
      WHERE p.batch_id = b.batch_id
    ), '[]'::jsonb)
  )
  FROM private.agent_report_batches AS b
  WHERE b.batch_id = p_batch_id;
$function$;

RESET ROLE;
REVOKE CREATE ON SCHEMA private FROM agent_gateway_owner;
