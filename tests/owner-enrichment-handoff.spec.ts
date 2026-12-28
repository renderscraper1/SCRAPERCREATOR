import { test, expect } from "@playwright/test";
import { readFile } from "node:fs/promises";
import { resolve } from "node:path";

test("worker enrichment handoff is opt-in and uses the coordinator without local provider credentials", async () => {
  const source = await readFile(
    resolve(process.cwd(), "supabase/functions/universal-product-extractor/index.ts"),
    "utf8",
  );
  const workerMigration = await readFile(
    resolve(process.cwd(), "supabase/migration-templates/worker_enrichment_handoff.sql"),
    "utf8",
  );
  const start = source.indexOf("async function submitWorkerEnrichmentHandoffs(");
  const end = source.indexOf("async function consumeCoordinatorProductCommands(", start);
  expect(start).toBeGreaterThanOrEqual(0);
  expect(end).toBeGreaterThan(start);
  const handoff = source.slice(start, end);
  const configStart = source.indexOf("async function loadWorkerEnrichmentHandoffConfig(");
  const configEnd = source.indexOf("async function submitWorkerEnrichmentHandoffs(", configStart);
  expect(configStart).toBeGreaterThanOrEqual(0);
  expect(configEnd).toBeGreaterThan(configStart);
  expect(source.slice(configStart, configEnd)).toContain('rpc/get_scraper_cluster_enrichment_handoff_config');
  expect(handoff).toContain('rpc/claim_product_enrichment_jobs');
  expect(handoff).toContain('/v1/enrichment/request');
  expect(handoff).toContain('status: "handoff_pending"');
  expect(handoff).not.toContain("geminiFallback");
  expect(workerMigration).toContain("enrichment_handoff_enabled boolean NOT NULL DEFAULT false");
  expect(workerMigration).toContain("GRANT EXECUTE ON FUNCTION public.apply_scraper_cluster_enrichment_result(jsonb) TO service_role");
});

test("worker applies enrichment results to only empty source fields before acknowledging the coordinator", async () => {
  const source = await readFile(
    resolve(process.cwd(), "supabase/functions/universal-product-extractor/index.ts"),
    "utf8",
  );
  const consumerStart = source.indexOf("async function consumeCoordinatorProductCommands(");
  const consumerEnd = source.indexOf("async function recordWorkerExtractionResult(", consumerStart);
  expect(consumerStart).toBeGreaterThanOrEqual(0);
  expect(consumerEnd).toBeGreaterThan(consumerStart);
  const consumer = source.slice(consumerStart, consumerEnd);
  const applyAt = consumer.indexOf('rpc/apply_scraper_cluster_enrichment_result');
  const handoffAckAt = consumer.indexOf('/v1/enrichment/ack');
  const outboxAckAt = consumer.indexOf('coordinatorBase + "/outbox/ack"', handoffAckAt);
  expect(consumer).toContain('event.event_type === "product.enrichment.apply"');
  expect(applyAt).toBeGreaterThanOrEqual(0);
  expect(handoffAckAt).toBeGreaterThan(applyAt);
  expect(outboxAckAt).toBeGreaterThan(handoffAckAt);

  const workerMigration = await readFile(
    resolve(process.cwd(), "supabase/migration-templates/worker_enrichment_handoff.sql"),
    "utf8",
  );
  expect(workerMigration).toContain("WHERE source_queue_id=v_source_queue_id AND idempotency_key=v_key");
  expect(workerMigration).toContain("AND nullif(btrim(v_brand),'') IS NULL");
  expect(workerMigration).toContain("evidence=coalesce(evidence,'{}'::jsonb)||v_evidence_patch");
  expect(workerMigration).toContain("central_enrichment_result_replay_conflict");
});

