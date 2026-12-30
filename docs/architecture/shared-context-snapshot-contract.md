# Shared-memory context snapshot contract

**Status:** P2 design contract v1.0. The specification is recorded; runtime publication and consumption are not yet implemented.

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
2. REY publishes an immutable Bridge snapshot. Publication must be authenticated as coordinator, require a dedicated `memory.snapshot.publish` capability, use request-ID idempotency, compute the digest server-side and append an activity record. Workers and observers cannot publish.
3. Dispatch binds task and execution specification to the exact snapshot UUID and digest. The database validates snapshot kind, existence, digest and allowed source project reference.
4. Free Bridge reads the task, execution specification and snapshot through authenticated RPCs. Before copying the prompt it verifies the UTF-8 digest and fails closed on missing or mismatched references. Both operators receive the same snapshot.
5. Reports and review decisions remain authoritative in Bridge. After review, REY appends a concise, attributed summary to coordinator memory with Bridge task/event/report-batch IDs, digest and decision. Coordinator history is never overwritten.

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

This contract does not claim that cross-project snapshots already exist. It defines the next P2 implementation gate.
