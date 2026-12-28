-- Super Brain thin startup packet.
-- This migration is branch-only until the owner explicitly approves a production migration.
-- It adds one read-only projection and never edits or compacts source memory.

CREATE OR REPLACE FUNCTION private.get_agent_startup_packet(
  p_project_key text,
  p_task_id text
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY INVOKER
SET search_path = pg_catalog, private
AS $function$
DECLARE
  v_packet jsonb;
  v_packet_bytes integer;
BEGIN
  IF nullif(btrim(p_project_key), '') IS NULL
     OR nullif(btrim(p_task_id), '') IS NULL THEN
    RAISE EXCEPTION 'project_key and task_id are required';
  END IF;

  SELECT jsonb_build_object(
    'found', true,
    'protocol_version', s.protocol_version,
    'project_key', s.project_key,
    'project_ref', COALESCE(
      NULLIF(s.bootstrap_payload->>'project_ref', ''),
      (
        SELECT e.details #>> '{current_memory_infrastructure,project_ref}'
        FROM private.agent_continuity_events AS e
        WHERE e.project_key = s.project_key
          AND e.importance = 'critical'
          AND e.details #> '{current_memory_infrastructure,project_ref}' IS NOT NULL
        ORDER BY e.created_at DESC
        LIMIT 1
      )
    ),
    'north_star', COALESCE(
      (
        SELECT NULLIF(e.details->>'strategic_north_star', '')
        FROM private.agent_continuity_events AS e
        WHERE e.project_key = s.project_key
          AND e.event_type = 'decision'
          AND e.importance = 'critical'
          AND e.details ? 'strategic_north_star'
        ORDER BY e.created_at DESC
        LIMIT 1
      ),
      NULLIF(s.bootstrap_payload->>'north_star', '')
    ),
    'guardrails', jsonb_build_array(
      'Startup is read-only; session writes are explicit and optional.',
      'Preserve source memory; retrieve historical detail by exact reference.',
      'No production deploy, migration, merge or global distribution without owner approval.',
      'Agent aliases remain unverified until an authenticated identity gateway exists.'
    ),
    'task', jsonb_build_object(
      'task_id', t.task_id,
      'title', t.title,
      'status', t.status,
      'priority', t.priority,
      'objective', t.objective,
      'acceptance_gate', t.acceptance_gate,
      'next_action', t.next_action,
      'blocker', t.blocker,
      'dependencies', to_jsonb(t.dependencies),
      'source_refs', t.source_refs
    ),
    'latest_checkpoint', (
      SELECT jsonb_build_object(
        'checkpoint_no', c.checkpoint_no,
        'active_task_id', c.active_task_id,
        'status', c.status,
        'summary', c.summary,
        'next_action', c.next_action,
        'source_refs', c.source_refs
      )
      FROM private.agent_continuity_checkpoints AS c
      WHERE c.project_key = s.project_key
        AND c.active_task_id = t.task_id
      ORDER BY c.checkpoint_no DESC
      LIMIT 1
    ),
    'recent_events', COALESCE((
      SELECT jsonb_agg(
        jsonb_build_object(
          'event_id', e.event_id,
          'event_type', e.event_type,
          'importance', e.importance,
          'summary', e.summary,
          'source_refs', e.source_refs
        )
        ORDER BY e.created_at DESC
      )
      FROM (
        SELECT ev.event_id, ev.event_type, ev.importance,
               ev.summary, ev.source_refs, ev.created_at
        FROM private.agent_continuity_events AS ev
        WHERE ev.project_key = s.project_key
          AND (
            ev.task_id = t.task_id
            OR ev.details->>'task_id' = t.task_id
          )
          AND ev.importance IN ('high', 'critical')
        ORDER BY ev.created_at DESC
        LIMIT 3
      ) AS e
    ), '[]'::jsonb),
    'health', jsonb_build_object(
      'last_event_id', s.last_event_id,
      'needs_checkpoint', (
        s.last_checkpoint_at IS NULL
        OR EXISTS (
          SELECT 1
          FROM private.agent_continuity_events AS ev
          WHERE ev.project_key = s.project_key
            AND ev.created_at > s.last_checkpoint_at
            AND ev.event_type NOT IN ('session_started', 'context_recovered')
        )
      ),
      'open_task_count', (
        SELECT count(*)
        FROM private.agent_continuity_tasks AS q
        WHERE q.project_key = s.project_key
          AND q.status IN ('queued', 'in_progress', 'blocked', 'waiting')
      ),
      'last_verified_main_sha', COALESCE(
        s.bootstrap_payload #>> '{last_verified,main_sha}',
        s.bootstrap_payload #>> '{last_verified,merge_commit}',
        s.bootstrap_payload #>> '{last_verified,main_commit}'
      )
    )
  )
  INTO v_packet
  FROM private.agent_continuity_state AS s
  JOIN private.agent_continuity_tasks AS t
    ON t.project_key = s.project_key
   AND t.task_id = p_task_id
  WHERE s.project_key = p_project_key;

  IF v_packet IS NULL THEN
    RETURN jsonb_build_object(
      'found', false,
      'project_key', p_project_key,
      'task_id', p_task_id
    );
  END IF;

  -- Never silently truncate IDs, hashes, URLs, task gates or evidence.
  -- Oversized tasks must be slimmed at source or inspected via JIT retrieval.
  v_packet_bytes := octet_length(v_packet::text);
  IF v_packet_bytes > 4096 THEN
    RAISE EXCEPTION
      'startup packet exceeds the 4096-byte budget (% bytes); retrieve detail by reference',
      v_packet_bytes
      USING ERRCODE = '54000';
  END IF;

  RETURN v_packet;
END;
$function$;

REVOKE ALL ON FUNCTION private.get_agent_startup_packet(text, text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION private.get_agent_startup_packet(text, text)
  TO service_role;

COMMENT ON FUNCTION private.get_agent_startup_packet(text, text) IS
  'Read-only, task-scoped startup projection. STABLE/SECURITY INVOKER; max 4096 serialized bytes; never registers a session or mutates source memory.';
