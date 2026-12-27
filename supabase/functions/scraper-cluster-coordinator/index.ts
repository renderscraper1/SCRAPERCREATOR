import { isShardHeartbeatFresh, normalizeDomain, normalizeFunctionPath, selectRendezvousShard } from "../_shared/cluster-routing.ts";
import {
  getUnreadyClusterWorkerIds,
  isClusterDomainEnabled,
  isClusterWorkerDispatchReady,
} from "../_shared/cluster-gates.ts";
import { robotsPolicyForUrl } from "../_shared/robots-policy.ts";

type Dict = Record<string, unknown>;
type ShardRow = {
  shard_id: string; project_ref: string; project_url: string; status: string;
  schema_version: number; worker_version: string; capacity_weight: number; token_hash: string; heartbeat_at: string | null;
  capabilities: Dict;
};

const VERSION = "1.0.0";
const PROTOCOL_VERSION = 1;
const MAX_BODY_BYTES = 64_000;
const MAX_EVENT_BYTES = 40_000;
// Coordinator -> shard work commands. Shards claim these from the coordinator outbox.
// The current worker runtime consumes product extraction commands only.
// Catalog/enrichment commands stay out of the live outbox until their own
// worker result and reconciliation contracts are deployed.
const OUTBOUND_EVENT_TYPES = new Set([
  "product.extract",
  "product.enrichment.apply",
]);
// Shard -> coordinator results and learning telemetry. Shards send these to the coordinator inbox.
const INBOUND_EVENT_TYPES = new Set([
  "catalog.discovered",
  "catalog.category_page.completed",
  "product.extraction.completed",
  "product.extraction.failed",
  "product.enrichment.completed",
  "strategy.observed",
  "worker.metrics",
]);
const CORS_HEADERS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "content-type, x-cluster-admin-token, x-shard-id, x-shard-token",
  "Access-Control-Allow-Methods": "GET, POST, OPTIONS",
};

