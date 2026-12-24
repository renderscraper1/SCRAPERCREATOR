export type ClusterShardCandidate = {
  shard_id: string;
  status: string;
  schema_version: number;
  capacity_weight: number;
};

export type ClusterShardRoute = ClusterShardCandidate & {
  score: number;
};

export function normalizeDomain(input: string): string {
  const raw = String(input || "").trim();
  if (!raw) throw new Error("domain_required");

  let hostname = raw;
  if (raw.includes("://")) {
    let parsed: URL;
    try {
      parsed = new URL(raw);
    } catch {
      throw new Error("invalid_domain");
    }
    if (parsed.protocol !== "http:" && parsed.protocol !== "https:") {
      throw new Error("invalid_domain_protocol");
    }
    hostname = parsed.hostname;
  } else {
    hostname = raw.split(/[/?#]/, 1)[0].replace(/:\d+$/, "");
  }

  hostname = hostname.toLowerCase().replace(/\.$/, "").replace(/^www\./, "");
  if (
    hostname.length > 253 ||
    !hostname.includes(".") ||
    !/^(?=.{1,253}$)(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z](?:[a-z0-9-]{0,61}[a-z0-9])?$/.test(hostname)
  ) {
    throw new Error("invalid_domain");
  }
  return hostname;
}

function hex(bytes: Uint8Array): string {
  return Array.from(bytes, (value) => value.toString(16).padStart(2, "0")).join("");
}

async function rendezvousScore(domain: string, shardId: string, weight: number): Promise<number> {
  const input = new TextEncoder().encode(domain + "\n" + shardId);
  const digest = await crypto.subtle.digest("SHA-256", input);
  const first52Bits = Number.parseInt(hex(new Uint8Array(digest)).slice(0, 13), 16);
  const uniform = (first52Bits + 1) / (0x10000000000000 + 1);
  return -Math.log(uniform) / weight;
}

/**
 * Deterministic weighted rendezvous hashing.
 *
 * Existing domain assignments remain sticky in the coordinator's route table.
 * This helper is used only when creating a first assignment or an explicit
 * rebalance. Adding a shard therefore does not silently move every domain.
 */
export async function selectRendezvousShard(
  domainInput: string,
  candidates: ClusterShardCandidate[],
  expectedSchemaVersion: number,
): Promise<ClusterShardRoute | null> {
  const domain = normalizeDomain(domainInput);
  const eligible = candidates.filter((candidate) =>
    candidate.status === "healthy" &&
    Number(candidate.schema_version) === expectedSchemaVersion &&
    Number.isFinite(Number(candidate.capacity_weight)) &&
    Number(candidate.capacity_weight) > 0 &&
    /^[a-z][a-z0-9_-]{1,47}$/.test(candidate.shard_id)
  );
  if (!eligible.length) return null;

  const ranked = await Promise.all(eligible.map(async (candidate) => ({
    ...candidate,
    score: await rendezvousScore(domain, candidate.shard_id, Number(candidate.capacity_weight)),
  })));
  ranked.sort((a, b) => a.score - b.score || a.shard_id.localeCompare(b.shard_id));
  return ranked[0];
}

export function isShardHeartbeatFresh(
  heartbeatAt: string | null | undefined,
  nowMs = Date.now(),
  maxAgeMs = 120_000,
): boolean {
  const timestamp = Date.parse(String(heartbeatAt || ""));
  if (!Number.isFinite(timestamp)) return false;
  const ageMs = nowMs - timestamp;
  return ageMs >= -30_000 && ageMs <= maxAgeMs;
}

/**
 * Supabase Edge Function gateways may expose the function slug as part of
 * Request.url.pathname. Normalize both gateway-prefixed and already-stripped
 * paths so internal route matching behaves consistently in production/tests.
 */
export function normalizeFunctionPath(pathname: string, functionSlug: string): string {
  let path = String(pathname || "");
  while (path.length > 1 && path.endsWith("/")) path = path.slice(0, -1);
  if (!path) path = "/";

  let slug = String(functionSlug || "").trim();
  while (slug.startsWith("/")) slug = slug.slice(1);
  while (slug.endsWith("/")) slug = slug.slice(0, -1);
  if (!slug) return path;

  const prefixes = [
    "/functions/v1/" + slug,
    "/" + slug,
  ];
  for (const prefix of prefixes) {
    if (path === prefix) return "/";
    if (path.startsWith(prefix + "/")) {
      path = path.slice(prefix.length) || "/";
      break;
    }
  }
  return path;
}
