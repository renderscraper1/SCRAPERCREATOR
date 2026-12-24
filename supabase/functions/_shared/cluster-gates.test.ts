import { getUnreadyClusterWorkerIds, isClusterDomainEnabled } from "./cluster-gates.ts";

function assert(condition: boolean, message: string): void {
  if (!condition) throw new Error(message);
}

Deno.test("global distributed mode enables valid domains", () => {
  assert(
    isClusterDomainEnabled({ distributed_enabled: true }, "unseen.example"),
    "global mode should enable any valid domain",
  );
});

Deno.test("canary mode normalizes and restricts its allowlist", () => {
  const config = {
    distributed_enabled: false,
    canary_enabled: true,
    canary_domains: ["www.Store.Example.", "second.example"],
  };
  assert(
    isClusterDomainEnabled(config, "https://store.example/products/a"),
    "www/case/path aliases should map to the allowlisted domain",
  );
  assert(isClusterDomainEnabled(config, "second.example"), "second canary domain should be enabled");
  assert(!isClusterDomainEnabled(config, "third.example"), "unlisted domain must be rejected");
});

Deno.test("canary mode fails closed for malformed domains and disabled mode", () => {
  assert(
    !isClusterDomainEnabled({ distributed_enabled: false, canary_enabled: false, canary_domains: ["store.example"] }, "store.example"),
    "disabled canary should reject",
  );
  assert(
    !isClusterDomainEnabled({ distributed_enabled: false, canary_enabled: true, canary_domains: ["store.example"] }, "javascript://store.example"),
    "non-http protocols should be rejected",
  );
  assert(
    !isClusterDomainEnabled({ distributed_enabled: false, canary_enabled: true, canary_domains: ["store.example"] }, "not a domain"),
    "malformed domains should be rejected",
  );
  assert(
    !isClusterDomainEnabled({ distributed_enabled: false, canary_enabled: true, canary_domains: ["bad domain", null] }, "store.example"),
    "malformed allowlist entries should not enable any domain",
  );
});


Deno.test("global activation requires every registered shard to be healthy, fresh, schema-compatible and autonomous", () => {
  const now = Date.parse("2026-12-24T15:00:00.000Z");
  const workers = ["worker_8991","worker_9991","worker_7991","worker_6991"].map((shard_id) => ({
    shard_id,
    status: "healthy",
    schema_version: 1,
    heartbeat_at: "2026-12-24T14:59:30.000Z",
    capabilities: { autonomous_processing: true },
  }));
  if (getUnreadyClusterWorkerIds(workers, 1, now).length !== 0) {
    throw new Error("four ready workers should pass the global activation gate");
  }
  workers[1].capabilities.autonomous_processing = false;
  const blocked = getUnreadyClusterWorkerIds(workers, 1, now);
  if (blocked.length !== 1 || blocked[0] !== "worker_9991") {
    throw new Error("one non-autonomous worker must block global activation");
  }
});

Deno.test("global activation fails closed for stale, unhealthy and schema-incompatible shards", () => {
  const now = Date.parse("2026-12-24T15:00:00.000Z");
  const workers = [
    { shard_id: "stale", status: "healthy", schema_version: 1, heartbeat_at: "2026-12-24T14:57:00.000Z", capabilities: { autonomous_processing: true } },
    { shard_id: "degraded", status: "degraded", schema_version: 1, heartbeat_at: "2026-12-24T14:59:30.000Z", capabilities: { autonomous_processing: true } },
    { shard_id: "old-schema", status: "healthy", schema_version: 0, heartbeat_at: "2026-12-24T14:59:30.000Z", capabilities: { autonomous_processing: true } },
    { shard_id: "no-heartbeat", status: "healthy", schema_version: 1, heartbeat_at: null, capabilities: { autonomous_processing: true } },
  ];
  const blocked = getUnreadyClusterWorkerIds(workers, 1, now);
  if (blocked.sort().join(",") !== "degraded,no-heartbeat,old-schema,stale") {
    throw new Error("stale, unhealthy, incompatible or unobserved workers must block global activation");
  }
});
