#!/usr/bin/env node
/**
 * Manual, bounded, domain-aware SCRAPERCREATOR shard migration runner.
 * Uses existing coordinator RPCs and worker shard-data-import endpoints.
 * Never invokes shard-data-migration-controller and never deletes source data.
 */
import { createHash } from "node:crypto";
import { pathToFileURL } from "node:url";

const DEFAULT_URL = "https://dqbutacrhqqdlvcaheuh.supabase.co";
const RUN_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;
const SHA_RE = /^[0-9a-f]{64}$/;
const WORKER_FN = "shard-data-import";
const WORKERS = 4;
const MAX_BODY_BYTES = 7_500_000;
const LEASE_SECONDS = 300;
const BASELINE_ROUNDS_PER_LEASE = 10;
const CATCHUP_ROUNDS_PER_LEASE = 25;
const ALLOWED_TABLES = new Set([
  "site_profiles", "site_catalog_profiles", "site_crawl_jobs",
  "site_categories", "site_category_pages", "site_crawl_candidates",
  "product_extractions", "product_extraction_runs",
  "product_extraction_queue", "product_enrichment_queue",
]);

export function sha256Hex(value) {
  return createHash("sha256").update(value, "utf8").digest("hex");
}

export function digestToUuid(hex) {
  if (typeof hex !== "string" || !SHA_RE.test(hex)) throw new Error("sha256_hex_required");
  const chars = hex.slice(0, 32).toLowerCase().split("");
  chars[12] = "8";
  chars[16] = ((Number.parseInt(chars[16], 16) & 3) | 8).toString(16);
  const value = chars.join("");
  return value.slice(0, 8) + "-" + value.slice(8, 12) + "-" +
    value.slice(12, 16) + "-" + value.slice(16, 20) + "-" + value.slice(20, 32);
}

export function boundedInteger(value, name, fallback, min, max) {
  const parsed = value === undefined || value === null || value === "" ? fallback : Number(value);
  if (!Number.isSafeInteger(parsed) || parsed < min || parsed > max) {
    throw new Error(name + "_must_be_between_" + min + "_and_" + max);
  }
  return parsed;
}

export function parseJsonPreservingUnsafeIntegers(rawJson) {
  if (typeof rawJson !== "string") {
    throw new Error("migration_export_rows_json_text_required");
  }
  try {
    return JSON.parse(rawJson, (key, value, context) => {
      if (typeof value === "number" && Number.isInteger(value) && !Number.isSafeInteger(value)) {
        const source = context?.source;
        if (typeof source !== "string" || !/^-?\d+$/.test(source)) {
          throw new Error("unsafe_integer_source_token_unavailable");
        }
        return source;
      }
      return value;
    });
  } catch {
    throw new Error("migration_export_rows_json_invalid_or_unsafe");
  }
}

export function normalizeMigrationTransportRows(tableName, rows) {
  if (!Array.isArray(rows)) throw new Error("migration_export_rows_array_required");
  const numericTextFields = {
    site_catalog_profiles: ["confidence"],
    site_categories: ["confidence"],
    site_crawl_candidates: ["score"],
    product_extractions: ["price", "confidence", "identity_confidence"],
  };
  return rows.map((sourceRow) => {
    if (!sourceRow || typeof sourceRow !== "object" || Array.isArray(sourceRow)) {
      throw new Error("migration_export_row_object_required");
    }
    const row = { ...sourceRow };
    for (const field of numericTextFields[tableName] || []) {
      if (row[field] !== null && row[field] !== undefined && typeof row[field] === "number") {
        row[field] = String(row[field]);
      }
    }
    // PostgreSQL bigint IDs must remain exact through JSON.parse/JSON.stringify.
    // Strings are cast back to bigint by jsonb_populate_recordset on the worker.
    if (tableName === "product_extraction_runs" && row.id !== null && row.id !== undefined) {
      row.id = String(row.id);
    }
    return row;
  });
}

