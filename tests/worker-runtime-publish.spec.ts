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
  expect(runtimeAction).toContain("consumed, processed, enrichment_handoff, enrichment_results, published");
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


test("distributed product commands preserve category context and pass coordinator identity to extraction", async () => {
  const source = await readFile(
    resolve(process.cwd(), "supabase/functions/universal-product-extractor/index.ts"),
    "utf8",
  );
  const consumerStart = source.indexOf("async function consumeCoordinatorProductCommands(");
  const consumerEnd = source.indexOf("async function recordWorkerExtractionResult(", consumerStart);
  expect(consumerStart).toBeGreaterThanOrEqual(0);
  expect(consumerEnd).toBeGreaterThan(consumerStart);
  const consumer = source.slice(consumerStart, consumerEnd);

  expect(consumer).toContain("normalizeClusterCategoryContext(payload.category_context, expectedDomain)");
  expect(consumer).toContain("normalizeClusterDiscoverySource(payload.discovered_from, expectedDomain)");
  expect(consumer).toContain("discovered_from: discoveredFrom");
  expect(consumer).toContain("cluster_category_context: categoryContext");
  expect(consumer).toContain("cluster_category_context&limit=1");
  expect(consumer).toContain("sameClusterCategoryContext(rows[0].cluster_category_context, categoryContext, expectedDomain)");
  expect(consumer).not.toContain("category_id: categoryContext.category_id");

  const processStart = source.indexOf("async function processQueue(");
  const processEnd = source.indexOf("async function ", processStart + 20);
  const processQueue = source.slice(processStart, processEnd);
  expect(processQueue).toContain("job.cluster_category_context");
  expect(processQueue).toContain("distributedCatalogContext || localCatalogContext");
  expect(processQueue).toContain("extractOne(String(job.url), false, true, catalogContext, outboxConfig)");
});

test("distributed partial results forward bounded evidence to the coordinator enrichment queue", async () => {
  const source = await readFile(
    resolve(process.cwd(), "supabase/functions/universal-product-extractor/index.ts"),
    "utf8",
  );

  const builderStart = source.indexOf("function buildWorkerExtractionResultPayload(");
  const builderEnd = source.indexOf("function buildWorkerExtractionFailurePayload(", builderStart);
  expect(builderStart).toBeGreaterThanOrEqual(0);
  expect(builderEnd).toBeGreaterThan(builderStart);
  const builder = source.slice(builderStart, builderEnd);
  expect(builder).toContain("data.missing_fields");
  expect(builder).toContain("allowedMissingFields");
  expect(builder).toContain("data.enrichment_excerpt");
  expect(builder).toContain(".slice(0, MAX_AI_CHARS)");
  expect(builder).toContain("missing_fields: missingFields");
  expect(builder).toContain("page_excerpt: pageExcerpt");
  expect(builder).toContain("...(enrichment ? { enrichment } : {})");

  const processStart = source.indexOf("async function processQueue(");
  const processEnd = source.indexOf("\nDeno.serve(", processStart);
  expect(processStart).toBeGreaterThanOrEqual(0);
  expect(processEnd).toBeGreaterThan(processStart);
  const processQueue = source.slice(processStart, processEnd);
  expect(processQueue).toContain("if (missingFields.length && !outboxConfig)");
  expect(processQueue).toContain("enrichment_handoff_in_payload");
  expect(processQueue).toContain("buildWorkerExtractionResultPayload(job, data)");
});

test("Gemini skips EAN requests when the page excerpt has no valid GTIN evidence", async () => {
  const source = await readFile(
    resolve(process.cwd(), "supabase/functions/universal-product-extractor/index.ts"),
    "utf8",
  );
  const core = await readFile(
    resolve(process.cwd(), "supabase/functions/universal-product-extractor/extraction-core.ts"),
    "utf8",
  );

  expect(source).toContain("planGeminiEnrichmentFields(fields, pageExcerpt)");
  expect(source).toContain("skipped_fields: skippedFields");
  expect(source).toContain("ai_skipped_fields");
  expect(core).toContain("export function planGeminiEnrichmentFields(");
});

test("UTC Visit-time windows defer extraction before fetching product-page content", async () => {
  const source = await readFile(
    resolve(process.cwd(), "supabase/functions/universal-product-extractor/index.ts"),
    "utf8",
  );
  const scheduler = await readFile(
    resolve(process.cwd(), "supabase/functions/_shared/visit-time-policy.ts"),
    "utf8",
  );
  const fetchStart = source.indexOf("async function fetchHtml(");
  const fetchEnd = source.indexOf("async function ", fetchStart + 20);
  expect(fetchStart).toBeGreaterThanOrEqual(0);
  const fetchHtml = source.slice(fetchStart, fetchEnd > fetchStart ? fetchEnd : undefined);
  const visitGate = fetchHtml.indexOf("robotsPolicy.visitTimes.length > 0");
  const pageFetch = fetchHtml.indexOf("const controller = new AbortController()");
  expect(visitGate).toBeGreaterThanOrEqual(0);
  expect(pageFetch).toBeGreaterThan(visitGate);
  expect(fetchHtml).toContain("visitTimeRetryAfterSeconds(robotsPolicy.visitTimes)");
  expect(fetchHtml).toContain('throw new Error("origin_rate_limited_retry_after_" + retryAfterSeconds)');
  expect(fetchHtml).toContain('throw new Error("robots_visit_time_invalid")');
  expect(scheduler).toContain("now.getUTCFullYear()");
  expect(scheduler).toContain("now.getUTCMonth()");
  expect(scheduler).toContain("now.getUTCDate()");
});
