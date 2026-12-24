import { test, expect } from "@playwright/test";
import { readFile } from "node:fs/promises";
import { resolve } from "node:path";

test("autonomous worker runtime publishes its durable result outbox before recording runtime success", async () => {
  const source = await readFile(
    resolve(process.cwd(), "supabase/functions/universal-product-extractor/index.ts"),
    "utf8",
  );
  const start = source.indexOf('if (action === "process_cluster_worker") {');
  const end = source.indexOf('if (action === "consume_cluster_commands")', start);

  expect(start).toBeGreaterThanOrEqual(0);
  expect(end).toBeGreaterThan(start);

  const runtimeAction = source.slice(start, end);
  const processAt = runtimeAction.indexOf("await processQueue(");
  const publishAt = runtimeAction.indexOf("await publishWorkerResultOutbox(");
  const successAt = runtimeAction.indexOf('dbFetch("rpc/record_scraper_cluster_worker_runtime_success"');

  expect(processAt).toBeGreaterThanOrEqual(0);
  expect(publishAt).toBeGreaterThan(processAt);
  expect(successAt).toBeGreaterThan(publishAt);
  expect(runtimeAction).toContain("const published =");
  expect(runtimeAction).toContain("consumed, processed, published");
});


test("worker coordinator transport uses bounded DNS deadlines and idempotent result retry", async () => {
  const source = await readFile(
    resolve(process.cwd(), "supabase/functions/universal-product-extractor/index.ts"),
    "utf8",
  );

  const retryStart = source.indexOf("async function fetchCoordinatorWithRetry(");
  const retryEnd = source.indexOf("async function consumeCoordinatorProductCommands(", retryStart);
  expect(retryStart).toBeGreaterThanOrEqual(0);
  expect(retryEnd).toBeGreaterThan(retryStart);
  const retryHelper = source.slice(retryStart, retryEnd);
  expect(retryHelper).toContain("AbortSignal.timeout");
  expect(retryHelper).toContain("maxAttempts");
  expect(retryHelper).toContain("new Set([408, 425, 429, 500, 502, 503, 504])");

  const claimStart = source.indexOf("async function consumeCoordinatorProductCommands(");
  const claimEnd = source.indexOf("async function recordWorkerExtractionResult(", claimStart);
  const consumer = source.slice(claimStart, claimEnd);
  expect(consumer).toContain("AbortSignal.timeout(30_000)");
  expect(consumer).toContain("AbortSignal.timeout(20_000)");

  const publisherStart = source.indexOf("async function publishWorkerResultOutbox(");
  const publisherEnd = source.indexOf("async function processQueue(", publisherStart);
  const publisher = source.slice(publisherStart, publisherEnd);
  expect(publisher).toContain("fetchCoordinatorWithRetry(endpoint");
  expect(publisher).toContain("}, 30_000, 2)");
});
