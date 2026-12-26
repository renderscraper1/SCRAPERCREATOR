import { test, expect } from "@playwright/test";
import { readFile } from "node:fs/promises";
import { resolve } from "node:path";

test("reference shadow collection is a separate, worker-only and on-demand service", async () => {
  const source = await readFile(
    resolve(process.cwd(), "supabase/functions/ean-reference-shadow-collector/index.ts"),
    "utf8",
  );

  expect(source).toContain('actions: ["prepare", "collect", "status"]');
  expect(source).toContain("isAuthorizedWorker(req)");
  expect(source).toContain("verify_extractor_worker_token");
  expect(source).toContain("robotsAllowed(current, ROBOTS_USER_AGENT)");
  expect(source).toContain("cross_domain_redirect");
  expect(source).toContain("forceStrategyShadow: true");
  expect(source).toContain("record_ean_reference_shadow_result");
  expect(source).toContain("claim_ean_reference_shadow_jobs");
  expect(source).toContain("p_batch_size: batchSize");
  expect(source).toContain("const existingStatus = await campaignStatus()");
  expect(source).toContain('selection: "existing_campaign"');
  expect(source).toContain("await new Promise((resolve) => setTimeout(resolve, 1_500))");
  expect(source).toContain("max_batch_size: 5");
  expect(source).toContain("successful_domain_cooldown_seconds: 300");
  expect(source).toContain("gemini_used: false");
  expect(source).toContain("product_extractions_written: false");
  expect(source).toContain("normal_queues_touched: false");
  expect(source).toContain("html_retained: false");

  expect(source).not.toContain("geminiFallback(");
  expect(source).not.toContain("saveExtraction(");
  expect(source).not.toContain('dbFetch("product_extractions');
  expect(source).not.toContain('dbFetch("product_extraction_queue');
  expect(source).not.toContain('dbFetch("product_enrichment_queue');
});

test("the regular extractor remains 25-percent sampled unless the isolated benchmark explicitly opts in", async () => {
  const source = await readFile(
    resolve(process.cwd(), "supabase/functions/universal-product-extractor/extraction-core.ts"),
    "utf8",
  );
  expect(source).toContain("options: { forceStrategyShadow?: boolean } = {}");
  expect(source).toContain("export function isStrategyShadowSample(url: string): boolean");
  expect(source).toContain("isStrategyShadowSample(baseUrl.toString())");
  expect(source).toContain("options.forceStrategyShadow === true ||");
  expect(source).toContain('options.forceStrategyShadow === true ? 1 : 0.25');
  expect(source).toContain('"deterministic_25_percent"');
  expect(source).toContain('"html_attribute_identifier"');
  expect(source).toContain('"visible_labelled_sku_gtin"');
  expect(source).toContain('addTrialCandidate("ean","html_attribute_identifier"');
  expect(source).toContain('addTrialCandidate("ean","visible_labelled_sku_gtin"');
  expect(source).toContain('const shadowIdentifierAttributes=[...html.matchAll(');
  expect(source).toContain('const shadowAttributeIdentifierMatch=/\\b(isbn');
  expect(source).not.toContain('const shadowAttributeIdentifierMatch=/\\\\b(isbn');
  expect(source).toContain('const shadowVisibleSkuOrBarcode=/(?:^|\\s)');
  expect(source).toContain('"visible_labelled_gtin_field"');
  expect(source).toContain('"visible_variant_labelled_gtin"');
  expect(source).toContain('function findProductLabelledGtinCandidates(text: string)');
  expect(source).toContain('function findSelectedProductVariantLabel(html: string)');
  expect(source).toContain('addTrialCandidate("ean","visible_labelled_gtin_field"');
  expect(source).toContain('addTrialCandidate("ean","visible_variant_labelled_gtin"');
  expect(source).toContain('variant_label:cleanText(variantLabel).slice(0,48)');
  expect(source).toContain('selected_variant_label:cleanText(selectedVariantLabel).slice(0,48)');
});
