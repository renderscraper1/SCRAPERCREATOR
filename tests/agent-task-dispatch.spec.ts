import { test, expect } from "@playwright/test";
import { readFile } from "node:fs/promises";
import { resolve } from "node:path";

test("task dispatch RPC remains coordinator-only, atomic, dependency-safe and idempotent", async () => {
  const migration = await readFile(
    resolve(process.cwd(), "supabase/migrations/20261229101500_agent_task_dispatch.sql"),
    "utf8",
  );
  const listStart = migration.indexOf("CREATE OR REPLACE FUNCTION public.agent_list_dispatch_targets()");
  const dispatchStart = migration.indexOf("CREATE OR REPLACE FUNCTION public.agent_dispatch_tasks(");
  const dispatchEnd = migration.indexOf("$function$;", dispatchStart);
  expect(listStart).toBeGreaterThanOrEqual(0);
  expect(dispatchStart).toBeGreaterThan(listStart);
  expect(dispatchEnd).toBeGreaterThan(dispatchStart);

  const dispatchFunction = migration.slice(dispatchStart, dispatchEnd);
  expect(dispatchFunction).toMatch(/SECURITY DEFINER\s+SET search_path TO 'pg_catalog', 'private'/i);
  expect(dispatchFunction).toContain("private.agent_require_capability('task.dispatch')");
  expect(dispatchFunction).toContain("v_actor->>'role_key' IS DISTINCT FROM 'coordinator'");
  expect(dispatchFunction).toContain("private.agent_begin_write_request");
  expect(dispatchFunction).toContain("private.agent_complete_write_request");
  expect(dispatchFunction).not.toContain("FOR UPDATE");
  expect(dispatchFunction).toContain("WITH RECURSIVE");
  expect(dispatchFunction).not.toContain("private.agent_task_leases");
  expect(dispatchFunction).toContain("One request_id maps to one immutable audit row per connection.");
  expect(migration).toContain("CREATE POLICY agent_gateway_owner_dispatch_insert");
  expect(migration).toContain("source_refs ? 'dispatched_by'");
  expect(migration).toContain("source_refs ? 'dispatch_request_id'");
  expect(migration).toContain("DELETE FROM private.agent_role_capabilities");
  expect(migration).toContain("GRANT EXECUTE ON FUNCTION public.agent_dispatch_tasks(jsonb, uuid) TO authenticated");
  expect(migration).not.toMatch(/GRANT EXECUTE ON FUNCTION public\.agent_dispatch_tasks\([^;]+\) TO [^;]*service_role/i);
  expect(migration).toContain("REVOKE ALL ON FUNCTION public.agent_dispatch_tasks(jsonb, uuid) FROM PUBLIC, anon, authenticated, service_role");
});

test("dispatch SQL regression runner covers atomicity, role boundary, cycles and idempotency", async () => {
  const databaseTest = await readFile(
    resolve(process.cwd(), "tests/database/agent-task-dispatch.sql"),
    "utf8",
  );
  for (const phrase of [
    "idempotency request ID accepted a different payload",
    "invalid batch left a partially inserted task",
    "duplicate task IDs were accepted",
    "unknown dependency was accepted",
    "cyclic dependencies were accepted",
    "worker dispatched a task",
    "assigned child was claimable before its dependency completed",
    "assigned child did not become claimable after its dependency completed",
    "service_role', 'public.agent_dispatch_tasks",
    "worker with an accidentally granted capability",
    "ROLLBACK;",
  ]) {
    expect(databaseTest).toContain(phrase);
  }

  const runner = await readFile(
    resolve(process.cwd(), "scripts/test-agent-task-dispatch.sh"),
    "utf8",
  );
  expect(runner).toContain("CREATE DATABASE $TEST_DATABASE");
  expect(runner).toContain("DROP DATABASE IF EXISTS $TEST_DATABASE WITH (FORCE)");
  expect(runner).toContain("20261229101500_agent_task_dispatch.sql");
  expect(runner).toContain("agent-task-dispatch.sql");
});

test("coordinator console exposes dispatch only through its authenticated route and capability gate", async () => {
  const app = await readFile(resolve(process.cwd(), "apps/agent-console/src/App.jsx"), "utf8");
  const dispatchPage = await readFile(
    resolve(process.cwd(), "apps/agent-console/src/CoordinatorDispatch.jsx"),
    "utf8",
  );
  const reviewPage = await readFile(
    resolve(process.cwd(), "apps/agent-console/src/CoordinatorReview.jsx"),
    "utf8",
  );

  expect(app).toContain('if (path === "/dispatch") return <CoordinatorDispatchPage />;');
  expect(dispatchPage).toContain('supabase.rpc("agent_whoami")');
  expect(dispatchPage).toContain('supabase.rpc("agent_list_dispatch_targets")');
  expect(dispatchPage).toContain('supabase.rpc("agent_dispatch_tasks"');
  expect(dispatchPage).toContain('identity.principal.role_key !== "coordinator"');
  expect(dispatchPage).toContain('hasCapability(identity, "task.dispatch")');
  expect(reviewPage).toContain('href="/dispatch"');
});

