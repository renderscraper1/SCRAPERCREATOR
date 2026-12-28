import "jsr:@supabase/functions-js/edge-runtime.d.ts";

import { createMcpHandler, McpServer } from "npm:@modelcontextprotocol/server@^2.0.0";
import { pipeline } from "npm:@supabase/middleware@1";
import { withOAuthProtectedResource, withSupabase } from "npm:@supabase/server@1";
import { z } from "npm:zod@^4.3.6";

type JsonObject = Record<string, unknown>;
type RpcError = { code?: string; message?: string } | null;
type RpcClient = {
  rpc(
    functionName: string,
    args?: Record<string, unknown>,
  ): Promise<{ data: unknown; error: RpcError }>;
};

const MAX_CONTENT_LENGTH = 64 * 1024;
const SERVER_NAME = "scrapercreator-shared-brain";
const SERVER_VERSION = "0.1.0";

const taskIdSchema = z.string().trim().min(1).max(128);
const requestIdSchema = z.string().uuid();
const jsonObjectSchema = z.record(z.string(), z.unknown());

function responseJson(data: JsonObject, status: number): Response {
  return new Response(JSON.stringify(data), {
    status,
    headers: {
      "Content-Type": "application/json; charset=utf-8",
      "Cache-Control": "no-store",
    },
  });
}

function safeRpcErrorCode(error: RpcError): string {
  switch (error?.code) {
    case "28000":
      return "agent_authentication_required";
    case "42501":
      return "agent_capability_denied";
    case "55P03":
      return "task_lease_conflict";
    case "55000":
      return "task_state_or_lease_conflict";
    case "22023":
      return "invalid_request";
    case "23503":
    case "23505":
      return "shared_brain_constraint_conflict";
    default:
      return "shared_brain_operation_failed";
  }
}

async function callRpc(
  supabase: RpcClient,
  functionName: string,
  args: Record<string, unknown> = {},
): Promise<{ content: Array<{ type: "text"; text: string }>; isError?: boolean }> {
  // functionName and args are supplied only by the fixed tool definitions below.
  // Never accept a client-supplied SQL/RPC function name.
  const { data, error } = await supabase.rpc(functionName, args);
  if (error) {
    const safeCode = safeRpcErrorCode(error);
    return {
      isError: true,
      content: [{ type: "text", text: JSON.stringify({ error: safeCode }) }],
    };
  }
  return {
    content: [{ type: "text", text: JSON.stringify(data ?? null) }],
  };
}

