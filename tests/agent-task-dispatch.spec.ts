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
