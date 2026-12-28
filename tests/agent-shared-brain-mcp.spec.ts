import { expect, test } from "@playwright/test";
import { readFile } from "node:fs/promises";

const functionSource = await readFile(
  new URL("../supabase/functions/agent-shared-brain-mcp/index.ts", import.meta.url),
  "utf8",
);
const configSource = await readFile(
  new URL("../supabase/config.toml", import.meta.url),
  "utf8",
);
const consoleSource = await readFile(
  new URL("../apps/agent-console/src/App.jsx", import.meta.url),
  "utf8",
);
const consoleClientSource = await readFile(
  new URL("../apps/agent-console/src/supabase.js", import.meta.url),
  "utf8",
);
const consolePackageSource = await readFile(
  new URL("../apps/agent-console/package.json", import.meta.url),
  "utf8",
);
const freeBridgeSource = await readFile(
  new URL("../apps/agent-console/src/FreeBridge.jsx", import.meta.url),
  "utf8",
);
const freeBridgeStyles = await readFile(
  new URL("../apps/agent-console/src/free-bridge.css", import.meta.url),
  "utf8",
);
const coordinatorReviewSource = await readFile(
  new URL("../apps/agent-console/src/CoordinatorReview.jsx", import.meta.url),
  "utf8",
);
const agentConsoleReadme = await readFile(
  new URL("../apps/agent-console/README.md", import.meta.url),
  "utf8",
);

const expectedTools = [
  "agent_whoami",
  "agent_startup_packet",
  "agent_read_task",
  "agent_read_event",
  "agent_list_claimable_tasks",
  "agent_claim_task",
  "agent_renew_task_lease",
  "agent_release_task_lease",
  "agent_append_event",
  "agent_save_checkpoint",
  "agent_update_task_status",
];

test("shared-brain MCP server uses Supabase OAuth discovery before user-token verification", async () => {
  expect(functionSource).toContain('withOAuthProtectedResource()');
  expect(functionSource).toContain('withSupabase({ auth: "user" })');
  expect(functionSource.indexOf("withOAuthProtectedResource()")).toBeLessThan(
    functionSource.indexOf('withSupabase({ auth: "user" })'),
  );
  expect(functionSource).toContain("pipeline(");
  expect(functionSource).toContain("Deno.serve(");
  expect(configSource).toContain("[functions.agent-shared-brain-mcp]");
  expect(configSource).toContain("verify_jwt = false");
});