function registerAgentTools(server: McpServer, supabase: RpcClient): void {
  server.registerTool(
    "agent_whoami",
    {
      description:
        "Returns the SCRAPERCREATOR principal and connection derived from the authenticated Supabase Auth identity. It does not trust an agent name supplied in a prompt.",
      inputSchema: z.object({}),
      annotations: { readOnlyHint: true },
    },
    async () => await callRpc(supabase, "agent_whoami"),
  );

  server.registerTool(
    "agent_startup_packet",
    {
      description:
        "Reads the compact, task-scoped shared startup packet for one exact task ID. The packet is read-only and capped at 4096 serialized bytes.",
      inputSchema: z.object({ task_id: taskIdSchema }),
      annotations: { readOnlyHint: true },
    },
    async ({ task_id }) =>
      await callRpc(supabase, "agent_startup_packet", { p_task_id: task_id }),
  );

  server.registerTool(
    "agent_read_task",
    {
      description: "Reads one exact SCRAPERCREATOR task by task ID.",
      inputSchema: z.object({ task_id: taskIdSchema }),
      annotations: { readOnlyHint: true },
    },
    async ({ task_id }) =>
      await callRpc(supabase, "agent_read_task", { p_task_id: task_id }),
  );

  server.registerTool(
    "agent_read_event",
    {
      description: "Reads one exact, previously recorded continuity event by UUID.",
      inputSchema: z.object({ event_id: z.string().uuid() }),
      annotations: { readOnlyHint: true },
    },
    async ({ event_id }) =>
      await callRpc(supabase, "agent_read_event", { p_event_id: event_id }),
  );

  server.registerTool(
    "agent_list_claimable_tasks",
    {
      description:
        "Lists up to 50 tasks whose dependencies are complete and which have no active lease. Listing does not claim a task.",
      inputSchema: z.object({
        limit: z.number().int().min(1).max(50).default(10),
      }),
      annotations: { readOnlyHint: true },
    },
    async ({ limit }) =>
      await callRpc(supabase, "agent_list_claimable_tasks", { p_limit: limit }),
  );

  server.registerTool(
    "agent_claim_task",
    {
      description:
        "Atomically claims one eligible task for this authenticated connection. Returns a fencing generation and a five-minute lease. Another active connection cannot claim the same task.",
      inputSchema: z.object({
        task_id: taskIdSchema,
        request_id: requestIdSchema,
      }),
      annotations: { readOnlyHint: false, destructiveHint: false },
    },
    async ({ task_id, request_id }) =>
      await callRpc(supabase, "agent_claim_task", {
        p_task_id: task_id,
        p_request_id: request_id,
      }),
  );

  server.registerTool(
    "agent_renew_task_lease",
    {
      description:
        "Renews a lease held by this authenticated connection. Requires the current fencing generation and a unique request UUID.",
      inputSchema: z.object({
        task_id: taskIdSchema,
        lease_generation: z.number().int().positive(),
        request_id: requestIdSchema,
      }),
      annotations: { readOnlyHint: false, destructiveHint: false },
    },
    async ({ task_id, lease_generation, request_id }) =>
      await callRpc(supabase, "agent_renew_task_lease", {
        p_task_id: task_id,
        p_lease_generation: lease_generation,
        p_request_id: request_id,
      }),
  );

  server.registerTool(
    "agent_release_task_lease",
    {
      description:
        "Explicitly releases a lease held by this authenticated connection. Once released, a later claim receives a higher fencing generation.",
      inputSchema: z.object({
        task_id: taskIdSchema,
        lease_generation: z.number().int().positive(),
        request_id: requestIdSchema,
      }),
      annotations: { readOnlyHint: false, destructiveHint: false },
    },
    async ({ task_id, lease_generation, request_id }) =>
      await callRpc(supabase, "agent_release_task_lease", {
        p_task_id: task_id,
        p_lease_generation: lease_generation,
        p_request_id: request_id,
      }),
  );

  server.registerTool(
    "agent_append_event",
    {
      description:
        "Appends an auditable continuity event. If task_id is provided, the current lease generation is mandatory. It cannot write directly into arbitrary tables.",
      inputSchema: z.object({
        event_type: z.enum([
          "decision",
          "progress",
          "blocker",
          "test_result",
          "incident",
          "lesson",
          "scope_change",
          "memory_repair",
        ]),
        summary: z.string().trim().min(1).max(2000),
        details: jsonObjectSchema.default({}),
        task_id: taskIdSchema.optional(),
        lease_generation: z.number().int().positive().optional(),
        source_refs: jsonObjectSchema.default({}),
        tags: z.array(z.string().max(64)).max(32).default([]),
        request_id: requestIdSchema,
      }),
      annotations: { readOnlyHint: false, destructiveHint: false },
    },
    async ({
      event_type,
      summary,
      details,
      task_id,
      lease_generation,
      source_refs,
      tags,
      request_id,
    }) =>
      await callRpc(supabase, "agent_append_event", {
        p_event_type: event_type,
        p_summary: summary,
        p_details: details,
        p_task_id: task_id ?? null,
        p_lease_generation: lease_generation ?? null,
        p_source_refs: source_refs,
        p_tags: tags,
        p_request_id: request_id,
      }),
  );

  server.registerTool(
    "agent_save_checkpoint",
    {
      description:
        "Saves a bounded, task-scoped handoff checkpoint. The checkpoint must include active_task_id and the caller must hold that task's current lease.",
      inputSchema: z.object({
        checkpoint: jsonObjectSchema,
        lease_generation: z.number().int().positive(),
        request_id: requestIdSchema,
      }),
      annotations: { readOnlyHint: false, destructiveHint: false },
    },
    async ({ checkpoint, lease_generation, request_id }) =>
      await callRpc(supabase, "agent_save_checkpoint", {
        p_checkpoint: checkpoint,
        p_lease_generation: lease_generation,
        p_request_id: request_id,
      }),
  );

  server.registerTool(
    "agent_update_task_status",
    {
      description:
        "Updates the status of a task currently leased by this connection. Completing, blocking, waiting or queuing releases the current lease.",
      inputSchema: z.object({
        task_id: taskIdSchema,
        status: z.enum(["queued", "in_progress", "blocked", "waiting", "completed"]),
        blocker: z.string().trim().max(1000).optional(),
        lease_generation: z.number().int().positive(),
        request_id: requestIdSchema,
      }),
      annotations: { readOnlyHint: false, destructiveHint: false },
    },
    async ({ task_id, status, blocker, lease_generation, request_id }) =>
      await callRpc(supabase, "agent_update_task_status", {
        p_task_id: task_id,
        p_status: status,
        p_blocker: blocker ?? null,
        p_lease_generation: lease_generation,
        p_request_id: request_id,
      }),
  );
}

Deno.serve(
  pipeline(
    [
      // OAuth metadata and the RFC 9728 challenge must be reachable before JWT validation.
      withOAuthProtectedResource(),
      // Every MCP tool receives a Supabase client scoped to the user's access token.
      withSupabase({ auth: "user" }),
    ],
    async (req, { supabase }) => {
      const contentLength = Number(req.headers.get("content-length") ?? "0");
      if (Number.isFinite(contentLength) && contentLength > MAX_CONTENT_LENGTH) {
        return responseJson({ error: "request_too_large" }, 413);
      }

      if (req.method !== "GET" && req.method !== "POST" && req.method !== "DELETE") {
        return responseJson({ error: "method_not_allowed" }, 405);
      }

      const handler = createMcpHandler(() => {
        const server = new McpServer({
          name: SERVER_NAME,
          version: SERVER_VERSION,
        });
        registerAgentTools(server, supabase as unknown as RpcClient);
        return server;
      });

      return await handler.fetch(req);
    },
  ),
);