test("coordinator handoff authenticates domain ownership and publishes a digest-bound result", async () => {
  const source = await readFile(
    resolve(process.cwd(), "supabase/functions/scraper-cluster-coordinator/index.ts"),
    "utf8",
  );
  const centralMigration = await readFile(
    resolve(process.cwd(), "supabase/migration-templates/coordinator_enrichment_handoff.sql"),
    "utf8",
  );
  const requestStart = source.indexOf("async function acceptEnrichmentRequest(");
  const requestEnd = source.indexOf("async function acknowledgeEnrichmentHandoff(", requestStart);
  expect(requestStart).toBeGreaterThanOrEqual(0);
  expect(requestEnd).toBeGreaterThan(requestStart);
  const request = source.slice(requestStart, requestEnd);
  expect(request).toContain("shardOperational(shard)");
  expect(request).toContain("isClusterDomainEnabled(config, domain)");
  expect(request).toContain("routes[0].shard_id !== shard.shard_id");
  expect(request).toContain("accept_scraper_cluster_enrichment_handoff");
  expect(request).toContain("robotsPolicyForUrl(pageUrl");
  expect(request).toContain("hasExplicitAiInputPermission(robots.contentSignals)");
  expect(request).not.toContain('signal.trim().toLowerCase() === "ai-input=no"');
  expect(request).toContain("enrichment_ai_input_policy_unavailable");
  expect(centralMigration).toContain("ai_input_allowed boolean NOT NULL DEFAULT false");
  expect(centralMigration).toContain("UPDATE public.product_enrichment_queue q");
  expect(centralMigration).toContain("p.evidence->'_content_policy'->>'ai_input_allowed'");
  expect(centralMigration).toContain("'ai_input_allowed',v_handoff.ai_input_allowed");

  expect(centralMigration).toContain("UNIQUE(source_shard_id,source_queue_id)");
  expect(centralMigration).toContain("request_sha256");
  expect(centralMigration).toContain("product-enrichment-result:");
  expect(centralMigration).toContain("result_sha256");
  expect(centralMigration).toContain("product.enrichment.apply");
  expect(centralMigration).toContain("publish_scraper_cluster_enrichment_handoff_results");
  expect(centralMigration).toContain("status='result_queued'");
});

test("direct extraction requires explicit live Content-Signal permission before Gemini", async () => {
  const source = await readFile(
    resolve(process.cwd(), "supabase/functions/universal-product-extractor/index.ts"),
    "utf8",
  );
  const start = source.indexOf("async function extractOne(");
  const end = source.indexOf("async function enqueueProductEnrichment(", start);
  expect(start).toBeGreaterThanOrEqual(0);
  expect(end).toBeGreaterThan(start);
  const extractOne = source.slice(start, end);

  expect(extractOne).toContain(
    "const aiInputAllowed = fetched.policy.allowed && hasExplicitAiInputPermission(contentSignals)",
  );
  expect(extractOne).toContain(
    'const aiTrainAllowed = contentSignals.some((signal) => signal === "ai-train=yes")',
  );
  expect(extractOne).toContain("const ai = useAi && needsAi && aiInputAllowed");
  expect(extractOne).not.toContain('!contentSignals.some((signal) => signal === "ai-input=no")');
});

test("coordinator enrichment never invokes Gemini for legacy excerpts without AI-input permission", async () => {
  const source = await readFile(
    resolve(process.cwd(), "supabase/functions/universal-product-extractor/index.ts"),
    "utf8",
  );
  const start = source.indexOf("async function processEnrichmentQueue(");
  const end = source.indexOf("type WorkerResultOutboxConfig", start);
  expect(start).toBeGreaterThanOrEqual(0);
  expect(end).toBeGreaterThan(start);
  const processQueue = source.slice(start, end);
  expect(processQueue).toContain("robots_content_signal_ai_input_denied");
  expect(processQueue).toContain("page_excerpt:!aiInputAllowed&&effectiveMissing.length?String(job.page_excerpt||\"\"):\"\"");

  expect(processQueue).toContain("let aiInputAllowed = false");
  expect(processQueue).toContain("await robotsPolicyForUrl(enrichmentUrl, ROBOTS_USER_AGENT)");
  expect(processQueue).toContain("hasExplicitAiInputPermission(livePolicy.contentSignals)");
  expect(processQueue).toContain("if (job.ai_input_allowed !== aiInputAllowed)");
  expect(processQueue).toContain("ai_input_allowed:aiInputAllowed");
  expect(processQueue).toContain("enrichment_ai_policy_persist_failed");
  expect(processQueue).not.toContain("let aiInputAllowed = job.ai_input_allowed === true");
  expect(processQueue).not.toContain("if (aiInputAllowed) {");
  const materializerMigration = await readFile(
    resolve(process.cwd(), "supabase/migration-templates/distributed_enrichment_ai_policy.sql"),
    "utf8",
  );
  expect(materializerMigration).toMatch(
    /v_ai_input_allowed\s*:=\s*coalesce\(\s*\(v_extraction->'evidence'->'_content_policy'->>'ai_input_allowed'\)\s*=\s*'true'\s*,\s*false\s*\)\s*;/,
  );
  const generatedMaterializerMigration = await readFile(
    resolve(process.cwd(), "supabase/migrations/20261227103000_distributed_enrichment_ai_policy.sql"),
    "utf8",
  );
  expect(generatedMaterializerMigration).toBe(materializerMigration);
  expect(materializerMigration).toContain("ai_input_allowed=EXCLUDED.ai_input_allowed");
});


