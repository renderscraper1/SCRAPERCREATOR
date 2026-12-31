# WP-01 / WP-02 test harness

## What CI actually runs

The dedicated workflow starts a disposable PostgreSQL 17 service with synthetic identities and report data. It uses the Supabase CLI to create a timestamped migration with `supabase migration new agent_review_exact_report_binding`, copies `supabase/migration-templates/agent_review_exact_report_binding.sql` into that generated file, and byte-compares the two files.

The SQL fixture creates the synthetic tables, dependency doubles and candidate function definitions, then runs the WP-01 exact-evidence cases and WP-02 helper checks. CI subsequently applies the CLI-generated migration atomically to the same disposable PostgreSQL instance, runs the two-session task/lease test, the five concurrent identity/evidence mutation checks, and the post-migration catalog/ACL assertions.

**Important test boundary:** the fixture currently defines the same candidate function bodies as the migration template before applying the generated migration. This confirms the versioned migration syntax, role switch, replacement, temporary schema CREATE grant/revoke, ACL preservation, catalog shape and post-apply concurrency behavior. It is not yet a full upgrade test starting from byte-for-byte copies of the old live production function bodies. That remaining fixture refinement is required before the migration is considered fully validated for rollout.

## WP-01 evidence binding

The tests cover exact submission activity ID → exact task-updated event ID → exact report manifest/batch → report parts and report-chunk events → reconstructed SHA-256. They include differing activity/event timestamps, older or mismatched batches, wrong principal/connection attribution, invalid event linkage/digest, tampered report payload, self-review denial, successful accept/return, and legacy queue disassociation. The reconstruction helper is a test double that reads real fixture rows and recomputes SHA-256; it does not reproduce every defensive branch of the production helper.

The concurrency test reviews a report while holding the transaction open and verifies that five independent service-role mutations (reviewer principal/connection, submitter principal/connection, and report event) wait until commit. It then deliberately verifies that those mutations can complete after commit. That reproduces the separate post-commit report-event immutability P1; WP-01 does not solve permanent evidence retention.

## WP-02 lock order

The task-before-lease test uses two independent PostgreSQL sessions. Session A holds the task row; session B invokes the helper and must wait before it can acquire/finish the lease lock. Live source inventory shows ten helper callers: six already lock the task first, four rely on the helper, and no caller was found to lock the lease first. The wrapper-level renew/release/reclaim/status/report races for all ten callers are still required before rollout.

## What this does not prove

- No connection to Supabase, Bridge or Coordinator; no secrets and no live task/report mutation.
- No Auth/PostgREST/Vault integration test.
- No full copy of the live Bridge schema or every production dependency.
- No proof that all ten caller wrappers are deadlock-free under every interleaving.
- No permanent immutability of report events after commit.
- No authorization to apply this migration to the shared Bridge sandbox, deploy, merge, or freeze Draft.8.

WP-01/WP-02 remain candidate work until the fixture is upgraded to the old live function baseline, wrapper-level race coverage passes, and an independent review approves the exact migration. Draft.8 remains `NO_GO_FREEZE`.
