# SCRAPERCREATOR agent continuity protocol

## Purpose

Prevent project work from being reconstructed from a large chat transcript after a context reset. Supabase is the operational memory source; GitHub is the source for code and version history; the chat is the reasoning and execution interface.

The legacy `private.project_memory.summary/current_state` remains the long-form archive. It is not the normal startup payload. The compact operational layer is:

- `private.agent_continuity_state`: small bootstrap payload and session/checkpoint pointers.
- `private.agent_continuity_tasks`: authoritative ordered task queue.
- `private.agent_continuity_events`: append-only facts, decisions, tests, blockers, deployments and lessons.
- `private.agent_continuity_checkpoints`: compact handoff snapshots with an exact next action.

All objects are private, RLS-enabled, inaccessible to `anon` and `authenticated`, and granted to `service_role` only.

## Mandatory session-start handshake

At the beginning of **every new SCRAPERCREATOR chat**, before analysis, code inspection or asking the user to repeat context, call:

```sql
select private.begin_agent_session('scrapercreator');
```

Use the returned JSON as the startup packet. It contains the project objective and guardrails, active task, up to 12 open tasks, latest checkpoint, up to 12 recent event summaries, and a `needs_checkpoint` signal.

Do not read the 100 KB legacy project summary as the default startup path. Read it or older `project_work_log` rows only when the compact packet names a task/decision that requires historical detail. Verify mutable GitHub and production state live when needed.

If the handshake fails, explicitly say continuity recovery failed. Do not pretend context was recovered, invent the active task, or ask the user to repeat facts already available elsewhere.

## When memory must be written

A memory write is required when any of these happen:

| Trigger | Required write |
|---|---|
| A task is created, reprioritized, started, blocked, resumed or completed | `upsert_agent_continuity_task` |
| An architectural/product decision is made | `record_agent_continuity_event('decision', ...)` |
| A test/CI/production check returns a result | `record_agent_continuity_event('test_result' or 'deployment', ...)` |
| An implementation milestone changes files, schema or runtime | `record_agent_continuity_event('progress', ...)` plus checkpoint when next action changes |
| A blocker, incident, failed hypothesis or important lesson is found | `record_agent_continuity_event('blocker' / 'incident' / 'lesson', ...)` |
| Prior memory is wrong, incomplete or superseded | `record_agent_continuity_event('memory_repair', ...)` and update the task/bootstrap |
| Work hands off unfinished or a substantial session ends | `save_agent_continuity_checkpoint` |

Do not save hidden chain-of-thought. Save concise, auditable facts: what changed, why a decision was made, evidence, exact test result, deployment status, files/PRs/commits, blocker and next action.

## Write operations

### Record a durable event

```sql
select private.record_agent_continuity_event(
  'scrapercreator',
  'test_result',
  'CI #NN passed: X checks, zero failures.',
  '{"run_id":123,"commit":"<sha>"}'::jsonb,
  'SC-TASK-ID',
  'high',
  '{"url":"https://github.com/renderscraper1/SCRAPERCREATOR/actions/runs/123"}'::jsonb,
  array['ci','verification']
);
```

Valid event types include `decision`, `progress`, `blocker`, `test_result`, `deployment`, `incident`, `lesson`, `scope_change` and `memory_repair`, plus system-generated session/task/checkpoint types.

### Maintain the task queue

```sql
select private.upsert_agent_continuity_task(
  '{
    "project_key":"scrapercreator",
    "task_id":"SC-EXAMPLE-001",
    "title":"Short outcome-oriented task title",
    "status":"in_progress",
    "priority":1,
    "objective":"The generalizable weakness/capability being addressed.",
    "acceptance_gate":"A measurable result that proves completion.",
    "next_action":"The exact next operation.",
    "blocker":null,
    "dependencies":[],
    "source_refs":{"pr":"https://github.com/..."}
  }'::jsonb
);
```

Priority is 1 (highest) through 5 (lowest). Status is `queued`, `in_progress`, `blocked`, `waiting`, `completed` or `cancelled`. Keep one principal active task; secondary tasks must be queued or explicitly blocked by it. Update the same task ID instead of creating duplicates.

### Save a handoff checkpoint

```sql
select private.save_agent_continuity_checkpoint(
  'scrapercreator',
  '{
    "active_task_id":"SC-EXAMPLE-001",
    "status":"in_progress",
    "summary":"What is verified now, what changed, and what remains.",
    "next_action":"The exact next tool call or implementation step.",
    "completed_since_last":"Specific completed work and test outcomes.",
    "blockers":[],
    "open_loops":[],
    "project_snapshot":{"maturity_pct":38,"deployed_version":"..."},
    "source_refs":{"pr":"https://github.com/...","commit":"<sha>"}
  }'::jsonb
);
```

Save a checkpoint at task transitions, after substantive implementation/verification milestones, and before handing work to another chat. A response is not considered handed off until the checkpoint is read back and verified.

## Per-turn operating loop

1. **Receive:** read the compact context packet first.
2. **Select:** identify the single principal task and its acceptance gate.
3. **Work:** verify mutable state before changing it; do not re-investigate unrelated history.
4. **Write while working:** persist decisions, test outcomes, blockers and task transitions as they happen, not only at the end.
5. **Checkpoint:** save an exact handoff summary and next action after meaningful progress and before ending a substantial session.
6. **Verify:** call `get_agent_continuity_context` and confirm the event/checkpoint appears.
7. **Report:** tell the user what changed, what was verified, what did not change, and the next action. Never claim a write succeeded until Supabase confirms it.

## Why this is not an automatic background mind

The database guarantees structured storage and provides a one-call handoff packet. It cannot independently observe a ChatGPT conversation or force a model to call it after every message. Therefore the agent must execute this handshake at session start and the write rules during work. Repository-level `AGENTS.md` repeats the requirement for code-agent sessions. Any future supported automation should call the same entry point rather than create a second memory system.

## Continuity acceptance criteria

- One call returns active task, prioritized open tasks, latest checkpoint, recent events and whether a checkpoint is due.
- No startup path requires reading the long-form project summary.
- Every task mutation writes an associated event.
- Every checkpoint is numbered and includes the exact next action.
- Events are append-only; corrections add a new event rather than silently rewriting history.
- `anon` and `authenticated` cannot access the schema, tables or RPCs.
- Isolated PostgreSQL tests exercise session start, task upsert, event append, checkpoint creation, retrieval and privilege denial.
