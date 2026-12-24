// Authenticated, idempotent import endpoint for a SCRAPERCREATOR worker shard.
// Operational extraction tokens are separate and remain disabled during data migration.
type Dict = Record<string, unknown>;

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "content-type, x-shard-import-token",
  "Access-Control-Allow-Methods": "GET, POST, OPTIONS",
};
const MAX_BODY_BYTES = 8_000_000;
const ALLOWED_TABLES = new Set([
  "site_profiles", "site_catalog_profiles", "site_crawl_jobs",
  "site_categories", "site_category_pages", "site_crawl_candidates",
  "product_extractions", "product_extraction_runs",
  "product_extraction_queue", "product_enrichment_queue",
]);

function json(data: unknown, status = 200): Response {
  return new Response(JSON.stringify(data), {
    status,
    headers: { ...CORS, "Content-Type": "application/json; charset=utf-8" },
  });
}
function env(name: string): string {
  return (Deno.env.get(name) || "").trim();
}
function serviceKey(): string {
  return env("SUPABASE_SERVICE_ROLE_KEY") || env("SUPABASE_SECRET_KEY");
}
async function dbFetch(path: string, options: RequestInit = {}): Promise<Response> {
  const base = env("SUPABASE_URL");
  const key = serviceKey();
  if (!base || !key) throw new Error("worker_supabase_service_key_missing");
  const headers = new Headers(options.headers || {});
  headers.set("apikey", key);
  headers.set("Authorization", "Bearer " + key);
  headers.set("Content-Type", "application/json");
  return await fetch(base + "/rest/v1/" + path, { ...options, headers });
}
async function dbRpc(name: string, args: Dict): Promise<unknown> {
  const response = await dbFetch("rpc/" + name, {
    method: "POST",
    body: JSON.stringify(args),
  });
  const raw = await response.text();
  if (!response.ok) throw new Error(name + "_failed_" + response.status + "_" + raw.slice(0, 500));
  try { return JSON.parse(raw); } catch { return raw; }
}
async function parseBody(req: Request): Promise<Dict> {
  const raw = await req.text();
  if (raw.length > MAX_BODY_BYTES) throw new Error("request_too_large");
  let value: unknown;
  try { value = JSON.parse(raw); } catch { throw new Error("invalid_json"); }
  if (!value || typeof value !== "object" || Array.isArray(value)) throw new Error("json_object_required");
  return value as Dict;
}
async function sha256Hex(input: string): Promise<string> {
  const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(input));
  return [...new Uint8Array(digest)].map((b) => b.toString(16).padStart(2, "0")).join("");
}
function isUuid(value: unknown): value is string {
  return typeof value === "string" &&
    /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i.test(value);
}
async function authorize(req: Request, shardId: string): Promise<boolean> {
  const token = req.headers.get("x-shard-import-token") || "";
  if (!token || token.length > 256) return false;
  try {
    const result = await dbRpc("verify_shard_data_import_token", {
      p_shard_id: shardId,
      p_token: token,
    });
    return result === true;
  } catch {
    return false;
  }
}

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.method === "GET") {
    return json({
      service: "shard-data-import",
      protocol_version: 1,
      mode: "copy_only",
      actions: ["import_batch", "import_delta_batch", "reconcile", "finalize"],
    });
  }
  if (req.method !== "POST") return json({ error: "method_not_allowed" }, 405);

  let body: Dict;
  try {
    body = await parseBody(req);
  } catch (error) {
    const message = error instanceof Error ? error.message : "invalid_request";
    return json({ error: message }, message === "request_too_large" ? 413 : 400);
  }

  const shardId = String(body.shard_id || "").trim();
  if (!/^[a-z][a-z0-9_-]{1,47}$/.test(shardId)) return json({ error: "invalid_shard_id" }, 400);
  if (!(await authorize(req, shardId))) return json({ error: "import_unauthorized" }, 401);

  const action = String(body.action || "import_batch");
  try {
    if (action === "reconcile") {
      const runId = body.run_id;
      const sourceProjectRef = String(body.source_project_ref || "");
      if (!isUuid(runId)) return json({ error: "run_id_uuid_required" }, 400);
      if (!/^[a-z0-9]{20}$/.test(sourceProjectRef)) {
        return json({ error: "invalid_source_project_ref" }, 400);
      }
      const manifest = await dbRpc("get_shard_data_import_reconciliation", {
        p_run_id: runId,
        p_shard_id: shardId,
        p_source_project_ref: sourceProjectRef,
      });
      return json(manifest);
    }
    if (action === "finalize") {
      const result = await dbRpc("finish_shard_data_import", { p_shard_id: shardId });
      return json({ finalized: true, result });
    }
    if (action === "import_delta_batch") {
      const runId = body.run_id;
      const batchId = body.batch_id;
      const sourceProjectRef = String(body.source_project_ref || "");
      const tableName = String(body.table_name || "");
      const rows = body.rows;
      const deleteKeys = body.delete_keys;
      const eventIds = body.event_ids;
      const eventCount = Number(body.event_count);
      const payloadSha256 = String(body.payload_sha256 || "");

      if (!isUuid(runId) || !isUuid(batchId)) {
        return json({ error: "run_id_and_batch_id_uuid_required" }, 400);
      }
      if (!/^[a-z0-9]{20}$/.test(sourceProjectRef)) {
        return json({ error: "invalid_source_project_ref" }, 400);
      }
      if (!ALLOWED_TABLES.has(tableName)) return json({ error: "table_not_allowlisted" }, 400);
      if (!Array.isArray(rows) || rows.length > 250
          || !Array.isArray(deleteKeys) || deleteKeys.length > 250
          || !Array.isArray(eventIds) || eventIds.length < 1
          || !Number.isInteger(eventCount) || eventCount < 1
          || rows.length + deleteKeys.length !== eventCount
          || rows.length + deleteKeys.length > 250) {
        return json({ error: "invalid_delta_rows_delete_keys_or_count" }, 400);
      }
      if (!eventIds.every((id) => Number.isSafeInteger(id) && id > 0)) {
        return json({ error: "invalid_delta_event_ids" }, 400);
      }
      if (!/^[0-9a-f]{64}$/.test(payloadSha256)) {
        return json({ error: "invalid_payload_digest" }, 400);
      }
      const transportPayload = {
        event_ids: eventIds,
        rows,
        delete_keys: deleteKeys,
      };
      const receivedDigest = await sha256Hex(JSON.stringify(transportPayload));
      if (receivedDigest !== payloadSha256) {
        return json({ error: "delta_import_payload_digest_mismatch" }, 400);
      }

      const result = await dbRpc("apply_shard_data_import_delta_batch", {
        p_run_id: runId,
        p_shard_id: shardId,
        p_source_project_ref: sourceProjectRef,
        p_table_name: tableName,
        p_batch_id: batchId,
        p_rows: rows,
        p_delete_keys: deleteKeys,
        p_payload_sha256: payloadSha256,
        p_event_count: eventCount,
      }) as Record<string, unknown>;
      return json(result);
    }
    if (action !== "import_batch") return json({ error: "unknown_action" }, 400);

    const runId = body.run_id;
    const batchId = body.batch_id;
    const sourceProjectRef = String(body.source_project_ref || "");
    const tableName = String(body.table_name || "");
    const rows = body.rows;
    const rowCount = Number(body.row_count);
    const payloadSha256 = String(body.payload_sha256 || "");

    if (!isUuid(runId) || !isUuid(batchId)) return json({ error: "run_id_and_batch_id_uuid_required" }, 400);
    if (!/^[a-z0-9]{20}$/.test(sourceProjectRef)) return json({ error: "invalid_source_project_ref" }, 400);
    if (!ALLOWED_TABLES.has(tableName)) return json({ error: "table_not_allowlisted" }, 400);
    if (!Array.isArray(rows) || rows.length < 1 || rows.length > 500 || rows.length !== rowCount) {
      return json({ error: "invalid_rows_or_row_count" }, 400);
    }
    if (!/^[0-9a-f]{64}$/.test(payloadSha256)) return json({ error: "invalid_payload_digest" }, 400);
    const receivedDigest = await sha256Hex(JSON.stringify(rows));
    if (receivedDigest !== payloadSha256) return json({ error: "import_payload_digest_mismatch" }, 400);

    const result = await dbRpc("apply_shard_data_import_batch", {
      p_run_id: runId,
      p_shard_id: shardId,
      p_source_project_ref: sourceProjectRef,
      p_table_name: tableName,
      p_batch_id: batchId,
      p_rows: rows,
      p_payload_sha256: payloadSha256,
      p_row_count: rowCount,
    });
    return json(result);
  } catch (error) {
    return json({
      error: error instanceof Error ? error.message : "unexpected_import_error",
    }, 502);
  }
});
