-- Follow-up Coordinator-only migration: always include the authoritative P0-P8 charter and active phase plan in session startup.
-- Keeps the roadmap and exact current execution plan in the returned rehydration bundle, not just as event ID pointers.
-- Applied to Coordinator project dqbutacrhqqdlvcaheuh as migration 20261231042319.
-- No Bridge schema, scraper production, or runtime deployment is changed by this migration.

CREATE OR REPLACE FUNCTION private.get_agent_continuity_context(p_project_key text)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO 'pg_catalog', 'private'
AS $function$
  SELECT jsonb_build_object(
    'found', true,
    'protocol_version', s.protocol_version,
    'project_key', s.project_key,
    'retrieved_at', now(),
    'bootstrap', s.bootstrap_payload,
    'mission_scope', s.bootstrap_payload->'mission_scope',
    'active_task', (
      SELECT jsonb_build_object(
        'task_id', t.task_id, 'title', t.title, 'status', t.status,
        'priority', t.priority, 'objective', t.objective,
        'acceptance_gate', t.acceptance_gate, 'next_action', t.next_action,
        'blocker', t.blocker, 'dependencies', to_jsonb(t.dependencies),
        'source_refs', t.source_refs, 'metadata', t.metadata, 'updated_at', t.updated_at
      )
      FROM private.agent_continuity_tasks t
      WHERE t.project_key = s.project_key
        AND t.status IN ('in_progress','blocked')
        AND t.metadata->>'mission_scope' = 'multiagent_ecosystem'
        AND COALESCE(t.metadata->>'execution_state','') <> 'cancelled_no_dispatch'
      ORDER BY
        CASE t.status WHEN 'in_progress' THEN 0 ELSE 1 END,
        t.priority ASC, t.updated_at DESC
      LIMIT 1
    ),
    'open_tasks', COALESCE((
      SELECT jsonb_agg(to_jsonb(q) ORDER BY q.priority ASC, q.updated_at DESC)
      FROM (
        SELECT
          task_id, title, status, priority, objective, acceptance_gate,
          next_action, blocker, dependencies, source_refs, metadata, updated_at
        FROM private.agent_continuity_tasks
        WHERE project_key = s.project_key
          AND status IN ('queued','in_progress','blocked','waiting','submitted')
          AND metadata->>'mission_scope' = 'multiagent_ecosystem'
          AND COALESCE(metadata->>'execution_state','') <> 'cancelled_no_dispatch'
        ORDER BY priority ASC, updated_at DESC
        LIMIT 25
      ) q
    ), '[]'::jsonb),
    'open_task_total', (
      SELECT count(*) FROM private.agent_continuity_tasks t
      WHERE t.project_key = s.project_key
        AND t.status IN ('queued','in_progress','blocked','waiting','submitted')
        AND t.metadata->>'mission_scope' = 'multiagent_ecosystem'
        AND COALESCE(t.metadata->>'execution_state','') <> 'cancelled_no_dispatch'
    ),
    'open_tasks_truncated', (
      SELECT count(*) > 25 FROM private.agent_continuity_tasks t
      WHERE t.project_key = s.project_key
        AND t.status IN ('queued','in_progress','blocked','waiting','submitted')
        AND t.metadata->>'mission_scope' = 'multiagent_ecosystem'
        AND COALESCE(t.metadata->>'execution_state','') <> 'cancelled_no_dispatch'
    ),
    'task_status_counts', COALESCE((
      SELECT jsonb_object_agg(x.status, x.n)
      FROM (
        SELECT status, count(*) AS n
        FROM private.agent_continuity_tasks t
        WHERE t.project_key = s.project_key
          AND t.metadata->>'mission_scope' = 'multiagent_ecosystem'
          AND COALESCE(t.metadata->>'execution_state','') <> 'cancelled_no_dispatch'
        GROUP BY status
      ) x
    ), '{}'::jsonb),
    'latest_checkpoint', (
      SELECT jsonb_build_object(
        'checkpoint_no', c.checkpoint_no, 'active_task_id', c.active_task_id,
        'status', c.status, 'summary', c.summary, 'next_action', c.next_action,
        'completed_since_last', c.completed_since_last, 'blockers', c.blockers,
        'open_loops', c.open_loops, 'project_snapshot', c.project_snapshot,
        'source_refs', c.source_refs, 'created_at', c.created_at
      )
      FROM private.agent_continuity_checkpoints c
      WHERE c.project_key = s.project_key
      ORDER BY c.checkpoint_no DESC
      LIMIT 1
    ),
    'recent_events', COALESCE((
      SELECT jsonb_agg(to_jsonb(e) ORDER BY e.created_at DESC)
      FROM (
        SELECT
          ev.event_id, ev.task_id, ev.event_type, ev.importance, ev.summary,
          ev.source_refs, ev.tags, ev.created_at
        FROM private.agent_continuity_events ev
        WHERE ev.project_key = s.project_key
          AND (
            ev.event_type IN ('session_started','context_recovered','checkpoint')
            OR ev.details->>'scope_key' = 'multiagent_ecosystem'
            OR ev.details->>'methodology_id' = 'SCRAPERCREATOR-WORK-METHODOLOGY'
            OR ev.task_id = 'SC-AI-ECOSYSTEM-ROADMAP-001'
            OR EXISTS (
              SELECT 1 FROM private.agent_continuity_tasks t
              WHERE t.project_key = ev.project_key
                AND t.task_id = ev.task_id
                AND t.metadata->>'mission_scope' = 'multiagent_ecosystem'
            )
          )
        ORDER BY ev.created_at DESC
        LIMIT 12
      ) e
    ), '[]'::jsonb),
    'recent_events_metadata', jsonb_build_object(
      'is_limited_preview', true,
      'limit', 12,
      'scope_filter', 'multiagent_ecosystem',
      'warning', 'recent_events es una vista previa limitada del historial multiagente; no sustituye la lectura del evento completo por ID.'
    ),
    'rehydration_documents', jsonb_build_object(
      'authoritative_roadmap', (
        SELECT jsonb_build_object(
          'event_id', e.event_id, 'event_type', e.event_type,
          'importance', e.importance, 'summary', e.summary,
          'details', e.details, 'source_refs', e.source_refs, 'created_at', e.created_at
        )
        FROM private.agent_continuity_events e
        WHERE e.project_key = s.project_key
          AND e.event_id::text = NULLIF(s.bootstrap_payload #>> '{mission_scope,charter_event_id}', '')
        LIMIT 1
      ),
      'active_execution_plan', (
        SELECT jsonb_build_object(
          'event_id', e.event_id, 'event_type', e.event_type,
          'importance', e.importance, 'summary', e.summary,
          'details', e.details, 'source_refs', e.source_refs, 'created_at', e.created_at
        )
        FROM private.agent_continuity_events e
        WHERE e.project_key = s.project_key
          AND e.event_id::text = COALESCE(
            NULLIF(s.bootstrap_payload->>'p1_closeout_plan_event_id',''),
            NULLIF(s.bootstrap_payload #>> '{mission_scope,p1_closeout_plan_event_id}','')
          )
        LIMIT 1
      ),
      'primary_methodology', (
        SELECT jsonb_build_object(
          'event_id', e.event_id, 'event_type', e.event_type,
          'importance', e.importance, 'summary', e.summary,
          'details', e.details, 'source_refs', e.source_refs, 'created_at', e.created_at
        )
        FROM private.agent_continuity_events e
        WHERE e.project_key = s.project_key
          AND e.event_id::text = COALESCE(
            NULLIF(s.bootstrap_payload #>> '{work_methodology,event_id}', ''),
            NULLIF(s.bootstrap_payload ->> 'memory_rehydration_event_id', '')
          )
        ORDER BY e.created_at DESC
        LIMIT 1
      ),
      'active_methodology_modules', COALESCE((
        SELECT jsonb_agg(
          jsonb_build_object(
            'event_id', e.event_id, 'summary', e.summary,
            'details', e.details, 'source_refs', e.source_refs, 'created_at', e.created_at
          ) ORDER BY e.created_at DESC
        )
        FROM private.agent_continuity_events e
        WHERE e.project_key = s.project_key
          AND e.details->>'record_kind' = 'methodology_module'
          AND e.details->>'status' = 'active'
          AND (
            e.details->>'always_on' = 'true'
            OR e.details->>'scope_key' = 'multiagent_ecosystem'
          )
      ), '[]'::jsonb),
      'infrastructure_manifest', (
        SELECT jsonb_build_object(
          'event_id', e.event_id, 'event_type', e.event_type,
          'importance', e.importance, 'summary', e.summary,
          'details', e.details, 'source_refs', e.source_refs, 'created_at', e.created_at
        )
        FROM private.agent_continuity_events e
        WHERE e.project_key = s.project_key
          AND (
            e.event_id::text = COALESCE(
              NULLIF(s.bootstrap_payload ->> 'infrastructure_manifest_event_id', ''),
              NULLIF(s.bootstrap_payload #>> '{infrastructure_index,manifest_event_id}', '')
            )
            OR (
              e.details->>'record_kind' = 'infrastructure_manifest'
              AND e.details->>'status' = 'active'
            )
          )
        ORDER BY
          CASE
            WHEN e.event_id::text = COALESCE(
              NULLIF(s.bootstrap_payload ->> 'infrastructure_manifest_event_id', ''),
              NULLIF(s.bootstrap_payload #>> '{infrastructure_index,manifest_event_id}', '')
            ) THEN 0 ELSE 1
          END,
          e.created_at DESC
        LIMIT 1
      ),
      'retrieval_diagnostics', jsonb_build_object(
        'scope_filter', 'multiagent_ecosystem',
        'authoritative_roadmap_event_id', NULLIF(s.bootstrap_payload #>> '{mission_scope,charter_event_id}', ''),
        'authoritative_roadmap_resolved', EXISTS (
          SELECT 1 FROM private.agent_continuity_events e
          WHERE e.project_key = s.project_key
            AND e.event_id::text = NULLIF(s.bootstrap_payload #>> '{mission_scope,charter_event_id}', '')
        ),
        'active_execution_plan_event_id', COALESCE(
          NULLIF(s.bootstrap_payload->>'p1_closeout_plan_event_id',''),
          NULLIF(s.bootstrap_payload #>> '{mission_scope,p1_closeout_plan_event_id}','')
        ),
        'active_execution_plan_resolved', EXISTS (
          SELECT 1 FROM private.agent_continuity_events e
          WHERE e.project_key = s.project_key
            AND e.event_id::text = COALESCE(
              NULLIF(s.bootstrap_payload->>'p1_closeout_plan_event_id',''),
              NULLIF(s.bootstrap_payload #>> '{mission_scope,p1_closeout_plan_event_id}','')
            )
        ),
        'methodology_pointer', COALESCE(
          s.bootstrap_payload #>> '{work_methodology,event_id}',
          s.bootstrap_payload ->> 'memory_rehydration_event_id'
        ),
        'primary_methodology_resolved', EXISTS (
          SELECT 1 FROM private.agent_continuity_events e
          WHERE e.project_key = s.project_key
            AND e.event_id::text = COALESCE(
              NULLIF(s.bootstrap_payload #>> '{work_methodology,event_id}', ''),
              NULLIF(s.bootstrap_payload ->> 'memory_rehydration_event_id', '')
            )
        ),
        'active_methodology_modules_loaded', (
          SELECT count(*) FROM private.agent_continuity_events e
          WHERE e.project_key = s.project_key
            AND e.details->>'record_kind' = 'methodology_module'
            AND e.details->>'status' = 'active'
            AND (
              e.details->>'always_on' = 'true'
              OR e.details->>'scope_key' = 'multiagent_ecosystem'
            )
        ),
        'infrastructure_pointer', COALESCE(
          s.bootstrap_payload ->> 'infrastructure_manifest_event_id',
          s.bootstrap_payload #>> '{infrastructure_index,manifest_event_id}'
        ),
        'infrastructure_manifest_resolved', EXISTS (
          SELECT 1 FROM private.agent_continuity_events e
          WHERE e.project_key = s.project_key
            AND (
              e.event_id::text = COALESCE(
                NULLIF(s.bootstrap_payload ->> 'infrastructure_manifest_event_id', ''),
                NULLIF(s.bootstrap_payload #>> '{infrastructure_index,manifest_event_id}', '')
              )
              OR (
                e.details->>'record_kind' = 'infrastructure_manifest'
                AND e.details->>'status' = 'active'
              )
            )
        ),
        'scoped_open_task_total', (
          SELECT count(*) FROM private.agent_continuity_tasks t
          WHERE t.project_key = s.project_key
            AND t.status IN ('queued','in_progress','blocked','waiting','submitted')
            AND t.metadata->>'mission_scope' = 'multiagent_ecosystem'
            AND COALESCE(t.metadata->>'execution_state','') <> 'cancelled_no_dispatch'
        ),
        'out_of_scope_open_task_count', (
          SELECT count(*) FROM private.agent_continuity_tasks t
          WHERE t.project_key = s.project_key
            AND t.status IN ('queued','in_progress','blocked','waiting','submitted')
            AND COALESCE(t.metadata->>'mission_scope','') <> 'multiagent_ecosystem'
        ),
        'scoped_submitted_task_count', (
          SELECT count(*) FROM private.agent_continuity_tasks t
          WHERE t.project_key = s.project_key
            AND t.status = 'submitted'
            AND t.metadata->>'mission_scope' = 'multiagent_ecosystem'
            AND COALESCE(t.metadata->>'execution_state','') <> 'cancelled_no_dispatch'
        ),
        'scoped_tasks_truncated', (
          SELECT count(*) > 25 FROM private.agent_continuity_tasks t
          WHERE t.project_key = s.project_key
            AND t.status IN ('queued','in_progress','blocked','waiting','submitted')
            AND t.metadata->>'mission_scope' = 'multiagent_ecosystem'
            AND COALESCE(t.metadata->>'execution_state','') <> 'cancelled_no_dispatch'
        )
      )
    ),
    'health', jsonb_build_object(
      'last_session_started_at', s.last_session_started_at,
      'last_checkpoint_at', s.last_checkpoint_at,
      'last_event_id', s.last_event_id,
      'events_since_checkpoint', (
        SELECT count(*) FROM private.agent_continuity_events e
        WHERE e.project_key = s.project_key
          AND e.created_at > COALESCE(s.last_checkpoint_at, '-infinity'::timestamptz)
          AND (
            e.event_type IN ('session_started','context_recovered','checkpoint')
            OR e.details->>'scope_key' = 'multiagent_ecosystem'
            OR e.details->>'methodology_id' = 'SCRAPERCREATOR-WORK-METHODOLOGY'
            OR e.task_id = 'SC-AI-ECOSYSTEM-ROADMAP-001'
            OR EXISTS (
              SELECT 1 FROM private.agent_continuity_tasks t
              WHERE t.project_key = e.project_key
                AND t.task_id = e.task_id
                AND t.metadata->>'mission_scope' = 'multiagent_ecosystem'
            )
          )
          AND e.event_type NOT IN ('session_started','context_recovered')
      ),
      'needs_checkpoint', (
        s.last_checkpoint_at IS NULL OR EXISTS (
          SELECT 1 FROM private.agent_continuity_events e
          WHERE e.project_key = s.project_key
            AND e.created_at > s.last_checkpoint_at
            AND e.event_type NOT IN ('session_started','context_recovered')
            AND (
              e.details->>'scope_key' = 'multiagent_ecosystem'
              OR e.details->>'methodology_id' = 'SCRAPERCREATOR-WORK-METHODOLOGY'
              OR e.task_id = 'SC-AI-ECOSYSTEM-ROADMAP-001'
              OR e.event_type='checkpoint'
              OR EXISTS (
                SELECT 1 FROM private.agent_continuity_tasks t
                WHERE t.project_key = e.project_key
                  AND t.task_id = e.task_id
                  AND t.metadata->>'mission_scope' = 'multiagent_ecosystem'
              )
            )
        )
      ),
      'open_task_count', (
        SELECT count(*) FROM private.agent_continuity_tasks t
        WHERE t.project_key = s.project_key
          AND t.status IN ('queued','in_progress','blocked','waiting','submitted')
          AND t.metadata->>'mission_scope' = 'multiagent_ecosystem'
          AND COALESCE(t.metadata->>'execution_state','') <> 'cancelled_no_dispatch'
      ),
      'submitted_task_count', (
        SELECT count(*) FROM private.agent_continuity_tasks t
        WHERE t.project_key = s.project_key
          AND t.status = 'submitted'
          AND t.metadata->>'mission_scope' = 'multiagent_ecosystem'
          AND COALESCE(t.metadata->>'execution_state','') <> 'cancelled_no_dispatch'
      ),
      'open_tasks_truncated', (
        SELECT count(*) > 25 FROM private.agent_continuity_tasks t
        WHERE t.project_key = s.project_key
          AND t.status IN ('queued','in_progress','blocked','waiting','submitted')
          AND t.metadata->>'mission_scope' = 'multiagent_ecosystem'
          AND COALESCE(t.metadata->>'execution_state','') <> 'cancelled_no_dispatch'
      ),
      'out_of_scope_open_task_count', (
        SELECT count(*) FROM private.agent_continuity_tasks t
        WHERE t.project_key = s.project_key
          AND t.status IN ('queued','in_progress','blocked','waiting','submitted')
          AND COALESCE(t.metadata->>'mission_scope','') <> 'multiagent_ecosystem'
      )
    )
  )
  FROM private.agent_continuity_state s
  WHERE s.project_key = p_project_key;
$function$

