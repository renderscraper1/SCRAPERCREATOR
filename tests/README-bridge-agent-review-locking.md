# WP-01 / WP-02 test harness

## What CI actually runs

The dedicated workflow starts a disposable PostgreSQL 17 service with synthetic identities and report data. It uses the Supabase CLI to create a fresh migration with `supabase migration new agent_review_exact_report_binding_ci`, copies the checked-in source template into it, and byte-compares the generated file, the committed timestamped migration and the template.

The SQL fixture creates synthetic tables and dependency doubles, then installs the **verbatim live pre-migration definitions** of `private.agent_assert_task_lease`, `public.agent_list_submitted_tasks`, and `public.agent_review_submitted_task`, fetched from the isolated Bridge catalog. It also seeds their live owner, security mode, search_path, volatility, defaults and EXECUTE ACLs. The committed versioned migration is applied inside the fixture transaction **before** inserting test data or running behavior tests. The migration therefore replaces the old live function bodies, and later assertions confirm the owner/ACL/search_path contract survives and temporary schema CREATE is revoked.

After migration application, the fixture runs WP-01 exact-evidence cases and WP-02 helper checks. CI then runs two-session task/lease concurrency, five concurrent identity/evidence mutation checks, and post-migration catalog/ACL assertions. The migration is applied only to the ephemeral PostgreSQL 17 service.

**Important test boundary:** the three function definitions are copied verbatim from the live Bridge catalog, but the surrounding schema is still a synthetic minimal fixture and helper dependencies such as capability, idempotency and report reconstruction are controlled test doubles. This is a real function-body upgrade test, not a full clone of Supabase Auth/PostgREST/Vault or every production dependency. A disposable old-schema rehearsal and broader wrapper-level race coverage are still required before rollout.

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