function json(data: unknown, status = 200): Response {
  return new Response(JSON.stringify(data), {
    status, headers: { ...CORS_HEADERS, "Content-Type": "application/json; charset=utf-8" },
  });
}
function env(name: string): string { return (Deno.env.get(name) || "").trim(); }
function serviceKey(): string {
  if (env("SUPABASE_SECRET_KEY")) return env("SUPABASE_SECRET_KEY");
  if (env("SUPABASE_SERVICE_ROLE_KEY")) return env("SUPABASE_SERVICE_ROLE_KEY");
  try {
    const bag = JSON.parse(env("SUPABASE_SECRET_KEYS") || "{}");
    if (bag && typeof bag.default === "string") return bag.default;
  } catch { /* single-key/legacy installations use the fallbacks above */ }
  return "";
}
function constantTimeEqual(left: string, right: string): boolean {
  const a = new TextEncoder().encode(left), b = new TextEncoder().encode(right);
  let difference = a.length ^ b.length;
  for (let i = 0; i < Math.max(a.length, b.length); i++) difference |= (a[i] || 0) ^ (b[i] || 0);
  return difference === 0;
}
function toHex(bytes: Uint8Array): string {
  return Array.from(bytes, (value) => value.toString(16).padStart(2, "0")).join("");
}
async function sha256(value: string): Promise<string> {
  return toHex(new Uint8Array(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(value))));
}
function randomShardToken(): string {
  const bytes = new Uint8Array(32); crypto.getRandomValues(bytes); return "scsh_" + toHex(bytes);
}
function buildRestUrl(path: string): string {
  const base = env("SUPABASE_URL").replace(/\/$/, "");
  if (!base) throw new Error("coordinator_supabase_url_missing");
  return base + "/rest/v1/" + path;
}
async function dbFetch(path: string, options: RequestInit = {}): Promise<Response> {
  const key = serviceKey(); if (!key) throw new Error("coordinator_secret_key_missing");
  const headers = new Headers(options.headers || {});
  headers.set("apikey", key); headers.set("Authorization", "Bearer " + key);
  if (options.body && !headers.has("Content-Type")) headers.set("Content-Type", "application/json");
  return await fetch(buildRestUrl(path), { ...options, headers });
}
async function readRows<T>(path: string): Promise<T[]> {
  const response = await dbFetch(path);
  if (!response.ok) throw new Error("coordinator_read_failed_" + response.status);
  const rows = await response.json(); return Array.isArray(rows) ? rows as T[] : [];
}
async function postRows<T>(path: string, body: unknown, prefer = "return=representation"): Promise<T[]> {
  const response = await dbFetch(path, { method: "POST", headers: { Prefer: prefer }, body: JSON.stringify(body) });
  if (!response.ok) throw new Error("coordinator_write_failed_" + response.status);
  const rows = await response.json().catch(() => []); return Array.isArray(rows) ? rows as T[] : [];
}
async function patchRows<T>(path: string, body: unknown): Promise<T[]> {
  const response = await dbFetch(path, { method: "PATCH", headers: { Prefer: "return=representation" }, body: JSON.stringify(body) });
  if (!response.ok) throw new Error("coordinator_update_failed_" + response.status);
  const rows = await response.json().catch(() => []); return Array.isArray(rows) ? rows as T[] : [];
}
async function dbRpc(name: string, args: unknown): Promise<unknown> {
  const response = await dbFetch("rpc/" + encodeURIComponent(name), {
    method: "POST",
    body: JSON.stringify(args),
  });
  if (!response.ok) throw new Error("coordinator_rpc_failed_" + response.status);
  return await response.json();
}
async function parseBody(req: Request): Promise<Dict> {
  const raw = await req.text();
  if (raw.length > MAX_BODY_BYTES) throw new Error("request_too_large");
  let value: unknown; try { value = JSON.parse(raw); } catch { throw new Error("invalid_json"); }
  if (!value || typeof value !== "object" || Array.isArray(value)) throw new Error("json_object_required");
  return value as Dict;
}
function requireAdmin(req: Request): void {
  const expected = env("SCRAPER_CLUSTER_ADMIN_TOKEN");
  const supplied = req.headers.get("x-cluster-admin-token") || "";
  if (!expected || !constantTimeEqual(expected, supplied)) throw new Error("admin_unauthorized");
}
async function getConfig(): Promise<Dict> {
  const rows = await readRows<Dict>("scraper_cluster_config?singleton=eq.true&select=distributed_enabled,canary_enabled,canary_domains,protocol_version,schema_version,max_shards&limit=1");
  if (!rows.length) throw new Error("cluster_config_missing_apply_migration_first");
  return rows[0];
}
async function authenticateShard(req: Request): Promise<ShardRow> {
  const shardId = (req.headers.get("x-shard-id") || "").trim();
  const token = req.headers.get("x-shard-token") || "";
  if (!/^[a-z][a-z0-9_-]{1,47}$/.test(shardId) || !token) throw new Error("shard_unauthorized");
  const rows = await readRows<ShardRow>(
    "scraper_cluster_shards?shard_id=eq." + encodeURIComponent(shardId) +
    "&select=shard_id,project_ref,project_url,status,schema_version,worker_version,capacity_weight,token_hash,heartbeat_at,capabilities&limit=1",
  );
  if (!rows.length) throw new Error("shard_unauthorized");
  const shard = rows[0];
  if (!constantTimeEqual(shard.token_hash, await sha256(token)) || shard.status === "disabled") {
    throw new Error("shard_unauthorized");
  }
  return shard;
}
function uuid(value: unknown): string | null {
  const normalized = String(value || "").trim().toLowerCase();
  return /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/.test(normalized) ? normalized : null;
}
function safeHealth(value: unknown): Dict {
  if (!value || typeof value !== "object" || Array.isArray(value)) return {};
  const source = value as Dict, result: Dict = {};
  for (const key of ["queue_pending","queue_processing","queue_failed","database_size_bytes","db_io_status","extractor_version","discovery_version"]) {
    const item = source[key];
    if (typeof item === "number" && Number.isFinite(item) && item >= 0) result[key] = item;
    else if (typeof item === "string" && item.length <= 80) result[key] = item;
  }
  return result;
}
function shardOperational(shard: ShardRow): Response | null {
  if (shard.status !== "healthy") return json({ error: "shard_not_healthy" }, 403);
  if (!isShardHeartbeatFresh(shard.heartbeat_at)) return json({ error: "shard_heartbeat_stale" }, 503);
  return null;
}
async function healthResponse(): Promise<Response> {
  const config = await getConfig();
  const healthy = await readRows<{ shard_id: string; capabilities: Dict }>(
    "scraper_cluster_shards?status=eq.healthy&schema_version=eq." + encodeURIComponent(String(config.schema_version)) +
    "&heartbeat_at=gt." + encodeURIComponent(new Date(Date.now() - 120_000).toISOString()) + "&select=shard_id,capabilities",
  );
  const autonomous = healthy.filter((shard) => shard.capabilities?.autonomous_processing === true);
  const canaryReady = healthy.filter((shard) => shard.capabilities?.runtime_ready === true);
  return json({
    service: "scraper-cluster-coordinator", version: VERSION, protocol_version: PROTOCOL_VERSION,
    schema_version: config.schema_version,
    distributed_enabled: config.distributed_enabled === true,
    canary_enabled: config.canary_enabled === true,
    canary_domain_count: Array.isArray(config.canary_domains) ? config.canary_domains.length : 0,
    healthy_shards: healthy.length,
    canary_ready_shards: canaryReady.length,
    autonomous_shards: autonomous.length,
    max_shards: config.max_shards,
  });
}
async function registerShard(req: Request, body: Dict): Promise<Response> {
  requireAdmin(req);
  const shardId = String(body.shard_id || "").trim().toLowerCase();
  const projectRef = String(body.project_ref || "").trim().toLowerCase();
  const projectUrl = String(body.project_url || "").trim().replace(/\/$/, "");
  const region = String(body.region || "").trim();
  const workerVersion = String(body.worker_version || "").trim();
  const schemaVersion = Number(body.schema_version || 0);
  const capacityWeight = Number(body.capacity_weight ?? 1);
  if (!/^[a-z][a-z0-9_-]{1,47}$/.test(shardId)) return json({ error: "invalid_shard_id" }, 400);
  if (!/^[a-z0-9]{20}$/.test(projectRef)) return json({ error: "invalid_project_ref" }, 400);
  if (projectUrl !== "https://" + projectRef + ".supabase.co") return json({ error: "project_url_must_match_project_ref" }, 400);
  if (!region || region.length > 64) return json({ error: "invalid_region" }, 400);
  if (!Number.isInteger(schemaVersion) || schemaVersion < 1) return json({ error: "invalid_schema_version" }, 400);
  if (!Number.isFinite(capacityWeight) || capacityWeight <= 0 || capacityWeight > 1000) return json({ error: "invalid_capacity_weight" }, 400);
  const config = await getConfig();
  const existing = await readRows<ShardRow>(
    "scraper_cluster_shards?shard_id=eq." + encodeURIComponent(shardId) + "&select=shard_id,project_ref&limit=1",
  );
  if (!existing.length) {
    const count = await readRows<{ shard_id: string }>("scraper_cluster_shards?select=shard_id");
    if (count.length >= Number(config.max_shards)) return json({ error: "cluster_shard_capacity_reached" }, 409);
  } else if (existing[0].project_ref !== projectRef) {
    return json({ error: "shard_id_already_bound_to_another_project" }, 409);
  }
  const token = randomShardToken();
  const saved = await postRows<ShardRow>("scraper_cluster_shards?on_conflict=shard_id", {
    shard_id: shardId, project_ref: projectRef, project_url: projectUrl, region,
    status: "provisioning", schema_version: schemaVersion, worker_version: workerVersion,
    capacity_weight: capacityWeight, token_hash: await sha256(token),
    capabilities: body.capabilities && typeof body.capabilities === "object" && !Array.isArray(body.capabilities) ? body.capabilities : {},
    last_health: {}, heartbeat_at: null, last_error: null, registered_at: new Date().toISOString(),
    disabled_at: null, updated_at: new Date().toISOString(),
  }, "resolution=merge-duplicates,return=representation");
  if (!saved.length) return json({ error: "shard_registration_not_confirmed" }, 502);
  return json({
    registered: true, shard_id: shardId, status: "provisioning", schema_version: schemaVersion,
    token_secret_name: "SCRAPER_CLUSTER_SHARD_TOKEN", shard_token: token, token_returned_once: true,
    note: "Store this token only as an Edge Function secret on the shard project. The coordinator stores only its SHA-256 hash.",
  }, existing.length ? 200 : 201);
}
async function heartbeat(req: Request, body: Dict): Promise<Response> {
  const shard = await authenticateShard(req), config = await getConfig();
  const schemaVersion = Number(body.schema_version || 0), workerVersion = String(body.worker_version || "").trim();
  const healthy = Number.isInteger(schemaVersion) && schemaVersion === Number(config.schema_version) && workerVersion.length > 0;
  const status = healthy ? "healthy" : "degraded";
  const updated = await patchRows<ShardRow>("scraper_cluster_shards?shard_id=eq." + encodeURIComponent(shard.shard_id), {
    status, schema_version: schemaVersion, worker_version: workerVersion.slice(0, 80),
    capabilities: body.capabilities && typeof body.capabilities === "object" && !Array.isArray(body.capabilities) ? body.capabilities : {},
    last_health: safeHealth(body.health), heartbeat_at: new Date().toISOString(),
    last_error: healthy ? null : "schema_or_worker_version_mismatch", updated_at: new Date().toISOString(),
  });
  if (!updated.length) return json({ error: "heartbeat_update_not_confirmed" }, 502);
  return json({
    shard_id: shard.shard_id, status, expected_schema_version: Number(config.schema_version),
    received_schema_version: schemaVersion, distributed_enabled: config.distributed_enabled === true,
    routing_eligible: healthy && config.distributed_enabled === true,
  }, healthy ? 200 : 409);
}
async function resolveRoute(req: Request, body: Dict): Promise<Response> {
  requireAdmin(req);
  const config = await getConfig();
  let domain: string;
  try { domain = normalizeDomain(String(body.domain || "")); } catch (error) {
    return json({ error: error instanceof Error ? error.message : "invalid_domain" }, 400);
  }
  if (!isClusterDomainEnabled(config, domain)) {
    return json({ error: "distributed_mode_disabled_for_domain", domain }, 409);
  }
  const routePath = "scraper_cluster_domain_routes?domain=eq." + encodeURIComponent(domain) +
    "&select=domain,shard_id,route_epoch,status,routing_algorithm&limit=1";
  const current = await readRows<Dict>(routePath);
  if (current.length) {
    const route = current[0];
    const owners = await readRows<{
      shard_id: string; status: string; schema_version: number;
      heartbeat_at: string | null; capabilities: Dict;
    }>(
      "scraper_cluster_shards?shard_id=eq." + encodeURIComponent(String(route.shard_id)) +
      "&select=shard_id,status,schema_version,heartbeat_at,capabilities&limit=1",
    );
    if (!owners.length ||
        !isClusterWorkerDispatchReady(config, owners[0], Number(config.schema_version)) ||
        route.status !== "active") {
      return json({ error: "domain_owner_unavailable", domain, owner_shard_id: route.shard_id,
        route_epoch: route.route_epoch, automatic_reassignment: false }, 503);
    }
    return json({ domain, ...route, existing_assignment: true });
  }
  const candidates = await readRows<{
    shard_id: string; status: string; schema_version: number; capacity_weight: number;
    heartbeat_at: string | null; capabilities: Dict;
  }>(
    "scraper_cluster_shards?status=eq.healthy&schema_version=eq." + encodeURIComponent(String(config.schema_version)) +
    "&heartbeat_at=gt." + encodeURIComponent(new Date(Date.now() - 120_000).toISOString()) +
    "&select=shard_id,status,schema_version,capacity_weight,heartbeat_at,capabilities",
  );
  const dispatchReadyCandidates = candidates.filter((candidate) =>
    isClusterWorkerDispatchReady(config, candidate, Number(config.schema_version))
  );
  const selected = await selectRendezvousShard(domain, dispatchReadyCandidates, Number(config.schema_version));
  if (!selected) return json({ error: "no_healthy_schema_compatible_shards" }, 503);
  const inserted = await postRows<Dict>("scraper_cluster_domain_routes?on_conflict=domain", {
    domain, shard_id: selected.shard_id, route_epoch: 1, routing_algorithm: "weighted_rendezvous_v1",
    assignment_reason: "first_assignment", status: "active",
  }, "resolution=ignore-duplicates,return=representation");
  const assigned = await readRows<Dict>(routePath);
  if (!assigned.length) return json({ error: "route_persistence_failed" }, 502);
  return json({ domain, ...assigned[0], existing_assignment: inserted.length === 0,
    selected_shard_id: assigned[0].shard_id, routing_algorithm: "weighted_rendezvous_v1" });
}
async function enqueueOutbox(req: Request, body: Dict): Promise<Response> {
  requireAdmin(req);
  const config = await getConfig();
  const idempotencyKey = String(body.idempotency_key || "").trim(), eventType = String(body.event_type || "").trim();
  let domain: string;
  try { domain = normalizeDomain(String(body.domain || "")); } catch (error) {
    return json({ error: error instanceof Error ? error.message : "invalid_domain" }, 400);
  }
  if (!isClusterDomainEnabled(config, domain)) {
    return json({ error: "distributed_mode_disabled_for_domain", domain }, 409);
  }
  if (!idempotencyKey || idempotencyKey.length > 240) return json({ error: "invalid_idempotency_key" }, 400);
  if (!OUTBOUND_EVENT_TYPES.has(eventType)) return json({ error: "unsupported_outbound_event_type" }, 400);
  const payload = body.payload && typeof body.payload === "object" && !Array.isArray(body.payload) ? body.payload : {};
  if (JSON.stringify(payload).length > MAX_EVENT_BYTES) return json({ error: "event_payload_too_large" }, 413);
  const routes = await readRows<{ shard_id: string; status: string }>(
    "scraper_cluster_domain_routes?domain=eq." + encodeURIComponent(domain) + "&select=shard_id,status&limit=1",
  );
  if (!routes.length || routes[0].status !== "active") return json({ error: "active_domain_route_required" }, 409);
  const owners = await readRows<{
    shard_id: string; status: string; schema_version: number;
    heartbeat_at: string | null; capabilities: Dict;
  }>(
    "scraper_cluster_shards?shard_id=eq." + encodeURIComponent(routes[0].shard_id) +
    "&select=shard_id,status,schema_version,heartbeat_at,capabilities&limit=1",
  );
  if (!owners.length ||
      !isClusterWorkerDispatchReady(config, owners[0], Number(config.schema_version))) {
    return json({ error: "domain_owner_not_ready_for_dispatch" }, 503);
  }
  const inserted = await postRows<Dict>("scraper_cluster_outbox?on_conflict=idempotency_key", {
    idempotency_key: idempotencyKey, target_shard_id: routes[0].shard_id, event_type: eventType, domain, payload,
  }, "resolution=ignore-duplicates,return=representation");
  if (inserted.length) return json({ queued: true, duplicate: false, event: inserted[0] }, 201);
  const existing = await readRows<Dict>(
    "scraper_cluster_outbox?idempotency_key=eq." + encodeURIComponent(idempotencyKey) +
    "&select=event_id,idempotency_key,target_shard_id,event_type,domain,status&limit=1",
  );
  if (!existing.length || existing[0].domain !== domain || existing[0].event_type !== eventType ||
      existing[0].target_shard_id !== routes[0].shard_id) return json({ error: "idempotency_key_conflict" }, 409);
  return json({ queued: true, duplicate: true, event: existing[0] });
}
async function reserveOriginBudget(shard: ShardRow, body: Dict): Promise<Response> {
  const operationalError = shardOperational(shard);
  if (operationalError) return operationalError;

  let domain: string;
  try {
    domain = normalizeDomain(String(body.domain || ""));
  } catch (error) {
    return json({ error: error instanceof Error ? error.message : "invalid_domain" }, 400);
  }

  const config = await getConfig();
  if (!isClusterDomainEnabled(config, domain)) {
    return json({ error: "distributed_mode_disabled_for_domain", domain }, 409);
  }

  const routes = await readRows<{ shard_id: string; status: string }>(
    "scraper_cluster_domain_routes?domain=eq." + encodeURIComponent(domain) +
      "&select=shard_id,status&limit=1",
  );
  if (!routes.length || routes[0].status !== "active" || routes[0].shard_id !== shard.shard_id) {
    return json({ error: "shard_does_not_own_domain", domain }, 409);
  }

  const intervalMs = Number(body.min_interval_ms);
  if (!Number.isInteger(intervalMs) || intervalMs < 1_000 || intervalMs > 86_400_000) {
    return json({ error: "min_interval_ms_out_of_range" }, 400);
  }
  const policyMetadata = body.policy_metadata && typeof body.policy_metadata === "object" &&
      !Array.isArray(body.policy_metadata)
    ? body.policy_metadata
    : {};
  if (JSON.stringify(policyMetadata).length > 4_096) {
    return json({ error: "policy_metadata_too_large" }, 413);
  }

  const result = await dbRpc("reserve_scraper_cluster_origin_request", {
    p_domain: domain,
    p_min_interval_ms: intervalMs,
    p_policy_metadata: policyMetadata,
    p_shard_id: shard.shard_id,
  }) as Dict;
  if (!result || typeof result !== "object" || typeof result.granted !== "boolean") {
    return json({ error: "origin_budget_reservation_invalid_response" }, 502);
  }
  return json(result);
}
async function deferProductTask(shard: ShardRow, body: Dict): Promise<Response> {
  const operationalError = shardOperational(shard);
  if (operationalError) return operationalError;

  const taskId = uuid(body.task_id);
  const rawUrl = String(body.url || "");
  const retryAfterSeconds = Number(body.retry_after_seconds);
  if (!taskId || !rawUrl || rawUrl.length > 2048) {
    return json({ error: "product_task_defer_identity_invalid" }, 400);
  }
  if (!Number.isInteger(retryAfterSeconds) || retryAfterSeconds < 1 || retryAfterSeconds > 86_400) {
    return json({ error: "product_task_defer_delay_out_of_range" }, 400);
  }

  let parsed: URL;
  try { parsed = new URL(rawUrl); } catch { return json({ error: "product_task_defer_url_invalid" }, 400); }
  let domain: string;
  try { domain = normalizeDomain(parsed.hostname); } catch {
    return json({ error: "product_task_defer_domain_invalid" }, 400);
  }
  const config = await getConfig();
  if (!isClusterDomainEnabled(config, domain)) {
    return json({ error: "distributed_mode_disabled_for_domain", domain }, 409);
  }

  const routes = await readRows<{ shard_id: string; status: string }>(
    "scraper_cluster_domain_routes?domain=eq." + encodeURIComponent(domain) +
      "&select=shard_id,status&limit=1",
  );
  if (!routes.length || routes[0].status !== "active" || routes[0].shard_id !== shard.shard_id) {
    return json({ error: "shard_does_not_own_domain" }, 409);
  }

  const result = await dbRpc("defer_scraper_cluster_product_task", {
    p_task_id: taskId,
    p_domain: domain,
    p_url: rawUrl,
    p_shard_id: shard.shard_id,
    p_retry_after_seconds: retryAfterSeconds,
  }) as Dict;
  if (!result || result.deferred !== true) {
    return json({ error: "product_task_defer_not_confirmed" }, 502);
  }
  return json(result);
}
async function claimOutbox(shard: ShardRow, body: Dict): Promise<Response> {
  const operationalError = shardOperational(shard); if (operationalError) return operationalError;
  const config = await getConfig();
  if (config.distributed_enabled !== true && config.canary_enabled !== true) {
    return json({ error: "distributed_mode_disabled" }, 409);
  }
  if (!isClusterWorkerDispatchReady(config, shard, Number(config.schema_version))) {
    return json({
      error: config.distributed_enabled === true
        ? "shard_runtime_not_autonomous"
        : "shard_runtime_not_ready_for_canary",
    }, 503);
  }
  const limit = Math.max(1, Math.min(50, Math.trunc(Number(body.limit || 10))));
  const leaseSeconds = Math.max(15, Math.min(900, Math.trunc(Number(body.lease_seconds || 90))));
  const response = await dbFetch("rpc/claim_scraper_cluster_outbox", {
    method: "POST", body: JSON.stringify({ p_target_shard_id: shard.shard_id, p_limit: limit, p_lease_seconds: leaseSeconds }),
  });
  if (!response.ok) return json({ error: "outbox_claim_failed", upstream_status: response.status }, 502);
  const events = await response.json().catch(() => []);
  return json({ shard_id: shard.shard_id, events: Array.isArray(events) ? events : [] });
}
function eventFilter(shard: ShardRow, eventId: string, leaseToken: string): string {
  return "event_id=eq." + encodeURIComponent(eventId) + "&target_shard_id=eq." + encodeURIComponent(shard.shard_id) +
    "&status=eq.leased&lease_token=eq." + encodeURIComponent(leaseToken);
}
async function ackOutbox(shard: ShardRow, body: Dict): Promise<Response> {
  const operationalError = shardOperational(shard); if (operationalError) return operationalError;
  const eventId = uuid(body.event_id), leaseToken = uuid(body.lease_token);
  if (!eventId || !leaseToken) return json({ error: "event_id_and_lease_token_uuid_required" }, 400);
  const rows = await patchRows<Dict>("scraper_cluster_outbox?" + eventFilter(shard, eventId, leaseToken), {
    status: "delivered", delivered_at: new Date().toISOString(), lease_token: null, lease_until: null,
    updated_at: new Date().toISOString(), last_error: null,
  });
  if (!rows.length) return json({ error: "stale_or_invalid_outbox_lease" }, 409);
  return json({ acknowledged: true, event_id: eventId });
}
async function nackOutbox(shard: ShardRow, body: Dict): Promise<Response> {
  const operationalError = shardOperational(shard); if (operationalError) return operationalError;
  const eventId = uuid(body.event_id), leaseToken = uuid(body.lease_token);
  if (!eventId || !leaseToken) return json({ error: "event_id_and_lease_token_uuid_required" }, 400);
  const filter = eventFilter(shard, eventId, leaseToken);
  const current = await readRows<{ attempt_count: number; max_attempts: number }>(
    "scraper_cluster_outbox?" + filter + "&select=attempt_count,max_attempts&limit=1",
  );
  if (!current.length) return json({ error: "stale_or_invalid_outbox_lease" }, 409);
  const attempts = Number(current[0].attempt_count), maxAttempts = Number(current[0].max_attempts);
  const delay = Math.max(5, Math.min(86_400, Math.trunc(Number(body.retry_after_seconds || 60))));
  const status = attempts >= maxAttempts ? "dead" : "pending";
  const rows = await patchRows<Dict>("scraper_cluster_outbox?" + filter, {
    status, available_at: new Date(Date.now() + delay * 1000).toISOString(),
    lease_token: null, lease_until: null, last_error: String(body.error || "shard_delivery_failed").slice(0, 500),
    updated_at: new Date().toISOString(),
  });
  if (!rows.length) return json({ error: "outbox_lease_changed_during_nack" }, 409);
  return json({ released: true, terminal: status === "dead", event_id: eventId, status });
}
async function receiveInbox(shard: ShardRow, body: Dict): Promise<Response> {
  const operationalError = shardOperational(shard); if (operationalError) return operationalError;
  const config = await getConfig();
  const eventId = uuid(body.event_id), eventType = String(body.event_type || "").trim();
  if (!eventId) return json({ error: "event_id_uuid_required" }, 400);
  if (!INBOUND_EVENT_TYPES.has(eventType)) return json({ error: "unsupported_inbound_event_type" }, 400);
  let domain: string;
  try { domain = normalizeDomain(String(body.domain || "")); } catch (error) {
    return json({ error: error instanceof Error ? error.message : "invalid_domain" }, 400);
  }
  const payload = body.payload && typeof body.payload === "object" && !Array.isArray(body.payload) ? body.payload : {};
  if (JSON.stringify(payload).length > MAX_EVENT_BYTES) return json({ error: "event_payload_too_large" }, 413);
  const routes = await readRows<{ shard_id: string; status: string }>(
    "scraper_cluster_domain_routes?domain=eq." + encodeURIComponent(domain) + "&select=shard_id,status&limit=1",
  );
  if (!isClusterDomainEnabled(config, domain) ||
      !routes.length || routes[0].shard_id !== shard.shard_id || routes[0].status !== "active") {
    return json({ error: "shard_does_not_own_domain" }, 409);
  }
  // Route every inbound result through the materializer's acceptance RPC.
  // This computes the stable idempotency key and payload digest atomically,
  // and rejects conflicting retries before they enter the durable inbox.
  const accepted = await dbRpc("accept_scraper_cluster_inbox_event", {
    p_event_id: eventId,
    p_source_shard_id: shard.shard_id,
    p_event_type: eventType,
    p_domain: domain,
    p_payload: payload,
  }) as Dict;
  if (accepted.accepted !== true) {
    if (accepted.status === "idempotency_conflict") {
      return json({
        error: "inbox_idempotency_conflict",
        event_id: accepted.event_id || eventId,
      }, 409);
    }
    return json({ error: "inbox_acceptance_failed" }, 502);
  }
  const duplicate = accepted.status === "duplicate";
  return json({
    accepted: true,
    duplicate,
    event_id: accepted.event_id || eventId,
    idempotency_key: accepted.idempotency_key,
  }, duplicate ? 200 : 202);
}
async function acceptEnrichmentRequest(shard: ShardRow, body: Dict): Promise<Response> {
  const operationalError = shardOperational(shard);
  if (operationalError) return operationalError;
  const config = await getConfig();
  const payload = body.payload && typeof body.payload === "object" && !Array.isArray(body.payload)
    ? body.payload as Dict : {};
  let domain: string;
  try { domain = normalizeDomain(String(payload.domain || "")); } catch (error) {
    return json({ error: error instanceof Error ? error.message : "invalid_domain" }, 400);
  }
  if (!isClusterDomainEnabled(config, domain)) {
    return json({ error: "distributed_mode_disabled_for_domain", domain }, 409);
  }
  const routes = await readRows<{ shard_id: string; status: string }>(
    "scraper_cluster_domain_routes?domain=eq." + encodeURIComponent(domain) +
    "&select=shard_id,status&limit=1",
  );
  if (!routes.length || routes[0].status !== "active" || routes[0].shard_id !== shard.shard_id) {
    return json({ error: "shard_does_not_own_enrichment_domain", domain }, 409);
  }

  // Legacy worker excerpts have no persisted ai_input_allowed provenance.
  // Re-check the live origin policy centrally; unknown/temporary robots failures
  // fail closed so stored text is never sent to Gemini without permission.
  let aiInputAllowed = false;
  try {
    const pageUrl = new URL(String(payload.url || ""));
    if (!["http:", "https:"].includes(pageUrl.protocol) ||
        normalizeDomain(pageUrl.hostname) !== domain) {
      return json({ error: "enrichment_page_url_domain_mismatch" }, 400);
    }
    const robots = await robotsPolicyForUrl(pageUrl, "UniversalProductExtractor");
    aiInputAllowed = robots.allowed &&
      !robots.contentSignals.some((signal) => signal.trim().toLowerCase() === "ai-input=no");
  } catch (error) {
    const reason = error instanceof Error ? error.message.slice(0, 120) : "robots_policy_unavailable";
    return json({ error: "enrichment_ai_input_policy_unavailable", reason, retryable: true }, 503);
  }

  const accepted = await dbRpc("accept_scraper_cluster_enrichment_handoff", {
    p_source_shard_id: shard.shard_id,
    p_payload: { ...payload, ai_input_allowed: aiInputAllowed },
  }) as Dict;
  if (accepted?.accepted !== true) {
    return json({ error: "enrichment_handoff_not_accepted", details: accepted || {} }, 409);
  }
  return json(accepted, accepted.duplicate === true ? 200 : 202);
}

