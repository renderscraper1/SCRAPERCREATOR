# WP-01 / WP-02 test harness

## What CI actually runs

The dedicated workflow starts a disposable PostgreSQL 17 service with synthetic identities and report data. It uses the Supabase CLI to create a fresh migration with `supabase migration new agent_review_exact_report_binding_ci`, copies the checked-in source template into it, and byte-compares the generated file, the committed timestamped migration and the template.

The SQL fixture creates the synthetic tables and dependency doubles, then creates three minimal pre-existing function stubs with the live function signatures, owner, security mode, search_path, volatility and production-like EXECUTE ACLs. It applies the committed versioned migration from inside the fixture's transaction **before** inserting test data or running behavior tests. The migration replaces those existing functions under `agent_gateway_owner`, and the later assertions confirm that the owner/ACL/search_path contract survived and temporary schema CREATE was revoked.

After migration application, the fixture runs WP-01 exact-evidence cases and WP-02 helper checks. CI then runs two-session task/lease concurrency, five concurrent identity/evidence mutation checks, and post-migration catalog/ACL assertions. The migration is applied only to the ephemeral PostgreSQL 17 service.

**Important test boundary:** the pre-existing function objects are minimal stubs with production signatures and metadata, not full byte-for-byte copies of the old live Bridge function bodies. This tests replacement against existing objects and exact metadata/ACL preservation, but a final upgrade rehearsal against a disposable clone of the old live schema and dependencies is still required before rollout.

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

WP-01/WP-02 remain candidate work until a disposable old-schema upgrade rehearsal, wrapper-level race coverage and independent review pass. Draft.8 remains `NO_GO_FREEZE`.
