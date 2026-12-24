# SCRAPERCREATOR shard migration runner

This is a manual, protected, copy-only runner for the existing four-worker
domain sharding migration. It does not call the shard-data-migration-controller
Edge Function. It uses the existing coordinator RPC contract and authenticated
worker shard-data-import endpoints from a GitHub-hosted runner.

## Required one-time GitHub setup

1. Open Settings → Environments in the repository.
2. Create an environment named exactly production-migration.
3. Add at least one required reviewer and restrict deployment branches to main.
4. Add the coordinator privileged key as an environment secret named
   SUPABASE_SERVICE_ROLE_KEY. Do not use a repository-wide secret.
5. Never put keys, worker import tokens, or database connection strings in
   workflow inputs, source files, PR comments, or logs.

GitHub withholds the environment secret until the configured approval rules
are satisfied. Reviewer protection must be configured in GitHub Settings; the
workflow YAML alone cannot create that policy.

## Running the workflow

After this PR is reviewed and merged into main, open Actions → Shard data
migration runner → Run workflow.

- Use status first. It performs bounded reads only and reports the current
  run state, baseline tasks, and four enabled worker targets. Delta-ledger
  counts are intentionally marked unknown while exact scans overload the
  coordinator; they are not represented as zero.
- Use process only after reviewing status. Set confirm_production_copy=true
  to authorize bounded baseline and delta copy work in that run.
- Use catchup only after the baseline run has completed and
  delta_capture_enabled=true. It replays captured changes and verifies
  reconciliation.

The default run id is e8a04dd7-d350-4f12-9371-73436f8e4a08. Do not create a
second run unless the existing run is explicitly determined unrecoverable and
a new source snapshot is planned.

## Execution and safety model

- One database lease is claimed at a time. Baseline work is processed in
  bounded groups of four workers, then the lease is released and reclaimed.
- Worker tokens are obtained from the coordinator Vault-backed RPC only in
  runner memory. They are never printed, persisted as artifacts, or written
  to GitHub outputs.
- Every import uses the worker-side table allowlist, deterministic batch
  identity, SHA-256 payload receipt, and idempotent import RPC.
- Oversized payloads are re-exported using smaller pages. A delta key with
  more than 250 captured events is rejected as a blocker, not acknowledged.
- Unassigned delta events block processing. The runner does not invent a
  domain owner.
- The reconciliation RPC verifies worker receipts and source row counts while
  holding the existing delta barrier.
- Workers are finalized in standby mode only after baseline reconciliation.
  This does not enable autonomous processing, routes, or distributed mode.
- No source rows are deleted. No source compaction or storage cleanup is
  attempted by this workflow.

## Progress interpretation

The workflow reports confirmed imported rows, baseline task completion, and
delta events acknowledged by workers. Worker readiness is not migration
progress. Pending deltas are not copied rows. Migration completion remains
zero until the coordinator run is completed, reconciliation has a verified
timestamp, and no captured delta events remain. Baseline completion is not a
safe cutover; dispatcher/result write-back shadow checks and per-domain
cutover remain separate future gates.

## Troubleshooting

A failed batch can be safely retried because the batch identifier and worker
receipt are deterministic. The worker import is idempotent; if a worker
committed a batch but the coordinator did not advance its cursor, the next run
re-sends the same batch identity and advances the coordinator receipt.

If a workflow ends while the baseline remains copying, it releases the lease
so a later manual run can continue. A catch-up run against an already completed
baseline uses an expiring lease; if its bounded round limit is reached, allow
that lease to expire before starting another catch-up run.

Errors are sanitized. The runner does not print row payloads, database
response bodies, API keys, service-role keys, or worker tokens.


## Status snapshot RPC

The read-only `status` action uses the coordinator RPC
`get_shard_data_migration_status_snapshot`. It returns the run, all baseline
progress rows, and the four enabled worker targets in one bounded response.
It deliberately does **not** scan the delta ledger: on the constrained
coordinator, count-only scans have recently exceeded the PostgREST request
budget. Delta metrics are therefore emitted as `null` with
`counts_available=false`; null means unknown, never zero. The last direct
SQL count must be reported separately with its measurement timestamp until a
bounded/maintained counter is available.

The RPC is service-role-only and does not claim leases, import rows, modify
progress, acknowledge deltas, or enable workers. Do not begin `process` or
`catchup` while the latest delta count is unknown or coordinator queries are
timing out.


## Source-to-worker payload integrity

Baseline export now returns the exact PostgreSQL `jsonb::text` for the
exported row array as `rows_json_text`. The coordinator transport RPC verifies
that the SHA-256 of those exact UTF-8 bytes matches the source export receipt.
The runner independently recomputes that source digest before parsing any
rows. Unsafe bigint integer tokens are retained as decimal strings, and
PostgreSQL numeric columns are normalized to decimal strings before the
separate worker transport JSON digest is calculated. The worker still verifies
the digest of the exact `JSON.stringify(rows)` transport payload before
importing it. The two digests protect different boundaries and must not be
compared to each other.