test("shared context snapshots are coordinator-published, immutable and bound to dispatched tasks", async () => {
  const migration = await readFile(
    resolve(process.cwd(), "supabase/migrations/20261230010000_agent_context_snapshots.sql"),
    "utf8",
  );
  expect(migration).toContain("public.agent_publish_shared_context_snapshot");
  expect(migration).toContain("private.agent_require_capability('memory.snapshot.publish')");
  expect(migration).toContain("extensions.digest(convert_to(v_content_utf8");
  expect(migration).toContain("private.agent_begin_write_request");
  expect(migration).toContain("private.agent_complete_write_request");
  expect(migration).toContain("agent_validate_shared_context_snapshot_insert");
  expect(migration).toContain("agent_validate_dispatched_context_snapshot");
  expect(migration).toContain("agent_context_snapshot_immutable");
  expect(migration).toContain("agent_task_snapshot_binding");
  expect(migration).toContain("provenance_kind', 'operator_attested'");
  expect(migration).toContain("v_spec.details->>'operator_agent_key' IS DISTINCT FROM NEW.assigned_agent_key");
  expect(migration).toContain("REVOKE ALL ON FUNCTION public.agent_publish_shared_context_snapshot(jsonb, uuid)");
  expect(migration).toContain("GRANT EXECUTE ON FUNCTION public.agent_publish_shared_context_snapshot(jsonb, uuid) TO authenticated");

  const snapshotTest = await readFile(
    resolve(process.cwd(), "tests/database/agent-context-snapshot.sql"),
    "utf8",
  );
  for (const phrase of [
    "identical request replay did not return the original snapshot response",
    "same request ID accepted a different snapshot payload",
    "worker published a shared context snapshot",
    "new snapshot publication succeeded after memory.snapshot.publish was revoked",
    "Restore the shared role capability inside this test transaction",
    "dispatch accepted a snapshot digest mismatch",
    "dispatch accepted a missing snapshot pointer",
    "dispatch accepted a wrong Coordinator project reference",
    "dispatch accepted a spec assigned to a different operator/task",
    "snapshot event was mutable",
    "snapshot event was deletable",
    "ROLLBACK;",
  ]) {
    expect(snapshotTest).toContain(phrase);
  }
});

test("coordinator dispatch generates snapshot-bound execution specs without caller-supplied event UUIDs", async () => {
  const dispatchPage = await readFile(
    resolve(process.cwd(), "apps/agent-console/src/CoordinatorDispatch.jsx"),
    "utf8",
  );
  expect(dispatchPage).toContain('"agent_publish_shared_context_snapshot"');
  expect(dispatchPage).toContain("p_snapshot: snapshotPayload");
  expect(dispatchPage).toContain('supabase.rpc("agent_append_event"');
  expect(dispatchPage).toContain("shared_context_snapshot_event_id: snapshot.snapshot_event_id");
  expect(dispatchPage).toContain("shared_context_snapshot_sha256: snapshot.content_sha256");
  expect(dispatchPage).toContain("operator_attested");
  expect(dispatchPage).not.toContain("row.execution_spec_event_id");

  const bridge = await readFile(
    resolve(process.cwd(), "apps/agent-console/src/FreeBridge.jsx"),
    "utf8",
  );
  expect(bridge).toContain("crypto.subtle.digest");
  expect(bridge).toContain("shared_context_snapshot");
  expect(bridge).toContain("No se copiará el prompt");
  expect(bridge).toContain("snapshot.content_sha256");
});


test("accepted report evidence is coordinator-only, content-free and verifiable after task completion", async () => {
  const migration = await readFile(
    resolve(process.cwd(), "supabase/migrations/20261230015059_agent_accepted_report_evidence.sql"),
    "utf8",
  );
  expect(migration).toContain("public.agent_read_accepted_report_evidence(text, uuid)");
  expect(migration).toContain("private.agent_require_capability('task.review.read')");
  expect(migration).toContain("v_actor->>'role_key' IS DISTINCT FROM 'coordinator'");
  expect(migration).toContain("v_task.status IS DISTINCT FROM 'completed'");
  expect(migration).toContain("extensions.digest(convert_to(v_report, 'UTF8'), 'sha256')");
  expect(migration).toContain("review_event_count");
  expect(migration).toContain("activity_count");
  expect(migration).toContain("GRANT EXECUTE ON FUNCTION public.agent_read_accepted_report_evidence(text, uuid)");
  expect(migration).toContain("TO authenticated");
  expect(migration).toContain("FROM PUBLIC, anon, authenticated, service_role");
  expect(migration).not.toContain("'report', v_report");
  expect(migration).not.toContain("'parts', v_manifest_parts");

  const sqlTest = await readFile(
    resolve(process.cwd(), "tests/database/agent-report-batch-manifest.sql"),
    "utf8",
  );
  for (const phrase of [
    "manifest_accepted_evidence",
    "agent_read_accepted_report_evidence",
    "accepted metadata RPC must never return report text or report parts",
    "unaccepted task unexpectedly returned accepted report evidence",
  ]) {
    expect(sqlTest).toContain(phrase);
  }

  const runner = await readFile(
    resolve(process.cwd(), "scripts/test-agent-task-dispatch.sh"),
    "utf8",
  );
  expect(runner).toContain("20261230015059_agent_accepted_report_evidence.sql");
  expect(runner).toContain("agent-report-batch-manifest.sql");

  const workflow = await readFile(
    resolve(process.cwd(), ".github/workflows/extraction-regression.yml"),
    "utf8",
  );
  expect(workflow).toContain("feat/p2-context-snapshot-runtime-20261230");
  expect(workflow).toContain("agent_accepted_report_evidence.sql");
});