export function parseAndVerifySourceExport(exported, tableName) {
  if (!exported || typeof exported !== "object" ||
      typeof exported.rows_json_text !== "string" ||
      !SHA_RE.test(String(exported.payload_sha256 || ""))) {
    throw new Error("migration_source_export_envelope_invalid");
  }
  const actualSourceDigest = sha256Hex(exported.rows_json_text);
  if (actualSourceDigest !== exported.payload_sha256) {
    throw new Error("migration_source_payload_digest_mismatch");
  }
  const parsedRows = parseJsonPreservingUnsafeIntegers(exported.rows_json_text);
  if (!Array.isArray(parsedRows)) throw new Error("migration_export_rows_array_required");
  const expectedCount = Number(exported.row_count);
  if (!Number.isSafeInteger(expectedCount) || expectedCount < 0 ||
      expectedCount !== parsedRows.length) {
    throw new Error("migration_export_row_count_mismatch");
  }
  return normalizeMigrationTransportRows(tableName, parsedRows);
}

export function buildStatusReport(snapshot) {
  if (!snapshot || typeof snapshot !== "object") {
    throw new Error("migration_status_snapshot_invalid");
  }
  const { run, progress, targets, delta } = snapshot;
  if (!run || !Array.isArray(progress) || !Array.isArray(targets) ||
      !delta || typeof delta !== "object") {
    throw new Error("migration_status_snapshot_shape_invalid");
  }
  if (targets.length !== WORKERS) {
    throw new Error("exactly_four_enabled_worker_targets_required");
  }
  for (const target of targets) {
    let url;
    try {
      url = new URL(String(target.project_url || ""));
    } catch {
      throw new Error("invalid_worker_project_url_" + String(target.shard_id));
    }
    if (url.protocol !== "https:" || !url.hostname.endsWith(".supabase.co")) {
      throw new Error("invalid_worker_project_url_" + String(target.shard_id));
    }
  }

  const deltaCountsAvailable = delta.available === true;
  let deltaReport;
  let deltaPending = null;
  let deltaUnassigned = null;
  if (deltaCountsAvailable) {
    const deltaTotal = Number(delta.events_total);
    deltaPending = Number(delta.events_pending);
    deltaUnassigned = Number(delta.events_unassigned);
    if (!Number.isSafeInteger(deltaTotal) || deltaTotal < 0 ||
        !Number.isSafeInteger(deltaPending) || deltaPending < 0 ||
        deltaPending > deltaTotal ||
        !Number.isSafeInteger(deltaUnassigned) || deltaUnassigned < 0 ||
        deltaUnassigned > deltaPending) {
      throw new Error("migration_status_delta_counts_invalid");
    }
    deltaReport = {
      counts_available: true,
      events_total: deltaTotal,
      events_pending: deltaPending,
      events_processed: deltaTotal - deltaPending,
      events_unassigned: deltaUnassigned,
    };
  } else {
    // Unknown counts must stay null; never render an unavailable metric as zero.
    deltaReport = {
      counts_available: false,
      events_total: null,
      events_pending: null,
      events_processed: null,
      events_unassigned: null,
      note: String(delta.reason || "delta_counts_not_measured_in_status"),
    };
  }

  const taskCount = progress.length;
  const tasksComplete = progress.filter((item) => item.is_complete === true).length;
  const rowsExported = progress.reduce((sum, item) => sum + Number(item.rows_exported || 0), 0);
  const batchesCompleted = progress.reduce((sum, item) => sum + Number(item.batches_completed || 0), 0);
  const byTable = new Map();
  for (const item of progress) {
    const entry = byTable.get(item.table_name) || {
      table_name: item.table_name, tasks: 0, completed_tasks: 0, rows_exported: 0,
    };
    entry.tasks += 1;
    entry.completed_tasks += item.is_complete === true ? 1 : 0;
    entry.rows_exported += Number(item.rows_exported || 0);
    byTable.set(item.table_name, entry);
  }
  const fullyReconciled = run.status === "completed" &&
    run.reconciliation_required === false &&
    Boolean(run.reconciliation_verified_at) &&
    deltaCountsAvailable && deltaPending === 0 && deltaUnassigned === 0;

  return {
    run,
    workers_configured: targets.length,
    baseline: {
      tasks_total: taskCount,
      tasks_completed: tasksComplete,
      task_completion_pct: taskCount ? Number((100 * tasksComplete / taskCount).toFixed(2)) : 0,
      rows_exported: rowsExported,
      batches_completed: batchesCompleted,
      tables: [...byTable.values()],
    },
    delta: deltaReport,
    migration_completion_pct: fullyReconciled ? 100 : 0,
    migration_reconciliation_complete: fullyReconciled,
    source_rows_deleted: 0,
  };
}

