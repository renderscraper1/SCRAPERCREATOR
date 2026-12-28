import { test, expect } from "@playwright/test";
import { readFile } from "node:fs/promises";
import { resolve } from "node:path";

test("Super Brain startup RPC stays read-only, task-scoped and byte-bounded", async () => {
  const migration = await readFile(
    resolve(process.cwd(), "supabase/migrations/20261228050000_superbrain_thin_bootstrap.sql"),
    "utf8",
  );
  const functionStart = migration.indexOf("CREATE OR REPLACE FUNCTION private.get_agent_startup_packet(");
  const functionEnd = migration.indexOf("$function$;", functionStart);
  expect(functionStart).toBeGreaterThanOrEqual(0);
  expect(functionEnd).toBeGreaterThan(functionStart);

  const functionSql = migration.slice(functionStart, functionEnd);
  expect(functionSql).toMatch(/LANGUAGE plpgsql\s+STABLE\s+SECURITY INVOKER/i);
  expect(functionSql).toContain("octet_length(v_packet::text)");
  expect(functionSql).toContain("LIMIT 3");
  expect(functionSql).toContain("ev.task_id = t.task_id");
  expect(functionSql).toContain("c.active_task_id = t.task_id");
  expect(functionSql).toContain("e.details->>'strategic_north_star'");
  const executableSql = functionSql.replace(/^\\s*--.*$/gm, "");
  expect(executableSql).not.toMatch(/^\\s*(?:INSERT\\s+INTO|UPDATE\\s+[a-z_]|DELETE\\s+FROM|TRUNCATE\\b)/im);
  expect(migration).toContain("REVOKE ALL ON FUNCTION private.get_agent_startup_packet(text, text)");
  expect(migration).toContain("TO service_role");

  const databaseTest = await readFile(
    resolve(process.cwd(), "tests/database/agent-startup-packet.sql"),
    "utf8",
  );
  expect(databaseTest).toContain("SET LOCAL ROLE service_role;");
  expect(databaseTest).toContain("SQLSTATE '54000'");
  expect(databaseTest).toContain("ROLLBACK;");
  expect(databaseTest).toContain("octet_length(v_packet::text) > 4096");
  expect(databaseTest).toContain("v_before_state IS DISTINCT FROM v_after_state");
  expect(databaseTest).toContain("has_function_privilege('anon'");
  expect(databaseTest).toContain("has_function_privilege('authenticated'");
  expect(databaseTest).toContain("has_function_privilege('service_role'");
  expect(databaseTest).toContain("source_refs did not round-trip exactly");
  expect(databaseTest).toContain("oversized packet must fail");

  const runner = await readFile(
    resolve(process.cwd(), "scripts/test-agent-startup-packet.sh"),
    "utf8",
  );
  expect(runner).toContain("CREATE DATABASE $TEST_DATABASE");
  expect(runner).toContain("DROP DATABASE IF EXISTS $TEST_DATABASE WITH (FORCE)");
  expect(runner).toContain("STARTUP_MIGRATION_FILE");
});

test("agent startup documentation requires the read-only task-specific packet", async () => {
  const agents = await readFile(resolve(process.cwd(), "AGENTS.md"), "utf8");
  const protocol = await readFile(
    resolve(process.cwd(), "docs/agent-continuity-protocol.md"),
    "utf8",
  );

  for (const content of [agents, protocol]) {
    expect(content).toContain("get_agent_startup_packet");
    expect(content).toContain("read-only");
    expect(content).toContain("begin_agent_session");
    expect(content).toMatch(/optional/i);
  }

  expect(agents).not.toContain("For every task in this repository, before inspecting code or relying on chat history, recover the live project packet");
  expect(protocol).not.toContain("At the beginning of **every new SCRAPERCREATOR chat**, before analysis, code inspection or asking the user to repeat context, call:");
});
