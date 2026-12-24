import { isShardHeartbeatFresh } from "./cluster-routing.ts";

export type ClusterWorkerReadiness = {
  shard_id: string;
  status: string;
  schema_version: number;
  heartbeat_at: string | null;
  capabilities?: { autonomous_processing?: unknown; runtime_ready?: unknown } | null;
};

export function getUnreadyClusterWorkerIds(
  shards: ClusterWorkerReadiness[],
  expectedSchemaVersion: number,
  nowMs = Date.now(),
): string[] {
  return shards.filter((shard) =>
    shard.status !== "healthy" ||
    Number(shard.schema_version) !== expectedSchemaVersion ||
    !isShardHeartbeatFresh(shard.heartbeat_at, nowMs) ||
    shard.capabilities?.autonomous_processing !== true
  ).map((shard) => shard.shard_id);
}

export type ClusterDispatchConfig = {
  distributed_enabled?: unknown;
  canary_enabled?: unknown;
  canary_domains?: unknown;
};

export function isClusterDomainEnabled(config: ClusterDispatchConfig, domainInput: string): boolean {
  if (config.distributed_enabled === true) return true;
  if (config.canary_enabled !== true || !Array.isArray(config.canary_domains)) return false;
  const normalize = (value: string): string => {
    const raw = String(value || "").trim();
    if (!raw) throw new Error("domain_required");
    const parsed = raw.includes("://") ? new URL(raw) : new URL("https://" + raw);
    if (parsed.protocol !== "http:" && parsed.protocol !== "https:") {
      throw new Error("invalid_domain_protocol");
    }
    const hostname = parsed.hostname.toLowerCase().replace(/\.$/, "").replace(/^www\./, "");
    if (!/^(?=.{1,253}$)(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z](?:[a-z0-9-]{0,61}[a-z0-9])?$/.test(hostname)) {
      throw new Error("invalid_domain");
    }
    return hostname;
  };
  let target: string;
  try { target = normalize(domainInput); } catch { return false; }
  return config.canary_domains.some((value) => {
    try { return normalize(String(value)) === target; }
    catch { return false; }
  });
}


/**
 * Canary routing is allowed once the worker runtime is configured and its
 * scheduled consumer loop is active. Global distribution remains stricter:
 * every shard must have demonstrated a recent successful runtime tick.
 */
export function isClusterWorkerDispatchReady(
  config: ClusterDispatchConfig,
  shard: ClusterWorkerReadiness,
  expectedSchemaVersion: number,
  nowMs = Date.now(),
): boolean {
  if (
    shard.status !== "healthy" ||
    Number(shard.schema_version) !== expectedSchemaVersion ||
    !isShardHeartbeatFresh(shard.heartbeat_at, nowMs)
  ) return false;

  if (config.distributed_enabled === true) {
    return shard.capabilities?.autonomous_processing === true;
  }
  return config.canary_enabled === true &&
    shard.capabilities?.runtime_ready === true;
}