export function buildRunConfig(env = process.env) {
  const action = String(env.MIGRATION_ACTION || "status").trim();
  if (!["status", "process", "catchup"].includes(action)) {
    throw new Error("MIGRATION_ACTION_must_be_status_process_or_catchup");
  }
  const runId = String(env.MIGRATION_RUN_ID || "").trim();
  if (!RUN_RE.test(runId)) throw new Error("MIGRATION_RUN_ID_must_be_a_valid_uuid");

  const supabaseUrl = String(env.SUPABASE_URL || DEFAULT_URL).trim().replace(/\/+$/, "");
  const parsedUrl = new URL(supabaseUrl);
  if (parsedUrl.protocol !== "https:" || !parsedUrl.hostname.endsWith(".supabase.co")) {
    throw new Error("SUPABASE_URL_must_be_an_https_supabase_project_url");
  }

  const serviceKey = String(env.SUPABASE_SERVICE_ROLE_KEY || env.SUPABASE_SECRET_KEY || "").trim();
  if (!serviceKey) throw new Error("SUPABASE_SERVICE_ROLE_KEY_environment_secret_is_required");

  const confirmed = String(env.MIGRATION_CONFIRM_COPY || "false").toLowerCase() === "true";
  if ((action === "process" || action === "catchup") && !confirmed) {
    throw new Error("production_copy_requires_MIGRATION_CONFIRM_COPY_true");
  }

  return {
    action,
    runId,
    supabaseUrl,
    serviceKey,
    batchSize: boundedInteger(env.MIGRATION_BATCH_SIZE, "MIGRATION_BATCH_SIZE", 50, 1, 500),
    maxCycles: boundedInteger(env.MIGRATION_MAX_CYCLES, "MIGRATION_MAX_CYCLES", 1, 1, 80),
    workerConcurrency: boundedInteger(env.MIGRATION_WORKER_CONCURRENCY, "MIGRATION_WORKER_CONCURRENCY", 1, 1, WORKERS),
  };
}

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

function databaseError(raw, status, operation) {
  let code = "";
  try {
    const value = JSON.parse(raw);
    code = String(value.code || value.error || "");
  } catch {
    // Never expose raw database responses; they may contain row values.
  }
  code = code.replace(/[\r\n\t]/g, " ").slice(0, 100).replace(/[^a-zA-Z0-9_.-]/g, "_");
  return new Error(operation + "_http_" + status + (code ? "_" + code : ""));
}

async function request(url, init, operation) {
  let lastError;
  for (let attempt = 0; attempt < 4; attempt += 1) {
    try {
      const response = await fetch(url, {
        ...init,
        signal: AbortSignal.timeout(60_000),
        cache: "no-store",
      });
      if (response.ok) return response;
      const raw = await response.text();
      lastError = databaseError(raw, response.status, operation);
      const retryable = [408, 425, 429, 500, 502, 503, 504].includes(response.status);
      if (!retryable || attempt === 3) throw lastError;
    } catch (error) {
      lastError = error instanceof Error ? error : new Error(operation + "_network_error");
      if (attempt === 3 || /_http_(400|401|403|404|409|422)_/.test(lastError.message)) {
        throw lastError;
      }
    }
    await sleep(Math.min(1000 * (2 ** attempt), 8000));
  }
  throw lastError || new Error(operation + "_failed");
}

function coordinatorHeaders(config) {
  return {
    apikey: config.serviceKey,
    Authorization: "Bearer " + config.serviceKey,
    "Content-Type": "application/json",
  };
}

async function dbRows(config, path, operation = "database_read") {
  const response = await request(
    config.supabaseUrl + "/rest/v1/" + path,
    { method: "GET", headers: coordinatorHeaders(config) },
    operation,
  );
  const value = await response.json();
  if (!Array.isArray(value)) throw new Error(operation + "_rows_array_expected");
  return value;
}

