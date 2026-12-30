# Shared-memory context snapshot contract

**Status:** P2 runtime implementation candidate, version 1.0. Bridge publication, immutable event enforcement, task binding and Free Bridge digest verification are implemented in the stacked P2 branch. Required CI and Bridge-sandbox migration/readback remain release gates; no production deployment or PR merge is authorized.

## Authority boundaries

The coordinator Supabase project `dqbutacrhqqdlvcaheuh` is authoritative for the project charter, methodology, roadmap, planning decisions and coordinator checkpoints. The Bridge project `qlquioytgeaokppljocr` is authoritative for authenticated principals/connections, roles/capabilities, runtime tasks, leases, operational events, report manifests, review decisions and activity attribution.

A matching `project_key` does not identify a physical database. Every cross-project reference must include provider, exact Supabase `project_ref`, schema, relation and record key. There are no cross-database foreign keys and no implicit replication. The current Pages console reads only the Bridge project.

## Immutable snapshot envelope

A dispatchable task must reference one immutable Bridge event whose `details.record_kind` is `shared_context_snapshot`. REY materializes this snapshot from selected canonical coordinator records. It is a point-in-time view, never live synchronization.

Required v1 fields:

- `snapshot_version`, `snapshot_id` (Bridge event UUID), `captured_at` UTC, and `source_checkpoint_no`.
- `sources[]` entries with `provider`, `project_ref`, `schema`, `relation`, `record_key`, optional `source_event_id`, `source_updated_at` and source-content SHA-256.
- `content_utf8`: exact compact JSON text shared with agents.
- `content_sha256`: SHA-256 over the exact UTF-8 bytes of `content_utf8`.

The task `source_refs` binds `shared_context_snapshot_event_id`, `shared_context_snapshot_sha256`, `coordinator_project_ref` and `source_checkpoint_no`, alongside `execution_spec_event_id`. The execution specification repeats the snapshot ID and digest.

## Publication and consumption

1. REY reads the current coordinator checkpoint and only the charter, methodology and decisions needed for the assigned work.
2. The coordinator console accepts a structured snapshot envelope containing the checkpoint number, canonical source references and content object. It serializes the content to exact UTF-8 JSON and calls `agent_publish_shared_context_snapshot` through the authenticated coordinator session.
3. Bridge requires the dedicated `memory.snapshot.publish` capability, derives actor/connection from Auth, validates allowed source records, computes SHA-256 server-side, uses connection/request-ID idempotency, appends an attributed activity row and stores one immutable event. An INSERT guard independently verifies publisher identity, provenance and content hash. Workers and observers cannot publish.
4. Dispatch creates immutable task-bound `execution_spec` events and binds each new task to the exact snapshot UUID, digest, coordinator project ref and source checkpoint. A database BEFORE INSERT validator checks the snapshot and execution spec before a dispatched row can persist. Legacy task rows without snapshot pointers remain readable.
5. Free Bridge reads the task, execution specification and snapshot through authenticated RPCs. Before copying the prompt it validates UUIDs, source refs, checkpoint, allowed source relations and SHA-256 over exact UTF-8 bytes. Missing, malformed, tampered or mismatched snapshot references fail closed. Two operators receive the same stored bytes.
6. Reports and review decisions remain authoritative in Bridge. After review, REY appends a concise, attributed summary to coordinator memory with Bridge task/event/report-batch IDs, digest and decision. Coordinator history is never overwritten.

**Provenance limitation:** the current browser/operator handoff is recorded as `operator_attested`. Bridge proves which authenticated Bridge principal published the bytes and that the stored bytes match the server-computed digest. It does not cryptographically prove that those bytes were fetched from the Coordinator Supabase project. No cross-project key, service-role credential or automatic replication is introduced.

A new dispatch or explicit refresh creates a new snapshot event. Existing tasks retain the exact snapshot assigned to them. Retention must not delete referenced snapshots or report evidence.

## Security and failure behavior

- No browser service-role key, cross-project database password, provider API key or secret enters frontend configuration.
- Actor, connection, role and capabilities are derived from authenticated context, not caller-supplied fields.
- Workers may read snapshots under project-wide `memory.read`, but cannot publish or replace them.
- Exact replay with the same connection/request ID/payload returns the original response; changed-payload replay is rejected.
- The Bridge validates source project ref and digest; it does not trust a model assertion that context is current.
- Missing coordinator access, unverified worker projects, stale or invalid digest, or missing event blocks dispatch/startup. No silent fallback to unrelated context.
- Provider/model/quota/usage registries are deferred to later phases, preserving the USD 0 policy.

## Acceptance tests

1. Two distinct authenticated operators can read the same event and verify identical digest/content.
2. Coordinator publication succeeds; worker and observer publication is denied.
3. Publisher identity derives from authenticated request.
4. Missing/unknown snapshot, wrong source ref, wrong digest or mismatched execution-spec reference is rejected before dispatch.
5. Exact request replay is idempotent; changed payload under the same ID is rejected.
6. Source provenance, capture timestamp, checkpoint and digest survive readback.
7. Report/review records link task and snapshot without overwriting coordinator history.
8. Revoked connections cannot publish; anon and workers cannot invoke coordinator-only publication/review APIs.

This implementation remains a P2 candidate until the branch CI, disposable PostgreSQL contract suite, Bridge sandbox migration and post-apply readback pass. It does not claim cross-project cryptographic origin verification.
