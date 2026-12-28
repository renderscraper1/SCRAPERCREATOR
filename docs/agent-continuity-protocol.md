# SCRAPERCREATOR agent continuity protocol

## Purpose

Prevent project work from being reconstructed from a large chat transcript after a context reset. Supabase is the operational memory source; GitHub is the source for code and version history; the chat is the reasoning and execution interface.

The legacy `private.project_memory.summary/current_state` remains the long-form archive. It is not the normal startup payload. The compact operational layer is:

- `private.agent_continuity_state`: small bootstrap payload and session/checkpoint pointers.
- `private.agent_continuity_tasks`: authoritative ordered task queue.
- `private.agent_continuity_events`: append-only facts, decisions, tests, blockers and lessons.
- `private.agent_continuity_checkpoints`: compact handoff snapshots with an exact next action.

All objects are private, RLS-enabled, inaccessible to `anon` and `authenticated`, and granted to `service_role` only.

## Mandatory task-scoped, read-only startup

Every assigned agent task must include the exact `task_id` from REY. At the beginning of a new conversation, before code inspection or historical reconstruction, call:

```sql
select private.get_agent_startup_packet('scrapercreator', '<EXACT_TASK_ID>');
```

The new RPC is `STABLE` and `SECURITY INVOKER`. It performs reads only and never calls `begin_agent_session`, appends an event, updates a timestamp or mutates source memory.

The packet contains:

- protocol version, project key/ref, and the strategic north star;
- concise guardrails for memory preservation, production approval and identity boundaries;
- the exact task fields: `task_id`, title, status, priority, objective, acceptance gate, next action, blocker, dependencies and source references;
- the latest checkpoint belonging to that task, or `null` when no task-specific checkpoint exists;
- up to three recent high/critical events linked to that exact task, including full event UUIDs and source references;
- health counts, checkpoint-needed state and the last verified main SHA when available.

The RPC measures `octet_length(packet::text)`. Packets above 4,096 serialized bytes fail with an explicit error. It does not truncate task text, IDs, UUIDs, hashes, URLs or evidence. Large historical details remain in their source records and are retrieved only when a task needs them.

If the task ID is missing, do not infer it from a stale alias or load the entire historical archive. Ask REY for the exact assignment. The legacy `private.get_agent_continuity_context(project_key)` remains available for an explicitly requested broad project overview, but is not the default for independent agent startup because it returns duplicated/global context.

### Optional session telemetry

`private.begin_agent_session(project_key)` is a write operation: it appends a `session_started` event and updates session/event pointers. It is no longer the mandatory startup call. Use it only when the task explicitly requires session telemetry. Reading the startup packet must remain independent of session registration.

## Just-in-time historical retrieval

The startup packet intentionally carries references and summaries, not entire reports.

- For an event, retrieve the full `private.agent_continuity_events` row by its exact `event_id` UUID and project key.
- For a checkpoint, retrieve the full `private.agent_continuity_checkpoints` row by its exact `checkpoint_id` or `checkpoint_no` and project key.
- Read `private.project_memory` or older `private.project_work_log` records only when a named task or decision requires that history.

Do not copy full audit reports, transcripts or dashboards into the startup packet. Preserve original records and UUIDs; store concise conclusions and exact references in the task/event/checkpoint layer.

## When memory must be written

A memory write is required when an authorized work session changes shared project state:

| Trigger | Required write |
|---|---|
| A task is created, reprioritized, started, blocked, resumed or completed | `upsert_agent_continuity_task` |
| An architectural/product decision is made | `record_agent_continuity_event('decision', ...)` |
| A test/CI/production check returns a result | `record_agent_continuity_event('test_result' or 'deployment', ...)` |
| An implementation milestone changes files, schema or runtime | `record_agent_continuity_event('progress', ...)` plus checkpoint when next action changes |
| A blocker, incident, failed hypothesis or important lesson is found | `record_agent_continuity_event('blocker' / 'incident' / 'lesson', ...)` |
| Prior memory is wrong, incomplete or superseded | `record_agent_continuity_event('memory_repair', ...)` and update the relevant task/bootstrap |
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
  '{"url":"https://github.com/..."}'::jsonb,
  array['ci','verification']
);
```

Valid event types include `decision`, `progress`, `blocker`, `test_result`, `deployment`, `incident`, `lesson`, `scope_change` and `memory_repair`, plus system-generated task/checkpoint types.

### Maintain the task queue

```sql
select private.upsert_agent_continuity_task(
  '{
    "project_key":"scrapercreator",
    "task_id":"SC-EXAMPLE-001",
    "title":"Short outcome-oriented task title",
    "status":"in_progress",
    "priority":1,
    "objective":"The generalizable capability being addressed.",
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

1. **Receive:** read the task-scoped packet for the exact assignment.
2. **Select:** identify the task acceptance gate and source references.
3. **Work:** verify mutable GitHub/production state live before changing it; do not re-investigate unrelated history.
4. **Write while working:** persist decisions, test outcomes, blockers and task transitions when shared-memory writes are within the approved scope.
5. **Checkpoint:** save an exact handoff summary and next action after meaningful progress and before ending a substantial session.
6. **Verify:** read the task packet back and confirm the event/checkpoint appears.
7. **Report:** tell the owner what changed, what was verified, what did not change, and the next action. Never claim a write succeeded until Supabase confirms it.

## Why this is not an automatic background mind

The database guarantees structured storage and provides a one-call task-scoped handoff packet. It cannot independently observe a ChatGPT conversation or force a model to call it after every message. Therefore each agent must execute the read handshake at session start and the write rules during work. Repository-level `AGENTS.md` repeats the requirement for code-agent sessions. Any future supported automation should call the same entry point rather than create a second memory system.

## Isolated regression runner

The implementation's database contract is exercised by `scripts/test-agent-startup-packet.sh`. It creates a dedicated disposable PostgreSQL database, applies the continuity baseline and startup-packet migration, runs `tests/database/agent-startup-packet.sql` as `service_role`, and drops the scratch database on exit. The SQL fixture itself rolls back its writes.

The runner requires `DATABASE_URL` to identify a disposable PostgreSQL test service with permission to create and drop databases. Never point it at a linked Supabase project or any production database. The pull-request workflow runs it on its isolated PostgreSQL 17 service.

## Continuity acceptance criteria

- One read-only call returns the exact assigned task, relevant checkpoint, task-filtered high/critical event summaries, health state and essential project guardrails.
- The serialized startup packet is at most 4,096 bytes; oversize fails clearly rather than dropping identifiers or evidence.
- A startup read does not insert an event, register a session or mutate any continuity row.
- No startup path requires reading the long-form project summary.
- Events are append-only; corrections add a new event rather than silently rewriting history.
- `anon` and `authenticated` cannot access the schema, tables or RPC; only the approved service role can execute the startup function.
- Isolated PostgreSQL tests exercise byte budget, task/event/checkpoint isolation, pure-read behavior, UUID/hash/source-reference round-trip and privilege denial.


## Multi-agent identity and write gateway (planned)

The current continuity tables and RPCs remain restricted to the coordinator's server-side role. This document does **not** authorize granting direct table or RPC access to independent agents, and no Supabase secret key may be shared with them.

The proposed authenticated boundary is described in [Agent identity and shared write gateway RFC](architecture/agent-identity-and-write-gateway-rfc.md). It separates logical agent roles from concrete authenticated connections and transport types, then exposes typed MCP commands protected by OAuth, per-user RLS, capability checks, task leases and append-only attribution.

Until that implementation is reviewed, tested and deployed as a separate change, the existing service-role-only boundary remains unchanged.
