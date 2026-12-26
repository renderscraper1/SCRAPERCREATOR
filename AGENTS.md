# SCRAPERCREATOR agent instructions

## Mandatory continuity handshake

For every task in this repository, before inspecting code or relying on chat history, recover the live project packet from Supabase:

```sql
select private.begin_agent_session('scrapercreator');
```

Use `private.agent_continuity_state/tasks/events/checkpoints` as the compact operational memory. Do not reconstruct the project by rereading the full legacy `private.project_memory.summary` unless a specific historical detail is needed.

## Mandatory write-back

As work proceeds, write durable facts to Supabase:
- task create/start/block/resume/complete: `private.upsert_agent_continuity_task(jsonb)`
- decision/test/progress/blocker/lesson/deployment: `private.record_agent_continuity_event(...)`
- every substantive handoff and before ending a work session: `private.save_agent_continuity_checkpoint(text,jsonb)`

Read the packet back after a checkpoint. Record evidence and next actions, never private chain-of-thought. If Supabase is unavailable, disclose the exact continuity gap and do not claim memory was saved.

Full procedure: [docs/agent-continuity-protocol.md](docs/agent-continuity-protocol.md).