async function dbCount(config, path, operation = "database_count") {
  const response = await request(
    config.supabaseUrl + "/rest/v1/" + path,
    {
      method: "GET",
      headers: {
        ...coordinatorHeaders(config),
        Prefer: "count=exact",
        "Range-Unit": "items",
        Range: "0-0",
      },
    },
    operation,
  );
  const range = response.headers.get("content-range") || "";
  const match = range.match(/\/(\d+|\*)$/);
  if (!match || match[1] === "*") throw new Error(operation + "_exact_count_unavailable");
  return Number(match[1]);
}

async function dbRpc(config, name, args) {
  const response = await request(
    config.supabaseUrl + "/rest/v1/rpc/" + encodeURIComponent(name),
    { method: "POST", headers: coordinatorHeaders(config), body: JSON.stringify(args) },
    "rpc_" + name,
  );
  const raw = await response.text();
  if (!raw) return null;
  try {
    return JSON.parse(raw);
  } catch {
    throw new Error("rpc_" + name + "_invalid_json_response");
  }
}

async function getRun(config, runId) {
  const query = "shard_data_migration_runs?run_id=eq." + encodeURIComponent(runId) +
    "&select=run_id,status,source_project_ref,delta_capture_enabled,reconciliation_required,reconciliation_verified_at,last_error,lease_until&limit=1";
  const value = await dbRows(config, query, "read_migration_run");
  if (value.length !== 1) throw new Error("migration_run_not_found");
  return value[0];
}

async function getProgress(config, runId) {
  return dbRows(
    config,
    "shard_data_migration_progress?run_id=eq." + encodeURIComponent(runId) +
      "&select=shard_id,bucket_index,table_name,table_order,last_cursor,rows_exported,batches_completed,is_complete,last_error" +
      "&order=table_order.asc,bucket_index.asc",
    "read_migration_progress",
  );
}

async function getTargets(config) {
  const targets = await dbRows(
    config,
    "shard_data_migration_targets?enabled=eq.true&select=shard_id,project_ref,project_url,bucket_index&order=bucket_index.asc",
    "read_migration_targets",
  );
  if (targets.length !== WORKERS) throw new Error("exactly_four_enabled_worker_targets_required");
  for (const target of targets) {
    const url = new URL(String(target.project_url || ""));
    if (url.protocol !== "https:" || !url.hostname.endsWith(".supabase.co")) {
      throw new Error("invalid_worker_project_url_" + String(target.shard_id));
    }
  }
  return targets;
}

async function getSnapshot(config) {
  const snapshot = await dbRpc(
    config,
    "get_shard_data_migration_status_snapshot",
    { p_run_id: config.runId },
  );
  return buildStatusReport(snapshot);
}

function printReport(value) {
  const output = JSON.stringify(value, null, 2);
  console.log(output);
  if (process.env.GITHUB_STEP_SUMMARY) {
    import("node:fs/promises").then(({ appendFile }) =>
      appendFile(process.env.GITHUB_STEP_SUMMARY, "\n## SCRAPERCREATOR migration runner\n\n" + output + "\n", "utf8"),
    ).catch(() => {});
  }
}

async function getWorkerToken(config, shardId, cache) {
  if (cache.has(shardId)) return cache.get(shardId);
  const token = await dbRpc(config, "get_shard_data_import_token", { p_shard_id: shardId });
  if (typeof token !== "string" || token.length < 32) {
    throw new Error("worker_import_token_unavailable_" + shardId);
  }
  cache.set(shardId, token);
  return token;
}

async function workerPost(config, target, token, body, operation) {
  const base = String(target.project_url).replace(/\/+$/, "");
  const url = new URL(base + "/functions/v1/" + WORKER_FN);
  if (url.protocol !== "https:" || !url.hostname.endsWith(".supabase.co")) {
    throw new Error("worker_endpoint_invalid");
  }
  const serialized = JSON.stringify(body);
  if (Buffer.byteLength(serialized, "utf8") > MAX_BODY_BYTES) {
    throw new Error(operation + "_payload_too_large");
  }
  const response = await request(url.toString(), {
    method: "POST",
    headers: { "Content-Type": "application/json", "x-shard-import-token": token },
    body: serialized,
  }, operation);
  let value;
  try {
    value = await response.json();
  } catch {
    throw new Error(operation + "_invalid_worker_json");
  }
  if (!value || typeof value !== "object") throw new Error(operation + "_invalid_worker_response");
  return value;
}

