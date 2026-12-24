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