async function acknowledgeEnrichmentHandoff(shard: ShardRow, body: Dict): Promise<Response> {
  const operationalError = shardOperational(shard);
  if (operationalError) return operationalError;
  const queueId = uuid(body.source_queue_id);
  const resultSha = String(body.result_sha256 || "").toLowerCase();
  if (!queueId || !/^[0-9a-f]{64}$/.test(resultSha)) {
    return json({ error: "enrichment_handoff_ack_identity_invalid" }, 400);
  }
  const result = await dbRpc("ack_scraper_cluster_enrichment_handoff", {
    p_source_shard_id: shard.shard_id,
    p_source_queue_id: queueId,
    p_result_sha256: resultSha,
  }) as Dict;
  if (result?.acknowledged !== true) {
    return json({ error: "enrichment_handoff_ack_not_confirmed", details: result || {} }, 409);
  }
  return json(result);
}

async function setDistributedMode(req: Request, body: Dict): Promise<Response> {
  requireAdmin(req);
  if (typeof body.distributed_enabled !== "boolean") return json({ error: "distributed_enabled_boolean_required" }, 400);
  const config = await getConfig();
  if (body.distributed_enabled) {
    const registered = await readRows<{
      shard_id: string;
      status: string;
      schema_version: number;
      heartbeat_at: string | null;
      capabilities: Dict;
    }>(
      "scraper_cluster_shards?status=not.eq.disabled&select=shard_id,status,schema_version,heartbeat_at,capabilities",
    );
    if (!registered.length) {
      return json({ error: "registered_worker_shard_required" }, 409);
    }
    const notReady = getUnreadyClusterWorkerIds(registered, Number(config.schema_version));
    if (notReady.length) {
      return json({
        error: "all_registered_workers_must_be_autonomous_before_global_activation",
        required_capability: "autonomous_processing",
        not_ready_shard_ids: notReady,
        required_schema_version: config.schema_version,
      }, 409);
    }
  }
  const updated = await patchRows<Dict>("scraper_cluster_config?singleton=eq.true", {
    distributed_enabled: body.distributed_enabled, updated_at: new Date().toISOString(),
  });
  if (!updated.length) return json({ error: "cluster_config_update_failed" }, 502);
  return json({ distributed_enabled: body.distributed_enabled, schema_version: config.schema_version });
}

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS_HEADERS });
  const path = normalizeFunctionPath(new URL(req.url).pathname, "scraper-cluster-coordinator");
  if (req.method === "GET" && (path === "/" || path === "/health")) {
    try { return await healthResponse(); } catch (error) {
      return json({ error: error instanceof Error ? error.message : "health_check_failed" }, 503);
    }
  }
  if (req.method !== "POST") return json({ error: "method_not_allowed" }, 405);
  try {
    const body = await parseBody(req);
    if (path === "/v1/admin/shards/register") return await registerShard(req, body);
    if (path === "/v1/admin/mode") return await setDistributedMode(req, body);
    if (path === "/v1/routes/resolve") return await resolveRoute(req, body);
    if (path === "/v1/outbox/enqueue") return await enqueueOutbox(req, body);
    const shard = await authenticateShard(req);
    if (path === "/v1/product/defer") return await deferProductTask(shard, body);
    if (path === "/v1/origin-budget/reserve") return await reserveOriginBudget(shard, body);
    if (path === "/v1/heartbeat") return await heartbeat(req, body);
    if (path === "/v1/outbox/claim") return await claimOutbox(shard, body);
    if (path === "/v1/outbox/ack") return await ackOutbox(shard, body);
    if (path === "/v1/outbox/nack") return await nackOutbox(shard, body);
    if (path === "/v1/inbox/receive") return await receiveInbox(shard, body);
    if (path === "/v1/enrichment/request") return await acceptEnrichmentRequest(shard, body);
    if (path === "/v1/enrichment/ack") return await acknowledgeEnrichmentHandoff(shard, body);
    return json({ error: "not_found" }, 404);
  } catch (error) {
    const message = error instanceof Error ? error.message : "unexpected_error";
    const status = message.includes("unauthorized") ? 401
      : message === "request_too_large" ? 413
      : message === "invalid_json" || message === "json_object_required" ? 400
      : 502;
    return json({ error: message }, status);
  }
});