async function releaseLease(config, runId, leaseToken, error = null) {
  try {
    await dbRpc(config, "release_shard_data_migration_run", {
      p_run_id: runId,
      p_lease_token: leaseToken,
      p_error: error ? String(error).slice(0, 500) : null,
    });
  } catch {
    // The lease expires automatically if release is unavailable.
  }
}

function firstTaskPerWorker(progress) {
  const first = new Map();
  for (const item of progress) {
    const shardId = String(item.shard_id);
    if (!first.has(shardId)) first.set(shardId, item);
  }
  return [...first.values()].slice(0, WORKERS);
}

async function exportBaselineWithinLimit(config, args, requestedLimit) {
  let limit = requestedLimit;
  while (limit >= 1) {
    const exported = await dbRpc(config, "export_shard_data_migration_batch_transport", {
      ...args, p_limit: limit,
    });
    const rows = parseAndVerifySourceExport(exported, args.p_table_name);
    const count = Number(exported.row_count || 0);
    if (!Number.isSafeInteger(count) || count < 0 || count !== rows.length) {
      throw new Error("migration_export_row_count_mismatch");
    }
    const { rows_json_text, ...metadata } = exported;
    const transportRows = JSON.stringify(rows);
    if (Buffer.byteLength(transportRows, "utf8") <= MAX_BODY_BYTES - 16_384) {
      return { ...metadata, rows };
    }
    if (limit === 1) throw new Error("single_source_row_exceeds_worker_import_limit");
    limit = Math.max(1, Math.floor(limit / 2));
  }
  throw new Error("migration_batch_body_limit");
}

