import { digestToUuid } from "./deterministic-uuid.ts";
// Coordinator-side bounded copy-only controller for worker shard migration.
// The source database remains authoritative; each worker acknowledges batches idempotently.
type Dict = Record<string, any>;

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "content-type, x-migration-admin-token",
  "Access-Control-Allow-Methods": "GET, POST, OPTIONS",
};
const MAX_BODY_BYTES = 16_000;
const MAIN_PROJECT_REF = "dqbutacrhqqdlvcaheuh";
const WORKER_IMPORT_FUNCTION = "shard-data-import";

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
  if (!base || !key) throw new Error("coordinator_service_key_missing");
  const headers = new Headers(options.headers || {});
  headers.set("apikey", key);
  headers.set("Authorization", "Bearer " + key);
  headers.set("Content-Type", "application/json");
  return await fetch(base + "/rest/v1/" + path, { ...options, headers });
}
async function readJson(response: Response): Promise<unknown> {
  const raw = await response.text();
  if (!response.ok) throw new Error("database_request_failed_" + response.status + "_" + raw.slice(0, 600));
  if (!raw) return null;
  try { return JSON.parse(raw); } catch { throw new Error("database_response_invalid_json"); }
}
async function dbRows(path: string): Promise<Dict[]> {
  const value = await readJson(await dbFetch(path));
  if (!Array.isArray(value)) throw new Error("database_rows_expected");
  return value as Dict[];
}
async function dbRpc(name: string, args: Dict): Promise<any> {
  return await readJson(await dbFetch("rpc/" + name, {
    method: "POST",
    body: JSON.stringify(args),
  }));
}
async function parseBody(req: Request): Promise<Dict> {
  const raw = await req.text();
  if (raw.length > MAX_BODY_BYTES) throw new Error("request_too_large");
  let value: unknown;
  try { value = JSON.parse(raw); } catch { throw new Error("invalid_json"); }
  if (!value || typeof value !== "object" || Array.isArray(value)) throw new Error("json_object_required");
  return value as Dict;
}
async function authorized(req: Request): Promise<boolean> {
  const token = req.headers.get("x-migration-admin-token") || "";
  if (!token || token.length > 256) return false;
  try {
    return await dbRpc("verify_shard_data_migration_admin_token", { p_token: token }) === true;
  } catch {
    return false;
  }
}
async function sha256Hex(input: string): Promise<string> {
  const bytes = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(input));
  return [...new Uint8Array(bytes)].map((b) => b.toString(16).padStart(2, "0")).join("");
}
async function fetchWithTimeout(url: string, init: RequestInit, timeoutMs = 60_000): Promise<Response> {
  const controller = new AbortController();
  const timeout = setTimeout(() => controller.abort(), timeoutMs);
  try {
    return await fetch(url, { ...init, signal: controller.signal });
  } finally {
    clearTimeout(timeout);
  }
}
async function workerToken(shardId: string): Promise<string> {
  const value = await dbRpc("get_shard_data_import_token", { p_shard_id: shardId });
  if (typeof value === "string" && value.length >= 32) return value;
  throw new Error("worker_import_token_missing_" + shardId);
}
async function workerPost(target: Dict, token: string, body: Dict): Promise<Dict> {
  const url = String(target.project_url || "").replace(/\/$/, "") +
    "/functions/v1/" + WORKER_IMPORT_FUNCTION;
  const response = await fetchWithTimeout(url, {
    method: "POST",
    headers: {
      "Content-Type": "application/json",
      "x-shard-import-token": token,
    },
    body: JSON.stringify(body),
  });
  const raw = await response.text();
  let parsed: any = {};
  try { parsed = raw ? JSON.parse(raw) : {}; } catch { parsed = { raw: raw.slice(0, 500) }; }
  if (!response.ok) {
    throw new Error("worker_import_failed_" + response.status + "_" +
      String(parsed.error || raw).slice(0, 700));
  }
  return parsed as Dict;
}
async function releaseLease(runId: string, leaseToken: string, error: string | null): Promise<void> {
  try {
    await dbRpc("release_shard_data_migration_run", {
      p_run_id: runId,
      p_lease_token: leaseToken,
      p_error: error,
    });
  } catch { /* lease expires automatically if release is unavailable */ }
}
async function progressStatus(runId: string): Promise<Dict> {
  const [runRows, progressRows] = await Promise.all([
    dbRows("shard_data_migration_runs?run_id=eq." + encodeURIComponent(runId) +
      "&select=run_id,status,assignment_seed,source_domain_count,unknown_queue_rows,created_at,started_at,completed_at,last_error,delta_capture_enabled&limit=1"),
    dbRows("shard_data_migration_progress?run_id=eq." + encodeURIComponent(runId) +
      "&select=shard_id,bucket_index,table_name,rows_exported,batches_completed,is_complete,last_error&order=bucket_index.asc,table_order.asc"),
  ]);
  if (!runRows.length) throw new Error("migration_run_not_found");
  const incomplete = progressRows.filter((x) => x.is_complete !== true);
  const tableTotals = new Map<string, { rows: number; done: number; tasks: number }>();
  for (const p of progressRows) {
    const v = tableTotals.get(String(p.table_name)) || { rows: 0, done: 0, tasks: 0 };
    v.rows += Number(p.rows_exported || 0);
    v.done += p.is_complete === true ? 1 : 0;
    v.tasks += 1;
    tableTotals.set(String(p.table_name), v);
  }
  return {
    run: runRows[0],
    progress_tasks: progressRows.length,
    completed_tasks: progressRows.length - incomplete.length,
    incomplete_tasks: incomplete.length,
    rows_exported: progressRows.reduce((n, p) => n + Number(p.rows_exported || 0), 0),
    tables: [...tableTotals.entries()].map(([table_name, v]) => ({
      table_name, rows_exported: v.rows, completed_shards: v.done, shard_tasks: v.tasks,
    })),
  };
}
async function processMigration(body: Dict): Promise<Response> {
  const runId = String(body.run_id || "");
  if (!/^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i.test(runId)) {
    return json({ error: "run_id_uuid_required" }, 400);
  }
  const maxBatches = Math.max(1, Math.min(25, Math.trunc(Number(body.max_batches ?? 10))));
  const batchSize = Math.max(1, Math.min(500, Math.trunc(Number(body.batch_size ?? 250))));

  const leaseToken = await dbRpc("claim_shard_data_migration_run", {
    p_run_id: runId,
    p_lease_seconds: 180,
  });
  if (typeof leaseToken !== "string" || !leaseToken) {
    return json({ run_id: runId, status: "busy_or_not_copying", processed_batches: 0 }, 202);
  }

  let processedBatches = 0;
  let rowsImported = 0;
  let lastShard: string | null = null;
  let lastTable: string | null = null;

  try {
    const runRows = await dbRows("shard_data_migration_runs?run_id=eq." +
      encodeURIComponent(runId) + "&select=run_id,source_project_ref,status,delta_capture_enabled&limit=1");
    const isCatchup = String(body.action || "process") === "catchup";
    if (!runRows.length
        || (runRows[0].status !== "copying" && !(isCatchup && runRows[0].status === "completed" && runRows[0].delta_capture_enabled === true))) {
      throw new Error("migration_run_not_copying_or_catchup_not_enabled");
    }
    const sourceProjectRef = String(runRows[0].source_project_ref);
    const targets = await dbRows("shard_data_migration_targets?enabled=eq.true&select=shard_id,project_ref,project_url,bucket_index&order=bucket_index.asc");
    if (targets.length !== 4) throw new Error("exactly_four_enabled_worker_targets_required");

    for (let round = 0; round < maxBatches; round++) {
      // Work one batch per shard concurrently. This avoids draining all ten
      // tables into worker-8991 before the other three destinations begin.
      const pendingProgress = await dbRows(
        "shard_data_migration_progress?run_id=eq." + encodeURIComponent(runId) +
        "&is_complete=eq.false&select=run_id,shard_id,bucket_index,table_name,last_cursor,table_order" +
        "&order=table_order.asc,bucket_index.asc"
      );
      const firstTaskByShard = new Map<string, Dict>();
      for (const item of pendingProgress) {
        const shard = String(item.shard_id);
        if (!firstTaskByShard.has(shard)) firstTaskByShard.set(shard, item);
      }
      const baseTasks = [...firstTaskByShard.values()].slice(0, 4);

      if (baseTasks.length > 0) {
        const results = await Promise.all(baseTasks.map(async (progress) => {
          const shardId = String(progress.shard_id);
          const tableName = String(progress.table_name);
          const target = targets.find((x) => x.shard_id === shardId);
          if (!target) throw new Error("migration_target_missing_" + shardId);

          const exported = await dbRpc("export_shard_data_migration_batch", {
            p_run_id: runId,
            p_lease_token: leaseToken,
            p_shard_id: shardId,
            p_table_name: tableName,
            p_after_cursor: progress.last_cursor ?? null,
            p_limit: batchSize,
          });
          if (!exported || !Array.isArray(exported.rows)) {
            throw new Error("migration_export_invalid_response");
          }

          const rowCount = Number(exported.row_count || 0);
          if (rowCount === 0) {
            await dbRpc("advance_shard_data_migration_progress", {
              p_run_id: runId,
              p_lease_token: leaseToken,
              p_shard_id: shardId,
              p_table_name: tableName,
              p_after_cursor: progress.last_cursor ?? null,
              p_next_cursor: exported.next_cursor ?? null,
              p_batch_id: null,
              p_payload_sha256: null,
              p_row_count: 0,
              p_done: true,
            });
            return { shardId, tableName, rows: 0, batches: 0 };
          }

          const sourceDigest = String(exported.payload_sha256 || "");
          if (!/^[0-9a-f]{64}$/.test(sourceDigest) || rowCount !== exported.rows.length) {
            throw new Error("migration_export_digest_or_count_invalid");
          }
          const payloadDigest = await sha256Hex(JSON.stringify(exported.rows));
          const deterministic = await sha256Hex([
            runId, shardId, tableName, String(progress.last_cursor ?? "START"), payloadDigest,
          ].join(":"));
          const batchId = digestToUuid(deterministic);
          const token = await workerToken(shardId);
          const imported = await workerPost(target, token, {
            action: "import_batch",
            run_id: runId,
            shard_id: shardId,
            source_project_ref: sourceProjectRef,
            table_name: tableName,
            batch_id: batchId,
            rows: exported.rows,
            row_count: rowCount,
            payload_sha256: payloadDigest,
          });
          if (imported.applied !== true || imported.payload_sha256 !== payloadDigest) {
            throw new Error("worker_import_receipt_invalid_" + shardId + "_" + tableName);
          }
          await dbRpc("advance_shard_data_migration_progress", {
            p_run_id: runId,
            p_lease_token: leaseToken,
            p_shard_id: shardId,
            p_table_name: tableName,
            p_after_cursor: progress.last_cursor ?? null,
            p_next_cursor: exported.next_cursor ?? null,
            p_batch_id: batchId,
            p_payload_sha256: payloadDigest,
            p_row_count: rowCount,
            p_done: exported.done === true,
          });
          return { shardId, tableName, rows: rowCount, batches: 1 };
        }));

        for (const result of results) {
          rowsImported += result.rows;
          processedBatches += result.batches;
          lastShard = result.shardId;
          lastTable = result.tableName;
        }
        continue;
      }

      // The baseline cursors are drained. Replay changed keys until the delta
      // ledger is empty. A null owner means a new/unassigned domain and must
      // block reconciliation rather than silently dropping that write.
      const unassignedDeltas = await dbRows(
        "shard_data_migration_deltas?run_id=eq." + encodeURIComponent(runId) +
        "&processed_at=is.null&shard_id=is.null&select=delta_id,table_name,canonical_domain&order=delta_id.asc&limit=1"
      );
      if (unassignedDeltas.length) {
        const item = unassignedDeltas[0];
        throw new Error(
          "migration_delta_unassigned_domain_" + String(item.canonical_domain || "unknown") +
          "_" + String(item.table_name)
        );
      }

      const pendingDeltaRows = await dbRows(
        "shard_data_migration_deltas?run_id=eq." + encodeURIComponent(runId) +
        "&processed_at=is.null&select=delta_id,shard_id,table_name&order=delta_id.asc&limit=1000"
      );
      const firstDeltaByShard = new Map<string, Dict>();
      for (const item of pendingDeltaRows) {
        const shard = String(item.shard_id || "");
        if (shard && !firstDeltaByShard.has(shard)) firstDeltaByShard.set(shard, item);
      }
      const deltaTasks = [...firstDeltaByShard.values()].slice(0, 4);

      if (deltaTasks.length > 0) {
        const results = await Promise.all(deltaTasks.map(async (item) => {
          const shardId = String(item.shard_id);
          const tableName = String(item.table_name);
          const target = targets.find((x) => x.shard_id === shardId);
          if (!target) throw new Error("migration_delta_target_missing_" + shardId);

          const exported = await dbRpc("export_shard_data_migration_delta_batch", {
            p_run_id: runId,
            p_lease_token: leaseToken,
            p_shard_id: shardId,
            p_table_name: tableName,
            p_limit: Math.min(batchSize, 250),
          });
          const eventIds = exported?.event_ids;
          const deltaRows = exported?.rows;
          const deleteKeys = exported?.delete_keys;
          const eventCount = Number(exported?.event_count || 0);
          if (!Array.isArray(eventIds) || !Array.isArray(deltaRows) ||
              !Array.isArray(deleteKeys) || !Number.isInteger(eventCount)) {
            throw new Error("migration_delta_export_invalid_response");
          }
          if (eventCount === 0) return { shardId, tableName, rows: 0, batches: 0 };
          if (deltaRows.length + deleteKeys.length !== eventCount || !eventIds.length) {
            throw new Error("migration_delta_export_count_mismatch");
          }

          // Property order is part of the authenticated transport digest and
          // must match the worker endpoint's exact JSON.stringify payload.
          const transportPayload = {
            event_ids: eventIds,
            rows: deltaRows,
            delete_keys: deleteKeys,
          };
          const payloadDigest = await sha256Hex(JSON.stringify(transportPayload));
          const deterministic = await sha256Hex([
            runId, shardId, tableName, eventIds.join(","), payloadDigest,
          ].join(":"));
          const batchId = digestToUuid(deterministic);
          const token = await workerToken(shardId);
          const imported = await workerPost(target, token, {
            action: "import_delta_batch",
            run_id: runId,
            shard_id: shardId,
            source_project_ref: sourceProjectRef,
            table_name: tableName,
            batch_id: batchId,
            event_ids: eventIds,
            rows: deltaRows,
            delete_keys: deleteKeys,
            event_count: eventCount,
            payload_sha256: payloadDigest,
          });
          if (imported.applied !== true || imported.payload_sha256 !== payloadDigest) {
            throw new Error("worker_delta_import_receipt_invalid_" + shardId + "_" + tableName);
          }
          await dbRpc("ack_shard_data_migration_delta_batch", {
            p_run_id: runId,
            p_lease_token: leaseToken,
            p_shard_id: shardId,
            p_table_name: tableName,
            p_event_ids: eventIds,
            p_batch_id: batchId,
            p_payload_sha256: payloadDigest,
            p_row_count: eventCount,
          });
          return { shardId, tableName, rows: eventCount, batches: 1 };
        }));

        for (const result of results) {
          rowsImported += result.rows;
          processedBatches += result.batches;
          lastShard = result.shardId;
          lastTable = result.tableName;
        }
        continue;
      }

      // Baseline and delta queues are empty. Verify receipts and physical row
      // counts while the coordinator's exclusive delta barrier is held.
      const workerManifests: Dict[] = [];
      for (const target of targets) {
        const shardId = String(target.shard_id);
        const token = await workerToken(shardId);
        const manifest = await workerPost(target, token, {
          action: "reconcile",
          run_id: runId,
          shard_id: shardId,
          source_project_ref: sourceProjectRef,
        });
        if (!manifest || !Array.isArray((manifest as Dict).receipts)) {
          throw new Error("worker_reconciliation_manifest_invalid_" + shardId);
        }
        workerManifests.push({
          ...(manifest as Dict),
          shard_id: shardId,
          project_ref: String(target.project_ref),
          source_project_ref: sourceProjectRef,
        });
      }

      const reconciliation = await dbRpc("confirm_shard_data_migration_reconciliation", {
        p_run_id: runId,
        p_lease_token: leaseToken,
        p_worker_manifests: workerManifests,
      }) as Dict;
      if (reconciliation?.verified !== true) {
        if (reconciliation?.reason === "migration_delta_events_pending") {
          // A writer acquired the shared lock just before the final barrier.
          // Re-enter the loop and drain that event instead of failing the run.
          continue;
        }
        throw new Error(
          "migration_reconciliation_failed_" +
          String(reconciliation?.reason || "unknown") +
          (reconciliation?.table_name ? "_" + String(reconciliation.table_name) : "")
        );
      }

      if (runRows[0].status === "completed") {
        const pendingAfterCheck = await dbRows(
          "shard_data_migration_deltas?run_id=eq." + encodeURIComponent(runId) +
          "&processed_at=is.null&select=delta_id&limit=1"
        );
        if (pendingAfterCheck.length) continue;
        const status = await progressStatus(runId);
        await releaseLease(runId, leaseToken, null);
        return json({
          run_id: runId,
          status: "completed_caught_up",
          processed_batches: processedBatches,
          rows_imported: rowsImported,
          reconciliation_verified: true,
          progress: status,
          source_rows_deleted: 0,
        });
      }

      const completed = await dbRpc("complete_shard_data_migration_run", {
        p_run_id: runId,
        p_lease_token: leaseToken,
      });
      if (completed !== true) {
        // A writer may have committed a fresh delta between the manifest and
        // completion barriers. Do not finalize; let the next bounded request
        // import the newly recorded key.
        continue;
      }

      for (const target of targets) {
        const token = await workerToken(String(target.shard_id));
        await workerPost(target, token, {
          action: "finalize",
          shard_id: target.shard_id,
        });
      }
      return json({
        run_id: runId,
        status: "completed",
        processed_batches: processedBatches,
        rows_imported: rowsImported,
        reconciliation_verified: true,
        source_rows_deleted: 0,
        next_phase: "dispatcher/result-sync shadow validation before cutover",
      });
    }

    const status = await progressStatus(runId);
    await releaseLease(runId, leaseToken, null);
    return json({
      run_id: runId,
      status: "copying",
      processed_batches: processedBatches,
      rows_imported: rowsImported,
      last_shard: lastShard,
      last_table: lastTable,
      progress: status,
      source_rows_deleted: 0,
    });
  } catch (error) {
    const message = error instanceof Error ? error.message : "migration_controller_failed";
    await releaseLease(runId, leaseToken, message);
    return json({
      run_id: runId,
      status: "error",
      processed_batches: processedBatches,
      rows_imported: rowsImported,
      last_shard: lastShard,
      last_table: lastTable,
      error: message,
      source_rows_deleted: 0,
    }, 502);
  }
}

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.method === "GET") {
    return json({
      service: "shard-data-migration-controller",
      protocol_version: 2,
      mode: "copy_and_delta_catchup",
      actions: ["status", "process", "catchup"],
      parallel_worker_batches: 4,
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
  if (!(await authorized(req))) return json({ error: "migration_admin_unauthorized" }, 401);

  const action = String(body.action || "process");
  if (action === "process" || action === "catchup") {
    try {
      return await processMigration(body);
    } catch (error) {
      return json({ error: error instanceof Error ? error.message : "migration_status_failed" }, 502);
    }
  }
  if (action === "status") {
    const runId = String(body.run_id || "");
    try {
      return json(await progressStatus(runId));
    } catch (error) {
      return json({ error: error instanceof Error ? error.message : "migration_status_failed" }, 404);
    }
  }
  return json({ error: "unknown_action" }, 400);
});
