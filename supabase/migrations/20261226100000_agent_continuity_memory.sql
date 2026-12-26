-- Persistent agent continuity protocol for SCRAPERCREATOR.
-- Long-form project_memory remains the historical archive; this is the compact operational layer.

CREATE SCHEMA IF NOT EXISTS private;
GRANT USAGE ON SCHEMA private TO service_role;

CREATE TABLE IF NOT EXISTS private.agent_continuity_state (
  project_key text PRIMARY KEY CHECK (length(btrim(project_key)) BETWEEN 1 AND 128),
  protocol_version smallint NOT NULL DEFAULT 1 CHECK (protocol_version > 0),
  bootstrap_payload jsonb NOT NULL DEFAULT '{}'::jsonb CHECK (jsonb_typeof(bootstrap_payload) = 'object'),
  last_session_started_at timestamptz,
  last_checkpoint_at timestamptz,
  last_event_id uuid,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS private.agent_continuity_tasks (
  project_key text NOT NULL REFERENCES private.agent_continuity_state(project_key) ON DELETE CASCADE,
  task_id text NOT NULL CHECK (length(btrim(task_id)) BETWEEN 1 AND 128),
  title text NOT NULL CHECK (length(btrim(title)) BETWEEN 1 AND 500),
  status text NOT NULL DEFAULT 'queued' CHECK (status IN ('queued','in_progress','blocked','waiting','completed','cancelled')),
  priority smallint NOT NULL DEFAULT 3 CHECK (priority BETWEEN 1 AND 5),
  objective text NOT NULL DEFAULT '',
  acceptance_gate text NOT NULL DEFAULT '',
  next_action text NOT NULL DEFAULT '',
  blocker text,
  dependencies text[] NOT NULL DEFAULT ARRAY[]::text[],
  source_refs jsonb NOT NULL DEFAULT '{}'::jsonb CHECK (jsonb_typeof(source_refs) = 'object'),
  metadata jsonb NOT NULL DEFAULT '{}'::jsonb CHECK (jsonb_typeof(metadata) = 'object'),
  started_at timestamptz,
  completed_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (project_key, task_id)
);

CREATE INDEX IF NOT EXISTS agent_continuity_tasks_queue_idx
  ON private.agent_continuity_tasks (project_key, status, priority, updated_at DESC);

CREATE TABLE IF NOT EXISTS private.agent_continuity_events (
  event_id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  project_key text NOT NULL REFERENCES private.agent_continuity_state(project_key) ON DELETE CASCADE,
  task_id text,
  event_type text NOT NULL CHECK (event_type IN (
    'session_started','context_recovered','decision','progress','blocker',
    'test_result','deployment','incident','lesson','scope_change',
    'task_created','task_updated','task_completed','checkpoint','memory_repair'
  )),
  importance text NOT NULL DEFAULT 'normal' CHECK (importance IN ('low','normal','high','critical')),
  summary text NOT NULL CHECK (length(btrim(summary)) BETWEEN 1 AND 2000),
  details jsonb NOT NULL DEFAULT '{}'::jsonb CHECK (jsonb_typeof(details) = 'object'),
  source_refs jsonb NOT NULL DEFAULT '{}'::jsonb CHECK (jsonb_typeof(source_refs) = 'object'),
  tags text[] NOT NULL DEFAULT ARRAY[]::text[],
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS agent_continuity_events_recent_idx
  ON private.agent_continuity_events (project_key, created_at DESC);
CREATE INDEX IF NOT EXISTS agent_continuity_events_task_idx
  ON private.agent_continuity_events (project_key, task_id, created_at DESC);

CREATE TABLE IF NOT EXISTS private.agent_continuity_checkpoints (
  checkpoint_id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  project_key text NOT NULL REFERENCES private.agent_continuity_state(project_key) ON DELETE CASCADE,
  checkpoint_no integer NOT NULL CHECK (checkpoint_no > 0),
  active_task_id text,
  status text NOT NULL DEFAULT 'in_progress' CHECK (status IN ('in_progress','blocked','handoff','completed','idle')),
  summary text NOT NULL CHECK (length(btrim(summary)) BETWEEN 1 AND 4000),
  next_action text NOT NULL CHECK (length(btrim(next_action)) BETWEEN 1 AND 2000),
  completed_since_last text NOT NULL DEFAULT '',
  blockers jsonb NOT NULL DEFAULT '[]'::jsonb CHECK (jsonb_typeof(blockers) = 'array'),
  open_loops jsonb NOT NULL DEFAULT '[]'::jsonb CHECK (jsonb_typeof(open_loops) = 'array'),
  project_snapshot jsonb NOT NULL DEFAULT '{}'::jsonb CHECK (jsonb_typeof(project_snapshot) = 'object'),
  source_refs jsonb NOT NULL DEFAULT '{}'::jsonb CHECK (jsonb_typeof(source_refs) = 'object'),
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (project_key, checkpoint_no)
);

CREATE INDEX IF NOT EXISTS agent_continuity_checkpoints_recent_idx
  ON private.agent_continuity_checkpoints (project_key, checkpoint_no DESC);

ALTER TABLE private.agent_continuity_state ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.agent_continuity_tasks ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.agent_continuity_events ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.agent_continuity_checkpoints ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE
  private.agent_continuity_state,
  private.agent_continuity_tasks,
  private.agent_continuity_events,
  private.agent_continuity_checkpoints
FROM PUBLIC, anon, authenticated;

GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE
  private.agent_continuity_state,
  private.agent_continuity_tasks,
  private.agent_continuity_events,
  private.agent_continuity_checkpoints
TO service_role;

GRANT USAGE, SELECT ON SEQUENCE private.agent_continuity_checkpoints_checkpoint_id_seq TO service_role;

CREATE OR REPLACE FUNCTION private.get_agent_continuity_context(p_project_key text)
RETURNS jsonb
LANGUAGE sql STABLE SECURITY INVOKER
SET search_path = pg_catalog, private
AS $function$
  SELECT jsonb_build_object(
    'found', true,
    'protocol_version', s.protocol_version,
    'project_key', s.project_key,
    'retrieved_at', now(),
    'bootstrap', s.bootstrap_payload,
    'active_task', (
      SELECT jsonb_build_object(
        'task_id', t.task_id, 'title', t.title, 'status', t.status,
        'priority', t.priority, 'objective', t.objective,
        'acceptance_gate', t.acceptance_gate, 'next_action', t.next_action,
        'blocker', t.blocker, 'dependencies', to_jsonb(t.dependencies),
        'source_refs', t.source_refs, 'updated_at', t.updated_at
      )
      FROM private.agent_continuity_tasks t
      WHERE t.project_key = s.project_key AND t.status IN ('in_progress','blocked')
      ORDER BY t.priority ASC, t.updated_at DESC LIMIT 1
    ),
    'open_tasks', COALESCE((
      SELECT jsonb_agg(to_jsonb(q) ORDER BY q.priority ASC, q.updated_at DESC)
      FROM (
        SELECT task_id,title,status,priority,next_action,blocker,dependencies,source_refs,updated_at
        FROM private.agent_continuity_tasks
        WHERE project_key = s.project_key AND status IN ('queued','in_progress','blocked','waiting')
        ORDER BY priority ASC, updated_at DESC LIMIT 12
      ) q
    ), '[]'::jsonb),
    'latest_checkpoint', (
      SELECT jsonb_build_object(
        'checkpoint_no',c.checkpoint_no,'active_task_id',c.active_task_id,'status',c.status,
        'summary',c.summary,'next_action',c.next_action,'completed_since_last',c.completed_since_last,
        'blockers',c.blockers,'open_loops',c.open_loops,'project_snapshot',c.project_snapshot,
        'source_refs',c.source_refs,'created_at',c.created_at
      )
      FROM private.agent_continuity_checkpoints c
      WHERE c.project_key = s.project_key
      ORDER BY c.checkpoint_no DESC LIMIT 1
    ),
    'recent_events', COALESCE((
      SELECT jsonb_agg(to_jsonb(e) ORDER BY e.created_at DESC)
      FROM (
        SELECT event_id,task_id,event_type,importance,summary,source_refs,tags,created_at
        FROM private.agent_continuity_events
        WHERE project_key = s.project_key
        ORDER BY created_at DESC LIMIT 12
      ) e
    ), '[]'::jsonb),
    'health', jsonb_build_object(
      'last_session_started_at',s.last_session_started_at,
      'last_checkpoint_at',s.last_checkpoint_at,
      'last_event_id',s.last_event_id,
      'events_since_checkpoint',(
        SELECT count(*) FROM private.agent_continuity_events e
        WHERE e.project_key=s.project_key
          AND e.created_at > COALESCE(s.last_checkpoint_at,'-infinity'::timestamptz)
          AND e.event_type NOT IN ('session_started','context_recovered')
      ),
      'needs_checkpoint',(
        s.last_checkpoint_at IS NULL OR EXISTS (
          SELECT 1 FROM private.agent_continuity_events e
          WHERE e.project_key=s.project_key AND e.created_at>s.last_checkpoint_at
            AND e.event_type NOT IN ('session_started','context_recovered')
        )
      ),
      'open_task_count',(
        SELECT count(*) FROM private.agent_continuity_tasks t
        WHERE t.project_key=s.project_key AND t.status IN ('queued','in_progress','blocked','waiting')
      )
    )
  )
  FROM private.agent_continuity_state s
  WHERE s.project_key=p_project_key;
$function$;

CREATE OR REPLACE FUNCTION private.begin_agent_session(p_project_key text)
RETURNS jsonb
LANGUAGE plpgsql SECURITY INVOKER
SET search_path = pg_catalog, private
AS $function$
DECLARE v_event_id uuid;
BEGIN
  IF nullif(btrim(p_project_key),'') IS NULL THEN RAISE EXCEPTION 'project_key is required'; END IF;
  INSERT INTO private.agent_continuity_state(project_key) VALUES (p_project_key)
  ON CONFLICT (project_key) DO NOTHING;

  INSERT INTO private.agent_continuity_events(project_key,event_type,importance,summary)
  VALUES (p_project_key,'session_started','normal',
          'Continuity bootstrap requested for project ' || p_project_key)
  RETURNING event_id INTO v_event_id;

  UPDATE private.agent_continuity_state
  SET last_session_started_at=now(),last_event_id=v_event_id,updated_at=now()
  WHERE project_key=p_project_key;

  RETURN private.get_agent_continuity_context(p_project_key);
END;
$function$;

CREATE OR REPLACE FUNCTION private.record_agent_continuity_event(
  p_project_key text,
  p_event_type text,
  p_summary text,
  p_details jsonb DEFAULT '{}'::jsonb,
  p_task_id text DEFAULT NULL,
  p_importance text DEFAULT 'normal',
  p_source_refs jsonb DEFAULT '{}'::jsonb,
  p_tags text[] DEFAULT ARRAY[]::text[]
)
RETURNS uuid
LANGUAGE plpgsql SECURITY INVOKER
SET search_path = pg_catalog, private
AS $function$
DECLARE v_event_id uuid;
BEGIN
  IF nullif(btrim(p_project_key),'') IS NULL OR nullif(btrim(p_summary),'') IS NULL THEN
    RAISE EXCEPTION 'project_key and summary are required';
  END IF;
  IF length(p_summary)>2000 THEN RAISE EXCEPTION 'summary exceeds 2000 characters'; END IF;
  IF jsonb_typeof(COALESCE(p_details,'{}'::jsonb))<>'object'
     OR jsonb_typeof(COALESCE(p_source_refs,'{}'::jsonb))<>'object' THEN
    RAISE EXCEPTION 'details and source_refs must be JSON objects';
  END IF;

  INSERT INTO private.agent_continuity_state(project_key) VALUES (p_project_key)
  ON CONFLICT (project_key) DO NOTHING;

  INSERT INTO private.agent_continuity_events(
    project_key,task_id,event_type,importance,summary,details,source_refs,tags
  )
  VALUES (
    p_project_key,p_task_id,p_event_type,p_importance,p_summary,
    COALESCE(p_details,'{}'::jsonb),COALESCE(p_source_refs,'{}'::jsonb),COALESCE(p_tags,ARRAY[]::text[])
  )
  RETURNING event_id INTO v_event_id;

  UPDATE private.agent_continuity_state
  SET last_event_id=v_event_id,updated_at=now()
  WHERE project_key=p_project_key;
  RETURN v_event_id;
END;
$function$;

CREATE OR REPLACE FUNCTION private.upsert_agent_continuity_task(p_task jsonb)
RETURNS jsonb
LANGUAGE plpgsql SECURITY INVOKER
SET search_path = pg_catalog, private
AS $function$
DECLARE
  v_project_key text;
  v_task_id text;
  v_title text;
  v_status text;
  v_priority smallint;
  v_existing boolean;
  v_task private.agent_continuity_tasks%ROWTYPE;
  v_event_id uuid;
  v_event_type text;
BEGIN
  IF jsonb_typeof(p_task)<>'object' THEN RAISE EXCEPTION 'task must be a JSON object'; END IF;
  v_project_key := nullif(btrim(p_task->>'project_key'),'');
  v_task_id := nullif(btrim(p_task->>'task_id'),'');
  v_title := nullif(btrim(p_task->>'title'),'');
  v_status := COALESCE(NULLIF(p_task->>'status',''),'queued');
  v_priority := COALESCE(NULLIF(p_task->>'priority','')::smallint,3);

  IF v_project_key IS NULL OR v_task_id IS NULL OR v_title IS NULL THEN
    RAISE EXCEPTION 'project_key, task_id and title are required';
  END IF;
  IF v_priority NOT BETWEEN 1 AND 5 THEN RAISE EXCEPTION 'priority must be between 1 and 5'; END IF;
  IF jsonb_typeof(COALESCE(p_task->'source_refs','{}'::jsonb))<>'object'
     OR jsonb_typeof(COALESCE(p_task->'metadata','{}'::jsonb))<>'object'
     OR jsonb_typeof(COALESCE(p_task->'dependencies','[]'::jsonb))<>'array' THEN
    RAISE EXCEPTION 'source_refs and metadata must be objects; dependencies must be an array';
  END IF;

  INSERT INTO private.agent_continuity_state(project_key) VALUES (v_project_key)
  ON CONFLICT (project_key) DO NOTHING;
  SELECT EXISTS(
    SELECT 1 FROM private.agent_continuity_tasks WHERE project_key=v_project_key AND task_id=v_task_id
  ) INTO v_existing;

  INSERT INTO private.agent_continuity_tasks(
    project_key,task_id,title,status,priority,objective,acceptance_gate,next_action,
    blocker,dependencies,source_refs,metadata,started_at,completed_at
  )
  VALUES (
    v_project_key,v_task_id,v_title,v_status,v_priority,
    COALESCE(p_task->>'objective',''),COALESCE(p_task->>'acceptance_gate',''),
    COALESCE(p_task->>'next_action',''),NULLIF(p_task->>'blocker',''),
    ARRAY(SELECT jsonb_array_elements_text(COALESCE(p_task->'dependencies','[]'::jsonb))),
    COALESCE(p_task->'source_refs','{}'::jsonb),COALESCE(p_task->'metadata','{}'::jsonb),
    CASE WHEN v_status='in_progress' THEN now() ELSE NULL END,
    CASE WHEN v_status='completed' THEN now() ELSE NULL END
  )
  ON CONFLICT (project_key,task_id) DO UPDATE SET
    title=EXCLUDED.title,status=EXCLUDED.status,priority=EXCLUDED.priority,
    objective=EXCLUDED.objective,acceptance_gate=EXCLUDED.acceptance_gate,
    next_action=EXCLUDED.next_action,blocker=EXCLUDED.blocker,
    dependencies=EXCLUDED.dependencies,source_refs=EXCLUDED.source_refs,metadata=EXCLUDED.metadata,
    started_at=CASE WHEN EXCLUDED.status='in_progress'
      THEN COALESCE(private.agent_continuity_tasks.started_at,now())
      ELSE private.agent_continuity_tasks.started_at END,
    completed_at=CASE WHEN EXCLUDED.status='completed'
      THEN COALESCE(private.agent_continuity_tasks.completed_at,now()) ELSE NULL END,
    updated_at=now()
  RETURNING * INTO v_task;

  v_event_type := CASE WHEN v_status='completed' THEN 'task_completed'
                       WHEN v_existing THEN 'task_updated' ELSE 'task_created' END;
  INSERT INTO private.agent_continuity_events(
    project_key,task_id,event_type,importance,summary,details,source_refs
  )
  VALUES (
    v_project_key,v_task_id,v_event_type,
    CASE WHEN v_status IN ('blocked','in_progress') THEN 'high' ELSE 'normal' END,
    'Task '||v_task_id||' ('||v_status||'): '||v_title,
    jsonb_build_object('status',v_status,'priority',v_priority,
      'next_action',COALESCE(p_task->>'next_action',''),'blocker',NULLIF(p_task->>'blocker','')),
    COALESCE(p_task->'source_refs','{}'::jsonb)
  )
  RETURNING event_id INTO v_event_id;

  UPDATE private.agent_continuity_state
  SET last_event_id=v_event_id,updated_at=now()
  WHERE project_key=v_project_key;

  RETURN jsonb_build_object('task',to_jsonb(v_task),'event_id',v_event_id,'created',NOT v_existing);
END;
$function$;

CREATE OR REPLACE FUNCTION private.save_agent_continuity_checkpoint(
  p_project_key text,
  p_checkpoint jsonb
)
RETURNS jsonb
LANGUAGE plpgsql SECURITY INVOKER
SET search_path = pg_catalog, private
AS $function$
DECLARE
  v_summary text;
  v_next_action text;
  v_active_task_id text;
  v_status text;
  v_checkpoint_no integer;
  v_checkpoint_id bigint;
  v_event_id uuid;
  v_state private.agent_continuity_state%ROWTYPE;
BEGIN
  IF nullif(btrim(p_project_key),'') IS NULL OR jsonb_typeof(p_checkpoint)<>'object' THEN
    RAISE EXCEPTION 'project_key and checkpoint object are required';
  END IF;
  v_summary := nullif(btrim(p_checkpoint->>'summary'),'');
  v_next_action := nullif(btrim(p_checkpoint->>'next_action'),'');
  v_active_task_id := nullif(btrim(p_checkpoint->>'active_task_id'),'');
  v_status := COALESCE(NULLIF(p_checkpoint->>'status',''),'in_progress');
  IF v_summary IS NULL OR v_next_action IS NULL THEN
    RAISE EXCEPTION 'checkpoint summary and next_action are required';
  END IF;
  IF length(v_summary)>4000 OR length(v_next_action)>2000 THEN
    RAISE EXCEPTION 'checkpoint summary or next_action exceeds its size limit';
  END IF;
  IF jsonb_typeof(COALESCE(p_checkpoint->'blockers','[]'::jsonb))<>'array'
     OR jsonb_typeof(COALESCE(p_checkpoint->'open_loops','[]'::jsonb))<>'array'
     OR jsonb_typeof(COALESCE(p_checkpoint->'project_snapshot','{}'::jsonb))<>'object'
     OR jsonb_typeof(COALESCE(p_checkpoint->'source_refs','{}'::jsonb))<>'object' THEN
    RAISE EXCEPTION 'blockers/open_loops must be arrays; snapshot/source_refs must be objects';
  END IF;

  INSERT INTO private.agent_continuity_state(project_key) VALUES (p_project_key)
  ON CONFLICT (project_key) DO NOTHING;
  SELECT * INTO v_state FROM private.agent_continuity_state
  WHERE project_key=p_project_key FOR UPDATE;

  SELECT COALESCE(max(checkpoint_no),0)+1 INTO v_checkpoint_no
  FROM private.agent_continuity_checkpoints WHERE project_key=p_project_key;

  INSERT INTO private.agent_continuity_checkpoints(
    project_key,checkpoint_no,active_task_id,status,summary,next_action,
    completed_since_last,blockers,open_loops,project_snapshot,source_refs
  )
  VALUES (
    p_project_key,v_checkpoint_no,v_active_task_id,v_status,v_summary,v_next_action,
    COALESCE(p_checkpoint->>'completed_since_last',''),
    COALESCE(p_checkpoint->'blockers','[]'::jsonb),
    COALESCE(p_checkpoint->'open_loops','[]'::jsonb),
    COALESCE(p_checkpoint->'project_snapshot','{}'::jsonb),
    COALESCE(p_checkpoint->'source_refs','{}'::jsonb)
  )
  RETURNING checkpoint_id INTO v_checkpoint_id;

  INSERT INTO private.agent_continuity_events(
    project_key,task_id,event_type,importance,summary,details,source_refs
  )
  VALUES (
    p_project_key,v_active_task_id,'checkpoint','high',v_summary,
    jsonb_build_object('checkpoint_no',v_checkpoint_no,'next_action',v_next_action,
      'status',v_status,'blockers',COALESCE(p_checkpoint->'blockers','[]'::jsonb),
      'open_loops',COALESCE(p_checkpoint->'open_loops','[]'::jsonb)),
    COALESCE(p_checkpoint->'source_refs','{}'::jsonb)
  )
  RETURNING event_id INTO v_event_id;

  UPDATE private.agent_continuity_state
  SET last_checkpoint_at=now(),last_event_id=v_event_id,
      bootstrap_payload=bootstrap_payload || jsonb_build_object(
        'last_checkpoint_summary',v_summary,'next_action',v_next_action,
        'active_task_id',v_active_task_id,'checkpoint_status',v_status
      ),
      updated_at=now()
  WHERE project_key=p_project_key;

  RETURN jsonb_build_object('checkpoint_id',v_checkpoint_id,'checkpoint_no',v_checkpoint_no,
    'event_id',v_event_id,'saved_at',now(),'status',v_status,'next_action',v_next_action);
END;
$function$;

REVOKE ALL ON FUNCTION private.get_agent_continuity_context(text) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION private.begin_agent_session(text) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION private.record_agent_continuity_event(text,text,text,jsonb,text,text,jsonb,text[]) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION private.upsert_agent_continuity_task(jsonb) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION private.save_agent_continuity_checkpoint(text,jsonb) FROM PUBLIC,anon,authenticated;

GRANT EXECUTE ON FUNCTION private.get_agent_continuity_context(text) TO service_role;
GRANT EXECUTE ON FUNCTION private.begin_agent_session(text) TO service_role;
GRANT EXECUTE ON FUNCTION private.record_agent_continuity_event(text,text,text,jsonb,text,text,jsonb,text[]) TO service_role;
GRANT EXECUTE ON FUNCTION private.upsert_agent_continuity_task(jsonb) TO service_role;
GRANT EXECUTE ON FUNCTION private.save_agent_continuity_checkpoint(text,jsonb) TO service_role;

COMMENT ON TABLE private.agent_continuity_state IS
  'Compact per-project startup packet and session/checkpoint pointers; do not place full historical transcripts here.';
COMMENT ON TABLE private.agent_continuity_tasks IS
  'Authoritative task queue with priorities, dependencies, acceptance gates, blockers and exact next actions.';
COMMENT ON TABLE private.agent_continuity_events IS
  'Append-only concise decisions, progress, test results, deployments, blockers, lessons and session events. Never store hidden chain-of-thought.';
COMMENT ON TABLE private.agent_continuity_checkpoints IS
  'Numbered durable handoff snapshots recording verified state and the next exact operation.';
