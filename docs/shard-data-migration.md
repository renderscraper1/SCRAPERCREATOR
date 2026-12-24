# Shard data migration and delta catch-up

The shard copy is a **copy-only** operation. The coordinator remains authoritative; no source rows are deleted and distributed routing remains disabled.

## Safe start

A run must begin change capture before its first baseline batch. The helper `public.prepare_shard_data_migration_with_delta_capture(131)` prepares the four-shard assignment and enables capture in one transaction. Enabling capture takes short `SHARE` locks on the ten source tables; it waits at most 1.5 seconds for concurrent writes and fails without enabling capture if that barrier cannot be obtained quickly.

Do not use the older `prepare_shard_data_migration` helper for a new run unless you separately enable capture before any copy batch is started. The enable RPC rejects a run whose cursor or batch progress has already advanced.

Before preparing a fresh run, cancel any superseded `copying` run only after verifying it has no active lease. A run with `delta_capture_enabled=true` is the single active change stream and must not be superseded casually.

## How the copy works

The controller now takes one baseline batch per worker concurrently (maximum four worker requests at a time). Each worker applies its batches idempotently and acknowledges a SHA-256 receipt before coordinator progress advances.

After baseline cursors drain, the controller reads the append-only delta ledger. The ledger stores only:
- migration run and worker shard;
- allowlisted source table and primary key;
- `upsert` or `delete`;
- normalized domain and event timestamps.

It intentionally does not copy large source row JSON into the ledger. When a delta batch is exported, the coordinator reads the **latest current row** for each selected key. Repeated events for one key are coalesced. Deletes and rows that move between domains become tombstones on the prior shard and upserts on the new shard. New domains without an assignment are recorded with a null shard and block reconciliation.

Worker import applies upserts and deletes in one transaction and writes an idempotent receipt. The coordinator marks delta events processed only after the worker returns the matching receipt response.

## Completion and continued catch-up

Receipt reconciliation compares coordinator and worker batch counts, operation counts and ordered receipt digests, current row counts in every worker table against the source count for that worker's assigned canonical domains, and the absence of unassigned domains and pending delta events.

A shared advisory transaction lock is taken by source-write triggers. Final reconciliation and completion take its exclusive form, so a write either appears in the final check or is captured immediately after it.

The controller `process` action performs the baseline copy and first delta catch-up. After it returns `completed`, the capture trigger deliberately remains enabled. Run the controller `catchup` action for that run to apply later source changes before any future cutover. A run marked `completed` is **not** authority to delete source rows or enable routes.

## Safety boundaries

- Do not enable distributed routing until dispatcher delivery, idempotency, lease fencing, worker result write-back, retries and failover have been validated in shadow/canary mode.
- Do not delete source rows as part of copy or delta catch-up.
- Do not finalize a domain cutover while pending deltas remain.
- Do not disable delta capture until a separately validated cutover procedure has taken ownership of all subsequent writes.
- Physical database size may not fall when rows are deleted; measure post-cutover space reclamation separately and avoid broad blocking rewrites on production tables.