test("accepted-report receipt readback UI requires a real coordinator session and never loads report text", async () => {
  const app = await readFile(resolve(process.cwd(), "apps/agent-console/src/App.jsx"), "utf8");
  const page = await readFile(
    resolve(process.cwd(), "apps/agent-console/src/ReceiptReadback.jsx"),
    "utf8",
  );
  expect(app).toContain('if (path === "/receipt-readback") return <ReceiptReadbackPage />;');
  expect(page).toContain('supabase.auth.getUser()');
  expect(page).toContain('supabase.rpc("agent_whoami")');
  expect(page).toContain('actor.principal.role_key === "coordinator"');
  expect(page).toContain('supabase.rpc("agent_read_task"');
  expect(page).toContain('supabase.rpc("agent_read_accepted_report_evidence"');
  expect(page).toContain('supabase.rpc("agent_read_event"');
  expect(page).toContain("report_body_returned: false");
  expect(page).toContain("coordinator_receipt_written: false");
  expect(page).not.toContain('supabase.rpc("agent_read_report_batch"');
});


test("identity-gateway CI runner installs accepted-report evidence before the shared manifest regression", async () => {
  const runner = await readFile(
    resolve(process.cwd(), "scripts/test-agent-identity-gateway.sh"),
    "utf8",
  );
  const evidenceMigration = runner.indexOf("ACCEPTED_EVIDENCE_MIGRATION_FILE");
  const manifestTest = runner.indexOf(' -f "$MANIFEST_TEST_FILE"');
  expect(evidenceMigration).toBeGreaterThanOrEqual(0);
  expect(runner).toContain("20261230015059_agent_accepted_report_evidence.sql");
  expect(manifestTest).toBeGreaterThan(evidenceMigration);
  expect(runner).toContain(' -f "$ACCEPTED_EVIDENCE_MIGRATION_FILE"');
});


test("P2 gateway RPC migrations restore least-privilege schema CREATE after installation", async () => {
  const revokeMigration = await readFile(
    resolve(process.cwd(), "supabase/migrations/20261230022923_agent_gateway_owner_schema_create_revoke.sql"),
    "utf8",
  );
  expect(revokeMigration).toContain("REVOKE CREATE ON SCHEMA private, public FROM agent_gateway_owner");
  expect(revokeMigration).toContain("has_schema_privilege('agent_gateway_owner','private','CREATE')");
  expect(revokeMigration).toContain("has_schema_privilege('agent_gateway_owner','public','CREATE')");
  expect(revokeMigration).toContain("has_schema_privilege('agent_gateway_owner','private','USAGE')");
  expect(revokeMigration).toContain("has_schema_privilege('agent_gateway_owner','public','USAGE')");

  const dispatchRunner = await readFile(
    resolve(process.cwd(), "scripts/test-agent-task-dispatch.sh"),
    "utf8",
  );
  const identityRunner = await readFile(
    resolve(process.cwd(), "scripts/test-agent-identity-gateway.sh"),
    "utf8",
  );
  expect(dispatchRunner).toContain("20261230022923_agent_gateway_owner_schema_create_revoke.sql");
  expect(identityRunner).toContain("20261230022923_agent_gateway_owner_schema_create_revoke.sql");
  expect(dispatchRunner.indexOf("GATEWAY_SCHEMA_REVOKE_MIGRATION_FILE"))
    .toBeGreaterThan(dispatchRunner.indexOf("ACCEPTED_EVIDENCE_MIGRATION_FILE"));
  expect(identityRunner.indexOf("GATEWAY_SCHEMA_REVOKE_MIGRATION_FILE"))
    .toBeGreaterThan(identityRunner.indexOf("ACCEPTED_EVIDENCE_MIGRATION_FILE"));

  const workflow = await readFile(
    resolve(process.cwd(), ".github/workflows/extraction-regression.yml"),
    "utf8",
  );
  expect(workflow).toContain("agent_gateway_owner_schema_create_revoke.sql");
});