async function importBaseline(config, runId, sourceRef, leaseToken, progress, targets, tokens, requestedLimit) {
  const shardId = String(progress.shard_id);
  const tableName = String(progress.table_name);
  if (!ALLOWED_TABLES.has(tableName)) throw new Error("migration_table_not_allowlisted_" + tableName);
  const target = targets.find((item) => item.shard_id === shardId);
  if (!target) throw new Error("migration_target_missing_" + shardId);

  const exported = await exportBaselineWithinLimit(config, {
    p_run_id: runId,
    p_lease_token: leaseToken,
    p_shard_id: shardId,
    p_table_name: tableName,
    p_after_cursor: progress.last_cursor ?? null,
  }, requestedLimit);
  const rowCount = Number(exported.row_count || 0);

  if (rowCount === 0) {
    await dbRpc(config, "advance_shard_data_migration_progress", {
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
    return { shard_id: shardId, table_name: tableName, rows: 0, batches: 0 };
  }

  if (!SHA_RE.test(String(exported.payload_sha256 || ""))) {
    throw new Error("migration_source_digest_invalid_" + shardId + "_" + tableName);
  }
  const payloadDigest = sha256Hex(JSON.stringify(exported.rows));
  const batchId = digestToUuid(sha256Hex([
    runId,
    shardId,
    tableName,
    String(progress.last_cursor ?? "START"),
    payloadDigest,
  ].join(":")));
  const token = await getWorkerToken(config, shardId, tokens);
  const imported = await workerPost(config, target, token, {
    action: "import_batch",
    run_id: runId,
    shard_id: shardId,
    source_project_ref: sourceRef,
    table_name: tableName,
    batch_id: batchId,
    rows: exported.rows,
    row_count: rowCount,
    payload_sha256: payloadDigest,
  }, "worker_baseline_import_" + shardId + "_" + tableName);

  if (imported.applied !== true || imported.payload_sha256 !== payloadDigest) {
    throw new Error("worker_baseline_receipt_invalid_" + shardId + "_" + tableName);
  }
  await dbRpc(config, "advance_shard_data_migration_progress", {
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
  return { shard_id: shardId, table_name: tableName, rows: rowCount, batches: 1 };
}

async function importDelta(config, runId, sourceRef, leaseToken, pending, targets, tokens, requestedLimit) {
  const shardId = String(pending.shard_id);
  const tableName = String(pending.table_name);
  if (!ALLOWED_TABLES.has(tableName)) throw new Error("migration_delta_table_not_allowlisted_" + tableName);
  const target = targets.find((item) => item.shard_id === shardId);
  if (!target) throw new Error("migration_delta_target_missing_" + shardId);

  let limit = Math.min(requestedLimit, 250);
  let body = null;
  while (limit >= 1) {
    const exported = await dbRpc(config, "export_shard_data_migration_delta_batch", {
      p_run_id: runId,
      p_lease_token: leaseToken,
      p_shard_id: shardId,
      p_table_name: tableName,
      p_limit: limit,
    });
    const eventIds = exported?.event_ids;
    const rows = exported?.rows;
    const deleteKeys = exported?.delete_keys;
    const eventCount = Number(exported?.event_count || 0);

    if (!Array.isArray(eventIds) || !Array.isArray(rows) || !Array.isArray(deleteKeys) ||
        !Number.isSafeInteger(eventCount) || eventCount < 0 ||
        rows.length + deleteKeys.length !== eventCount) {
      throw new Error("migration_delta_export_invalid_response");
    }
    if (eventCount === 0) return { shard_id: shardId, table_name: tableName, events: 0, batches: 0 };
    if (!eventIds.length) throw new Error("migration_delta_event_ids_missing");

    const payloadDigest = sha256Hex(JSON.stringify({
      event_ids: eventIds,
      rows,
      delete_keys: deleteKeys,
    }));
    const batchId = digestToUuid(sha256Hex([
      runId, shardId, tableName, eventIds.join(","), payloadDigest,
    ].join(":")));
    const candidate = {
      action: "import_delta_batch",
      run_id: runId,
      shard_id: shardId,
      source_project_ref: sourceRef,
      table_name: tableName,
      batch_id: batchId,
      event_ids: eventIds,
      rows,
      delete_keys: deleteKeys,
      event_count: eventCount,
      payload_sha256: payloadDigest,
    };
    if (eventCount <= 250 &&
        Buffer.byteLength(JSON.stringify(candidate), "utf8") <= MAX_BODY_BYTES - 16_384) {
      body = candidate;
      break;
    }
    if (limit === 1) {
      throw new Error("delta_key_fanout_exceeds_worker_limit_" + shardId + "_" + tableName);
    }
    limit = Math.max(1, Math.floor(limit / 2));
  }
  if (!body) throw new Error("migration_delta_batch_not_constructed");

  const token = await getWorkerToken(config, shardId, tokens);
  const imported = await workerPost(config, target, token, body, "worker_delta_import_" + shardId + "_" + tableName);
  if (imported.applied !== true || imported.payload_sha256 !== body.payload_sha256) {
    throw new Error("worker_delta_receipt_invalid_" + shardId + "_" + tableName);
  }
  await dbRpc(config, "ack_shard_data_migration_delta_batch", {
    p_run_id: runId,
    p_lease_token: leaseToken,
    p_shard_id: shardId,
    p_table_name: tableName,
    p_event_ids: body.event_ids,
    p_batch_id: body.batch_id,
    p_payload_sha256: body.payload_sha256,
    p_row_count: body.event_count,
  });
  return { shard_id: shardId, table_name: tableName, events: body.event_count, batches: 1 };
}

async function runRound(config, runId, sourceRef, leaseToken, targets, tokens, batchSize, workerConcurrency) {
  const progress = await getProgress(config, runId);
  const incomplete = progress.filter((item) => item.is_complete !== true);

  if (incomplete.length) {
    const results = await Promise.allSettled(firstTaskPerWorker(incomplete).slice(0, workerConcurrency).map((item) =>
      importBaseline(config, runId, sourceRef, leaseToken, item, targets, tokens, batchSize),
    ));
    const successes = results.filter((item) => item.status === "fulfilled").map((item) => item.value);
    const errors = results.filter((item) => item.status === "rejected").map((item) => item.reason);
    for (const item of successes) {
      console.log("baseline " + item.shard_id + " " + item.table_name +
        " rows=" + item.rows + " batches=" + item.batches);
    }
    if (errors.length) throw errors[0];
    return { phase: "baseline", batches: successes.reduce((sum, item) => sum + item.batches, 0) };
  }

  const unassigned = await dbRows(
    config,
    "shard_data_migration_deltas?run_id=eq." + encodeURIComponent(runId) +
      "&processed_at=is.null&shard_id=is.null&select=delta_id,table_name,canonical_domain&order=delta_id.asc&limit=1",
    "read_unassigned_delta",
  );
  if (unassigned.length) {
    throw new Error("migration_delta_unassigned_owner_" +
      String(unassigned[0].canonical_domain || "unknown") + "_" + String(unassigned[0].table_name));
  }

  const pending = await dbRows(
    config,
    "shard_data_migration_deltas?run_id=eq." + encodeURIComponent(runId) +
      "&processed_at=is.null&select=delta_id,shard_id,table_name&order=delta_id.asc&limit=1000",
    "read_pending_delta",
  );
  const firstByShard = new Map();
  for (const item of pending) {
    const shardId = String(item.shard_id || "");
    if (shardId && !firstByShard.has(shardId)) firstByShard.set(shardId, item);
  }

  if (firstByShard.size) {
    const results = await Promise.allSettled([...firstByShard.values()].slice(0, workerConcurrency).map((item) =>
      importDelta(config, runId, sourceRef, leaseToken, item, targets, tokens, batchSize),
    ));
    const successes = results.filter((item) => item.status === "fulfilled").map((item) => item.value);
    const errors = results.filter((item) => item.status === "rejected").map((item) => item.reason);
    for (const item of successes) {
      console.log("delta " + item.shard_id + " " + item.table_name +
        " events=" + item.events + " batches=" + item.batches);
    }
    if (errors.length) throw errors[0];
    return { phase: "delta", batches: successes.reduce((sum, item) => sum + item.batches, 0) };
  }

  const run = await getRun(config, runId);
  const manifests = [];
  for (const target of targets) {
    const shardId = String(target.shard_id);
    const token = await getWorkerToken(config, shardId, tokens);
    const manifest = await workerPost(config, target, token, {
      action: "reconcile",
      run_id: runId,
      shard_id: shardId,
      source_project_ref: sourceRef,
    }, "worker_reconcile_" + shardId);
    if (!manifest || !Array.isArray(manifest.receipts)) {
      throw new Error("worker_reconciliation_manifest_invalid_" + shardId);
    }
    manifests.push({
      ...manifest,
      shard_id: shardId,
      project_ref: String(target.project_ref),
      source_project_ref: sourceRef,
    });
  }

  const reconciliation = await dbRpc(config, "confirm_shard_data_migration_reconciliation", {
    p_run_id: runId,
    p_lease_token: leaseToken,
    p_worker_manifests: manifests,
  });
  if (reconciliation?.verified !== true) {
    if (reconciliation?.reason === "migration_delta_events_pending") {
      return { phase: "delta_race", batches: 0 };
    }
    throw new Error("migration_reconciliation_failed_" + String(reconciliation?.reason || "unknown"));
  }

  if (run.status === "completed") {
    const pendingAfterCheck = await dbCount(
      config,
      "shard_data_migration_deltas?run_id=eq." + encodeURIComponent(runId) +
        "&processed_at=is.null&select=delta_id",
      "count_delta_after_reconciliation",
    );
    return pendingAfterCheck > 0
      ? { phase: "delta_race", batches: 0 }
      : { phase: "completed_caught_up", batches: 0 };
  }

  // Reconcile the worker queue counters/sequences and leave it in standby
  // before marking the source run complete. This operation never enables work.
  for (const target of targets) {
    const shardId = String(target.shard_id);
    const token = await getWorkerToken(config, shardId, tokens);
    await workerPost(config, target, token, {
      action: "finalize",
      shard_id: shardId,
    }, "worker_finalize_" + shardId);
  }

  const completed = await dbRpc(config, "complete_shard_data_migration_run", {
    p_run_id: runId,
    p_lease_token: leaseToken,
  });
  return completed === true
    ? { phase: "completed", batches: 0 }
    : { phase: "delta_race", batches: 0 };
}

async function executeMigration(config) {
  const initial = await getRun(config, config.runId);
  if (config.action === "status") {
    printReport(await getSnapshot(config));
    return;
  }
  if (config.action === "process" && initial.status !== "copying") {
    throw new Error("process_requires_copying_run_current_status_" + String(initial.status));
  }
  if (config.action === "catchup" &&
      !(initial.status === "completed" && initial.delta_capture_enabled === true)) {
    throw new Error("catchup_requires_completed_delta_enabled_run_current_status_" + String(initial.status));
  }

  const targets = await getTargets(config);
  const tokens = new Map();
  const maxCycles = config.action === "catchup" ? 1 : config.maxCycles;
  const maxRounds = config.action === "catchup" ? CATCHUP_ROUNDS_PER_LEASE : BASELINE_ROUNDS_PER_LEASE;
  let totalBatches = 0;
  let leaseUnavailable = false;

  for (let cycle = 1; cycle <= maxCycles; cycle += 1) {
    const leaseToken = await dbRpc(config, "claim_shard_data_migration_run", {
      p_run_id: config.runId,
      p_lease_seconds: LEASE_SECONDS,
    });
    if (typeof leaseToken !== "string" || leaseToken.length < 32) {
      leaseUnavailable = true;
      console.log("migration lease unavailable; another owner may hold it or run is not claimable");
      break;
    }

    let releaseNeeded = config.action === "process";
    try {
      const run = await getRun(config, config.runId);
      if (config.action === "process" && run.status !== "copying") {
        throw new Error("run_no_longer_copying");
      }
      if (config.action === "catchup" && run.status !== "completed") {
        throw new Error("catchup_run_no_longer_completed");
      }

      for (let round = 1; round <= maxRounds; round += 1) {
        const result = await runRound(
          config, config.runId, String(run.source_project_ref),
          leaseToken, targets, tokens, config.batchSize, config.workerConcurrency,
        );
        totalBatches += Number(result.batches || 0);

        if (result.phase === "completed" || result.phase === "completed_caught_up") {
          releaseNeeded = false;
          printReport({
            ...(await getSnapshot(config)),
            runner: {
              action: config.action,
              cycles: cycle,
              rounds_in_last_lease: round,
              batch_size: config.batchSize,
              worker_concurrency: config.workerConcurrency,
              batches_applied_this_execution: totalBatches,
              completed: true,
            },
            source_rows_deleted: 0,
            worker_processing_enabled: false,
            distributed_enabled: false,
          });
          return;
        }
      }

      if (releaseNeeded) {
        await releaseLease(config, config.runId, leaseToken);
        releaseNeeded = false;
      } else {
        console.log("catch-up lease remains bounded and expires automatically; wait for expiry before another manual catch-up");
      }
      if (config.action === "catchup") break;
      console.log("released bounded lease cycle " + cycle);
    } catch (error) {
      if (releaseNeeded) {
        await releaseLease(config, config.runId, leaseToken,
          error instanceof Error ? error.message : "migration_runner_failed");
      } else {
        console.error("catch-up lease expires automatically");
      }
      throw error;
    }
  }

  printReport({
    ...(await getSnapshot(config)),
    runner: {
      action: config.action,
      cycles_requested: maxCycles,
      batch_size: config.batchSize,
      worker_concurrency: config.workerConcurrency,
      batches_applied_this_execution: totalBatches,
      lease_unavailable: leaseUnavailable,
      completed: false,
    },
    source_rows_deleted: 0,
    worker_processing_enabled: false,
    distributed_enabled: false,
  });
}

async function main() {
  const config = buildRunConfig();
  printReport({
    run_id: config.runId,
    action: config.action,
    batch_size_requested: config.batchSize,
    worker_concurrency: config.workerConcurrency,
    max_cycles: config.maxCycles,
    source_rows_deleted: 0,
    note: "Manual copy runner; no controller Edge Function calls, no automatic triggers, no source-row deletion.",
  });
  await executeMigration(config);
}

const invokedPath = process.argv[1] ? pathToFileURL(process.argv[1]).href : "";
if (import.meta.url === invokedPath) {
  main().catch((error) => {
    console.error("migration runner failed: " +
      String(error instanceof Error ? error.message : "unknown").slice(0, 700));
    process.exitCode = 1;
  });
}
