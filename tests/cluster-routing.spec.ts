import { expect, test } from "@playwright/test";
import { isShardHeartbeatFresh, normalizeDomain, selectRendezvousShard, type ClusterShardCandidate } from "../supabase/functions/_shared/cluster-routing.ts";

const threeShards: ClusterShardCandidate[] = [
  { shard_id: "worker_a", status: "healthy", schema_version: 1, capacity_weight: 1 },
  { shard_id: "worker_b", status: "healthy", schema_version: 1, capacity_weight: 1 },
  { shard_id: "worker_c", status: "healthy", schema_version: 1, capacity_weight: 1 },
];

test("normalizes URLs, www aliases, case and trailing dots to one domain key", () => {
  expect(normalizeDomain("HTTPS://WWW.Example.COM.ar/catalog/page-2")).toBe("example.com.ar");
  expect(normalizeDomain("Example.COM.ar.")).toBe("example.com.ar");
  expect(normalizeDomain("example.com.ar:8443/products")).toBe("example.com.ar");
});

test("rejects malformed domains and non-http URL schemes", () => {
  expect(() => normalizeDomain("")).toThrow("domain_required");
  expect(() => normalizeDomain("javascript://example.com")).toThrow("invalid_domain_protocol");
  expect(() => normalizeDomain("not a domain")).toThrow("invalid_domain");
});

test("selects the same eligible shard regardless of candidate ordering", async () => {
  const first = await selectRendezvousShard("www.store.example", threeShards, 1);
  const second = await selectRendezvousShard("store.example", [...threeShards].reverse(), 1);
  expect(first?.shard_id).toBeTruthy();
  expect(second?.shard_id).toBe(first?.shard_id);
});

test("does not route to unhealthy or schema-incompatible shards", async () => {
  const candidates: ClusterShardCandidate[] = [
    { shard_id: "worker_bad", status: "degraded", schema_version: 1, capacity_weight: 100 },
    { shard_id: "worker_old", status: "healthy", schema_version: 0, capacity_weight: 100 },
    { shard_id: "worker_ok", status: "healthy", schema_version: 1, capacity_weight: 1 },
  ];
  const chosen = await selectRendezvousShard("store.example", candidates, 1);
  expect(chosen?.shard_id).toBe("worker_ok");
  expect(await selectRendezvousShard("store.example", candidates.slice(0, 2), 1)).toBeNull();
});

test("adding one shard remaps only a minority of previously assigned domains", async () => {
  const fourShards = [
    ...threeShards,
    { shard_id: "worker_d", status: "healthy", schema_version: 1, capacity_weight: 1 },
  ];
  let moved = 0;
  const sampleSize = 120;
  for (let i = 0; i < sampleSize; i++) {
    const domain = "shop-" + i + ".example";
    const before = await selectRendezvousShard(domain, threeShards, 1);
    const after = await selectRendezvousShard(domain, fourShards, 1);
    if (before?.shard_id !== after?.shard_id) moved++;
  }
  expect(moved).toBeGreaterThan(0);
  expect(moved / sampleSize).toBeLessThan(0.5);
});

test("shard heartbeat freshness fails closed for missing, stale and future timestamps", () => {
  const now = Date.parse("2026-12-23T04:00:00.000Z");
  expect(isShardHeartbeatFresh("2026-12-23T03:59:30.000Z", now)).toBe(true);
  expect(isShardHeartbeatFresh("2026-12-23T03:57:00.000Z", now)).toBe(false);
  expect(isShardHeartbeatFresh(null, now)).toBe(false);
  expect(isShardHeartbeatFresh("2026-12-23T04:02:00.000Z", now)).toBe(false);
});