test("the MCP tool registry exposes exactly the typed shared-brain contract", async () => {
  const registered = [...functionSource.matchAll(/server\.registerTool\(\s*"([^"]+)"/g)]
    .map((match) => match[1]);
  expect(registered).toEqual(expectedTools);
  for (const toolName of expectedTools) {
    expect(functionSource).toContain(`"${toolName}"`);
  }
});

test("each tool calls a fixed public RPC and never exposes arbitrary database access", async () => {
  for (const rpcName of expectedTools) {
    expect(functionSource).toContain(`"${rpcName}"`);
  }
  expect(functionSource).toContain("supabase.rpc(functionName, args)");
  expect(functionSource).not.toMatch(/\.from\s*\(/);
  expect(functionSource).not.toMatch(/SUPABASE_SERVICE_ROLE_KEY|SUPABASE_SECRET_KEY|service_role/i);
  expect(functionSource).not.toMatch(/(^|[^.\w])fetch\s*\(/m);
});

test("write tools require idempotency keys and task-scoped fencing generations", async () => {
  for (const writeTool of [
    "agent_claim_task",
    "agent_renew_task_lease",
    "agent_release_task_lease",
    "agent_append_event",
    "agent_save_checkpoint",
    "agent_update_task_status",
  ]) {
    const index = functionSource.indexOf(`"${writeTool}"`);
    expect(index).toBeGreaterThanOrEqual(0);
  }
  expect(functionSource).toContain("request_id: requestIdSchema");
  expect(functionSource).toContain("lease_generation: z.number().int().positive()");
});

test("RPC errors are reduced to safe public codes instead of leaking database messages", async () => {
  expect(functionSource).toContain("function safeRpcErrorCode");
  expect(functionSource).toContain("JSON.stringify({ error: safeCode })");
  expect(functionSource).not.toContain("error.message");
  expect(functionSource).not.toContain("console.log");
});

test("the stateless MCP endpoint rejects oversized bodies and unsupported methods", async () => {
  expect(functionSource).toContain("MAX_CONTENT_LENGTH = 64 * 1024");
  expect(functionSource).toContain('"request_too_large"');
  expect(functionSource).toContain('"method_not_allowed"');
  expect(functionSource).toContain('req.method !== "POST"');
});


test("the hosted OAuth console provides login-only and explicit consent decisions", async () => {
  expect(consoleSource).toContain("signInWithPassword");
  expect(consoleSource).toContain("getAuthorizationDetails(authorizationId)");
  expect(consoleSource).toContain("approveAuthorization(authorizationId");
  expect(consoleSource).toContain("denyAuthorization(authorizationId");
  expect(consoleSource).toContain("details.redirect_uri");
  expect(consoleSource).toContain("details.client?.name");
  expect(consoleSource).not.toContain("signUp(");
  expect(consoleSource).not.toContain(".admin.");
});

test("the OAuth console prevents open redirects and uses only a publishable browser key", async () => {
  expect(consoleSource).toContain("safeNextPath");
  expect(consoleSource).toContain("url.origin !== window.location.origin");
  expect(consoleClientSource).toContain("VITE_SUPABASE_URL");
  expect(consoleClientSource).toContain("VITE_SUPABASE_PUBLISHABLE_KEY");
  expect(consoleClientSource).not.toMatch(/SERVICE_ROLE|SECRET_KEY|service_role/i);
  expect(consolePackageSource).toContain('"@supabase/supabase-js": "2.121.0"');
});


test("the primary agent console route supports personal ChatGPT Free through explicit manual handoff", async () => {
  expect(consoleSource).toContain('path === "/bridge"');
  expect(consoleSource).toContain("FreeBridgePage");
  expect(freeBridgeSource).toContain('supabase.auth.getUser()');
  expect(freeBridgeSource).toContain('supabase.rpc("agent_whoami")');
  expect(freeBridgeSource).toContain('supabase.rpc("agent_list_claimable_tasks"');
  expect(freeBridgeSource).toContain('supabase.rpc("agent_claim_task"');
  expect(freeBridgeSource).toContain('supabase.rpc("agent_startup_packet"');
  expect(freeBridgeSource).toContain("navigator.clipboard.writeText(prompt)");
  expect(freeBridgeSource).toContain('handoff: "manual_chatgpt_free"');
  expect(freeBridgeSource).toContain('supabase.rpc("agent_start_or_resume_report_batch"');
  expect(freeBridgeSource).toContain('supabase.rpc("agent_get_active_report_batch"');
  expect(freeBridgeSource).toContain('supabase.rpc("agent_append_report_batch_part"');
  expect(freeBridgeSource).toContain('supabase.rpc("agent_finalize_report_batch"');
  expect(freeBridgeSource).toContain('supabase.rpc("agent_abandon_report_batch"');
  expect(freeBridgeSource).toContain("sha256Hex");
  expect(freeBridgeSource).toContain('supabase.rpc("agent_save_checkpoint"');
  expect(freeBridgeSource).toContain('supabase.rpc("agent_update_task_status"');
  expect(freeBridgeSource).toContain('supabase.rpc("agent_renew_task_lease"');
  expect(freeBridgeSource).toContain('supabase.auth.signOut({ scope: "local" })');
  expect(freeBridgeSource).toContain("onAuthStateChange");
  expect(freeBridgeSource).not.toContain('value="completed"');
  expect(freeBridgeSource).toContain('value="submitted"');
  expect(freeBridgeSource).toContain('status: targetStatus === "submitted" ? "handoff" : targetStatus');
  expect(freeBridgeSource).not.toMatch(/SERVICE_ROLE|SECRET_KEY|service_role|OPENAI_API_KEY/i);
  expect(coordinatorReviewSource).toContain("reportBatch.integrity_level");
  expect(coordinatorReviewSource).toContain("legacy_sequence_only");
  expect(coordinatorReviewSource).toContain("SHA-256 calculado");
  expect(freeBridgeStyles.length).toBeGreaterThan(1000);
  expect(agentConsoleReadme).toContain("ChatGPT Free manual handoff");
  expect(agentConsoleReadme).toContain("manual copy/paste bridge");
  expect(agentConsoleReadme).toContain("Do not add dependencies on");
});

test("the ChatGPT Free path does not rely on the optional OAuth/MCP flow", async () => {
  expect(consoleSource).toContain('if (path === "/oauth/consent") return <ConsentPage />');
  expect(consoleSource).toContain('if (path === "/bridge" || path === "/workspace") return <FreeBridgePage />');
  expect(freeBridgeSource).not.toContain("oauth.");
  expect(freeBridgeSource).not.toContain("MCP_URL");
  expect(freeBridgeSource).not.toContain("OPENAI_API_KEY");
});
