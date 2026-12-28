# SCRAPERCREATOR agent instructions

## Mandatory task-scoped startup read

For every assigned task, REY must provide the exact `task_id`. Before inspecting code or relying on chat history, recover only that task's compact packet:

```sql
select private.get_agent_startup_packet('scrapercreator', '<EXACT_TASK_ID>');
```

This RPC is `STABLE`, `SECURITY INVOKER` and read-only. It returns one task, its relevant checkpoint, up to three recent high/critical task events, essential project guardrails and health metadata. The serialized JSON packet is capped at 4,096 bytes; oversized packets fail explicitly rather than silently truncating identifiers or evidence.

The startup read does not register a session, append an event or update continuity state. Do not call `begin_agent_session` automatically. It is an optional telemetry write and may be called only when session registration is explicitly required by the task.

If no exact `task_id` was supplied, ask REY for the assignment; do not guess or load the full historical archive to infer one. Retrieve full event/checkpoint evidence only when a task requires it, using the exact UUID or checkpoint number already referenced by the packet.

The legacy `private.get_agent_continuity_context` remains available for an explicitly requested broad project overview, not as the default startup path.

## Mandatory write-back

As work proceeds, write durable facts to Supabase when the task authorizes shared-memory writes:
- task create/start/block/resume/complete: `private.upsert_agent_continuity_task(jsonb)`
- decision/test/progress/blocker/lesson/deployment: `private.record_agent_continuity_event(...)`
- every substantive handoff and before ending a work session: `private.save_agent_continuity_checkpoint(text,jsonb)`

Read the packet back after a checkpoint. Record evidence and next actions, never private chain-of-thought. If Supabase is unavailable, disclose the exact continuity gap and do not claim memory was saved.

Full procedure: [docs/agent-continuity-protocol.md](docs/agent-continuity-protocol.md).
