# Shared-memory context snapshot contract

**Status:** P2 design contract v1.0; specification recorded, runtime publication and consumption are not yet implemented.

## Authority boundaries

SCRAPERCREATOR has two distinct Supabase memory planes. The coordinator project `dqbutacrhqqdlvcaheuh` is authoritative for the project charter, methodology, roadmap, planning decisions and coordinator checkpoints. The Bridge project `qlquioytgeaokppljocr` is authoritative for authenticated principals and connections, roles and capabilities, runtime tasks, leases, operational events, report manifests, review decisions and activity attribution.

A matching `project_key` does not identify a physical database. Every cross-project reference must identify the provider and exact Supabase `project_ref`, schema, relation and record key. There are no cross-database foreign keys and no implicit replication. The current Pages console reads only the Bridge project.

## Snapshot envelope

A dispatchable task must reference one immutable Bridge event with `details.record_kind = "shared_context_snapshot"`. The snapshot event is materialized from explicitly selected canonical coordinator records; it is not a live view and must never be described as live synchronization.

The v1 envelope contains:

- `snapshot_version`: integer schema version.
- `snapshot_id`: the Bridge event UUID.
- `captured_at`: UTC capture timestamp.
- `source_checkpoint_no`: coordinator checkpoint number used for the capture.
- `sources[]`: canonical source references. Each entry includes `provider`, `project_ref`, `schema`, `relation`, `record_key`, `source_event_id` where applicable, `source_updated_at`, and a source-content SHA-256.
- `content_utf8`: the exact compact JSON text shared with the agents.
- `content_sha256`: SHA-256 over the exact UTF-8 bytes of `content_utf8`.

The immutable Bridge event stores the envelope and the compact content. The dispatch task's `source_refs` stores `shared_context_snapshot_event_id`, `shared_context_snapshot_sha256`, `coordinator_project_ref`, and `source_checkpoint_no`, alongside the existing `execution_spec_event_id`. The execution specification repeats the snapshot event ID and digest so the Bridge can reject a mismatched task/spec/snapshot combination.

## Publication and consumption

1. REY reads the current coordinator checkpoint and only the charter/methodology/decision records needed for the assigned task.
2. REY materializes an immutable snapshot in Bridge. Publication must be authenticated as the coordinator, use a dedicated `memory.snapshot.publish` capability, enforce request-id idempotency, compute the digest server-side and append an activity record. Workers and observers cannot publish snapshots.
3. The coordinator dispatch binds the task and its execution specification to the exact snapshot event UUID and digest. The database validates that the snapshot exists, is a `shared_context_snapshot`, has the expected digest and came from the allowed coordinator project ref.
4. The Free Bridge reads the task, execution specification and snapshot through its existing authenticated RPCs. Before copying the prompt, it verifies the UTF-8 digest and rejects missing, stale-by-reference or mismatched snapshots. Both operators therefore receive the same immutable context for that task.
5. Worker reports and review decisions remain authoritative in Bridge. REY writes a concise, attributed result summary to coordinator memory with the Bridge task/event/report-batch IDs, exact SHA-256 and reviewed decision. Coordinator history is append-only; no historical source record is overwritten.

A new dispatch or explicit context refresh creates a new snapshot event. Existing tasks continue to reference the exact snapshot originally assigned to them. Retention must not delete referenced snapshots or report evidence.

## Security and failure behavior

- No browser service-role key, cross-project database password, provider API key or secret is added to frontend configuration.
- No agent can choose an arbitrary actor, connection, role or capability.
- Snapshot publication is coordinator-only. A worker may read the project snapshot under the existing project-wide `memory.read` policy but cannot replace it.
- Request replay with the same connection, request ID and exact payload returns the original response. A changed payload under the same request ID is rejected.
- The Bridge validates the source project ref and digest; it does not trust a model-supplied claim that the snapshot is current.
- If coordinator source records cannot be fetched, the four worker projects remain unverified, the digest fails, or the snapshot event is missing, dispatch/startup fails closed rather than silently falling back to unrelated context.
- Provider/model/quota/usage registries are not added in P2; they belong to later roadmap phases and must retain the USD 0 policy.

## Acceptance tests

1. Two distinct authenticated operators can read the same snapshot event and verify the same content digest.
2. A worker and observer are denied snapshot publication; coordinator publication succeeds.
3. The publisher derives principal and connection from the authenticated request, not caller-supplied identity fields.
4. A task without a snapshot reference, or with an unknown event ID, wrong source project, wrong digest, or mismatched execution-spec reference is rejected before dispatch.
5. Exact request replay is idempotent; changed-payload replay is rejected.
6. Snapshot event, source provenance, capture timestamp, source checkpoint and digest are all preserved after readback.
7. Reports and review decisions reference both the task and the snapshot without overwriting coordinator history.
8. Revoked connections cannot publish, dispatch or write; anon and worker roles cannot call coordinator-only publication/review APIs.

This contract does not assert that the Bridge already has cross-project snapshots. It defines the next P2 implementation gate.
