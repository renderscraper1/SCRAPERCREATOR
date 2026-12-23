import { expect, test } from "@playwright/test";
import {
  aggregateStrategyLearningOutcomes,
  evaluateStrategyLearningBenchmark,
  evaluateStrategyLearningHoldout,
  splitStrategyLearningRecords,
  type StrategyLearningRecord,
} from "../supabase/functions/_shared/strategy-learning.ts";
import { buildStrategyLearningReport } from "../supabase/functions/_shared/strategy-learning-report.ts";

function makeRecord(
  index: number,
  domain = "shop-a.example",
  options: {
    platform?: string;
    structuredValid?: boolean;
    structuredCorroborated?: boolean;
    updatedAt?: string;
    url?: string;
    legacyValid?: boolean;
  } = {},
): StrategyLearningRecord {
  const structuredValid = options.structuredValid ?? true;
  const structuredCorroborated = options.structuredCorroborated ?? true;
  const legacyValid = options.legacyValid ?? true;
  const brand = structuredValid ? "Marca Ejemplo" : "Navegación";
  return {
    id: domain + "-" + index,
    url: options.url ?? "https://" + domain + "/producto/" + index,
    domain,
    platform: options.platform ?? "shopify",
    updated_at: options.updatedAt ?? "2026-12-22T05:00:00.000Z",
    evidence: {
      _strategy_shadow: {
        version: 1,
        sampled: true,
        sample_rate: 0.25,
        selection_changed: false,
      },
      _strategy_trials: {
        version: 1,
        mode: "shadow",
        selection_changed: false,
        trials: [
          {
            field: "brand",
            strategy_id: "brand:json_ld_or_embedded_product",
            strategy_kind: "structured",
            attempted: true,
            candidate_found: true,
            candidate_count: 1,
            valid_candidate_count: structuredValid ? 1 : 0,
            selected: false,
            candidate_values: [{
              value: brand,
              valid: structuredValid,
              selected: false,
              corroborated: structuredCorroborated,
              reason: structuredValid ? null : "placeholder_or_retailer_brand",
            }],
          },
          {
            field: "brand",
            strategy_id: "brand:visible_labelled_brand",
            strategy_kind: "visible",
            attempted: true,
            candidate_found: true,
            candidate_count: 1,
            valid_candidate_count: legacyValid ? 1 : 0,
            selected: true,
            candidate_values: [{
              value: "Marca Ejemplo",
              valid: legacyValid,
              selected: true,
              corroborated: true,
              reason: legacyValid ? null : "invalid_legacy_baseline",
            }],
          },
        ],
      },
    },
  };
}

function makeVisibleGtinRecord(
  index: number,
  options: {
    domain?: string;
    candidateValid?: boolean;
    corroborated?: boolean;
    legacyValid?: boolean;
    updatedAt?: string;
  } = {},
): StrategyLearningRecord {
  const domain = options.domain ?? "shop-a.example";
  const candidateValid = options.candidateValid ?? true;
  const corroborated = options.corroborated ?? true;
  const legacyValid = options.legacyValid ?? false;
  const visibleGtin = "7791293051017";
  return {
    id: domain + "-visible-gtin-" + index,
    url: "https://" + domain + "/producto/visible-gtin-" + index,
    domain,
    platform: "vtex",
    updated_at: options.updatedAt ?? "2026-12-23T03:00:00.000Z",
    evidence: {
      _strategy_shadow: {
        version: 1,
        mode: "shadow",
        sampled: true,
        sample_rate: 0.25,
        selection_changed: false,
      },
      _strategy_trials: {
        version: 1,
        mode: "shadow",
        selection_changed: false,
        trials: [
          {
            field: "ean",
            strategy_id: "ean:visible_product_gtin_near_heading",
            strategy_kind: "visible_dom",
            attempted: true,
            candidate_found: true,
            candidate_count: 1,
            valid_candidate_count: candidateValid ? 1 : 0,
            selected: false,
            candidate_values: [{
              value: visibleGtin,
              valid: candidateValid,
              selected: false,
              corroborated,
              reason: candidateValid ? null : "invalid_gtin",
            }],
          },
          {
            field: "ean",
            strategy_id: "ean:json_ld_or_embedded_product",
            strategy_kind: "structured_product_data",
            attempted: true,
            candidate_found: corroborated,
            candidate_count: corroborated ? 1 : 0,
            valid_candidate_count: corroborated ? 1 : 0,
            selected: false,
            candidate_values: corroborated ? [{
              value: visibleGtin,
              valid: true,
              selected: false,
              corroborated: true,
              reason: null,
            }] : [],
          },
          {
            field: "ean",
            strategy_id: "ean:script_variable",
            strategy_kind: "embedded_script",
            attempted: true,
            candidate_found: true,
            candidate_count: 1,
            valid_candidate_count: legacyValid ? 1 : 0,
            selected: true,
            candidate_values: [{
              value: legacyValid ? "7791293051017" : "00016100",
              valid: legacyValid,
              selected: true,
              corroborated: false,
              reason: legacyValid ? null : "wrong_product_identity",
            }],
          },
        ],
      },
    },
  };
}

function getStrategy(
  summary: ReturnType<typeof aggregateStrategyLearningOutcomes>,
  scope: "global" | "platform" | "domain",
  strategyId: string,
  scopeKey?: string,
) {
  const result = summary.groups.find((item) =>
    item.scope === scope &&
    item.strategy_id === strategyId &&
    (scopeKey == null || item.scope_key === scopeKey)
  );
  expect(result, "missing strategy summary " + scope + " " + strategyId).toBeTruthy();
  return result!;
}

test("aggregates strategy outcomes across scopes and de-duplicates a repeated product URL", () => {
  const first = makeRecord(1);
  const newerDuplicate = makeRecord(1, "shop-a.example", {
    updatedAt: "2026-12-22T06:00:00.000Z",
    url: first.url,
    structuredValid: false,
  });
  const second = makeRecord(2);
  const unsampled = { id: "not-sampled", domain: "shop-a.example", evidence: { _strategy_shadow: { sampled: false } } };

  const summary = aggregateStrategyLearningOutcomes([first, second, newerDuplicate, unsampled as StrategyLearningRecord]);

  expect(summary).toMatchObject({
    version: 1,
    input_record_count: 4,
    sampled_record_count: 2,
    duplicate_record_count: 1,
    ignored_record_count: 1,
  });
  const global = getStrategy(summary, "global", "brand:json_ld_or_embedded_product");
  const platform = getStrategy(summary, "platform", "brand:json_ld_or_embedded_product", "shopify");
  const domain = getStrategy(summary, "domain", "brand:json_ld_or_embedded_product", "shop-a.example");

  expect(global).toMatchObject({
    attempts: 2,
    sampled_products: 2,
    distinct_domains: 1,
    candidate_found_pages: 2,
    valid_candidate_pages: 1,
    corroborated_valid_pages: 1,
    legacy_selected_valid_page_rate: 1,
    recommendation: "insufficient_evidence",
  });
  expect(platform.attempts).toBe(2);
  expect(domain.attempts).toBe(2);
  expect(global.candidate_value_valid_rate).toBe(0.5);
});

test("only promotes well-supported domain evidence to the holdout-evaluation stage", () => {
  const rows = Array.from({ length: 40 }, (_, index) => makeRecord(index));
  const summary = aggregateStrategyLearningOutcomes(rows);
  const strategy = getStrategy(summary, "domain", "brand:json_ld_or_embedded_product", "shop-a.example");

  expect(strategy).toMatchObject({
    attempts: 40,
    sampled_products: 40,
    distinct_domains: 1,
    candidate_found_pages: 40,
    valid_candidate_pages: 40,
    corroborated_valid_pages: 40,
    recommendation: "candidate_for_holdout",
    recommendation_reasons: ["support_and_shadow_quality_gates_passed_holdout_still_required"],
  });
  expect(strategy.corroborated_valid_wilson_lower_95).toBeGreaterThan(0.85);
  expect(strategy.legacy_selected_valid_page_rate).toBe(1);
});

test("platform recommendations require cross-domain evidence and global priors require wider coverage", () => {
  const rows = [
    ...Array.from({ length: 40 }, (_, index) => makeRecord(index, "one.example")),
    ...Array.from({ length: 40 }, (_, index) => makeRecord(index, "two.example")),
    ...Array.from({ length: 40 }, (_, index) => makeRecord(index, "three.example")),
  ];
  const summary = aggregateStrategyLearningOutcomes(rows);

  const platform = getStrategy(summary, "platform", "brand:json_ld_or_embedded_product", "shopify");
  const global = getStrategy(summary, "global", "brand:json_ld_or_embedded_product");

  expect(platform).toMatchObject({
    attempts: 120,
    distinct_domains: 3,
    recommendation: "candidate_for_holdout",
  });
  expect(global).toMatchObject({
    attempts: 120,
    distinct_domains: 3,
    recommendation: "insufficient_evidence",
  });
  expect(global.recommendation_reasons).toContain("minimum_attempts_not_met");
  expect(global.recommendation_reasons).toContain("minimum_domain_diversity_not_met");
});

test("keeps low-support strategies out of promotion even when every observed candidate is valid", () => {
  const summary = aggregateStrategyLearningOutcomes(
    Array.from({ length: 12 }, (_, index) => makeRecord(index)),
  );
  const strategy = getStrategy(summary, "domain", "brand:json_ld_or_embedded_product", "shop-a.example");

  expect(strategy.recommendation).toBe("insufficient_evidence");
  expect(strategy.recommendation_reasons).toContain("minimum_attempts_not_met");
});

test("rejects sufficiently sampled strategies when corroborated quality remains weak", () => {
  const rows = Array.from({ length: 40 }, (_, index) => makeRecord(index, "shop-a.example", {
    structuredValid: index < 10,
    structuredCorroborated: index < 5,
  }));
  const summary = aggregateStrategyLearningOutcomes(rows);
  const strategy = getStrategy(summary, "domain", "brand:json_ld_or_embedded_product", "shop-a.example");

  expect(strategy).toMatchObject({
    attempts: 40,
    candidate_found_pages: 40,
    valid_candidate_pages: 10,
    corroborated_valid_pages: 5,
    recommendation: "not_recommended",
  });
  expect(strategy.recommendation_reasons).toContain("corroborated_valid_rate_below_threshold");
});

test("ignores malformed and non-shadow evidence rather than turning it into strategy support", () => {
  const malformed = makeRecord(1);
  malformed.evidence = { _strategy_trials: { mode: "legacy", trials: [] } };
  const missingTrials = makeRecord(2);
  missingTrials.evidence = { _strategy_shadow: { sampled: true } };

  const summary = aggregateStrategyLearningOutcomes([malformed, missingTrials]);

  expect(summary.sampled_record_count).toBe(0);
  expect(summary.ignored_record_count).toBe(2);
  expect(summary.groups).toEqual([]);
});

test("product holdout is deterministic and keeps repeated URLs on the same side", () => {
  const rows = Array.from({ length: 100 }, (_, index) => makeRecord(index));
  rows.push(makeRecord(0, "shop-a.example", { url: rows[0].url, updatedAt: "2026-12-22T07:00:00.000Z" }));

  const first = splitStrategyLearningRecords(rows, {
    groupBy: "product",
    holdoutRate: 0.2,
    seed: "regression-seed",
  });
  const second = splitStrategyLearningRecords(rows, {
    groupBy: "product",
    holdoutRate: 0.2,
    seed: "regression-seed",
  });

  expect(first.holdout.map((row) => row.url)).toEqual(second.holdout.map((row) => row.url));
  expect(first.train.map((row) => row.url)).toEqual(second.train.map((row) => row.url));
  expect(first.assigned_group_count).toBe(100);
  expect(first.train.length + first.holdout.length).toBe(rows.length);
  expect(first.train.length).toBeGreaterThan(0);
  expect(first.holdout.length).toBeGreaterThan(0);

  const duplicateSides = [
    first.train.some((row) => row.url === rows[0].url),
    first.holdout.some((row) => row.url === rows[0].url),
  ].filter(Boolean);
  expect(duplicateSides).toHaveLength(1);
  expect(first.train.filter((row) => row.url === rows[0].url).length +
    first.holdout.filter((row) => row.url === rows[0].url).length).toBe(2);
});

test("domain holdout keeps every product from one domain together and exposes unassigned rows", () => {
  const rows = [
    makeRecord(1, "one.example"),
    makeRecord(2, "one.example"),
    makeRecord(1, "two.example"),
    makeRecord(2, "two.example"),
    { id: "no-domain" } as StrategyLearningRecord,
  ];
  const split = splitStrategyLearningRecords(rows, {
    groupBy: "domain",
    holdoutRate: 0.5,
    seed: "domain-holdout-regression",
  });

  expect(split.assigned_group_count).toBe(2);
  expect(split.unassigned).toHaveLength(1);
  for (const domain of ["one.example", "two.example"]) {
    const inTrain = split.train.filter((row) => row.domain === domain).length;
    const inHoldout = split.holdout.filter((row) => row.domain === domain).length;
    expect(inTrain === 0 || inHoldout === 0).toBe(true);
    expect(inTrain + inHoldout).toBe(2);
  }
});

test("rejects holdout settings that could produce an unrepresentative or unstable split", () => {
  expect(() => splitStrategyLearningRecords([], { holdoutRate: 0.01 })).toThrow("holdout_rate_out_of_range");
  expect(() => splitStrategyLearningRecords([], { holdoutRate: 0.8 })).toThrow("holdout_rate_out_of_range");
  expect(() => splitStrategyLearningRecords([], { groupBy: "random" as "product" })).toThrow("unsupported_holdout_grouping");
});
test("aggregates and holdout-evaluates the visible product-heading GTIN strategy", () => {
  const training = Array.from({ length: 40 }, (_, index) =>
    makeVisibleGtinRecord(index, { candidateValid: true, corroborated: true, legacyValid: false })
  );
  const holdout = Array.from({ length: 12 }, (_, index) =>
    makeVisibleGtinRecord(index + 100, {
      candidateValid: index < 11,
      corroborated: index < 8,
      legacyValid: index < 9,
    })
  );

  const aggregate = aggregateStrategyLearningOutcomes(training);
  const candidate = getStrategy(
    aggregate,
    "domain",
    "ean:visible_product_gtin_near_heading",
    "shop-a.example",
  );
  expect(candidate).toMatchObject({
    attempts: 40,
    candidate_found_pages: 40,
    valid_candidate_pages: 40,
    corroborated_valid_pages: 40,
    recommendation: "candidate_for_holdout",
  });

  const evaluations = evaluateStrategyLearningHoldout(training, holdout, { scopes: ["domain"] });
  const evaluation = evaluations.find((item) =>
    item.strategy_id === "ean:visible_product_gtin_near_heading" &&
    item.scope === "domain" &&
    item.scope_key === "shop-a.example"
  );
  expect(evaluation?.training_attempts).toBe(40);
  expect(evaluation?.holdout_attempts).toBe(12);
  expect(evaluation?.holdout_valid_candidate_page_rate).toBeCloseTo(11 / 12, 4);
  expect(evaluation?.holdout_corroborated_valid_page_rate).toBeCloseTo(8 / 12, 4);
  expect(evaluation?.baseline_legacy_selected_valid_page_rate).toBeCloseTo(9 / 12, 4);
  expect(evaluation?.recommendation).toBe("holdout_supported");
});

test("builds a bounded advisory report from sampled shadow trials without changing selection", () => {
  const sampled = Array.from({ length: 120 }, (_, index) =>
    makeVisibleGtinRecord(index, { candidateValid: true, corroborated: true, legacyValid: false })
  );

  const unsampled = makeVisibleGtinRecord(900);
  const unsampledEvidence = { ...(unsampled.evidence || {}) };
  const unsampledMarker = {
    ...((unsampledEvidence._strategy_shadow || {}) as Record<string, unknown>),
    sampled: false,
  };
  unsampled.evidence = { ...unsampledEvidence, _strategy_shadow: unsampledMarker };

  const nonShadow = makeVisibleGtinRecord(901);
  const nonShadowEvidence = { ...(nonShadow.evidence || {}) };
  const nonShadowTrials = {
    ...((nonShadowEvidence._strategy_trials || {}) as Record<string, unknown>),
    mode: "live",
  };
  nonShadow.evidence = { ...nonShadowEvidence, _strategy_trials: nonShadowTrials };

  const report = buildStrategyLearningReport(
    [...sampled, unsampled, nonShadow],
    {
      generatedAt: "2026-12-23T03:20:00.000Z",
      maxItems: 10,
    },
  );

  expect(report).toMatchObject({
    version: 1,
    mode: "advisory",
    generated_at: "2026-12-23T03:20:00.000Z",
    sample: {
      input_record_count: 122,
      eligible_shadow_record_count: 120,
      excluded_record_count: 2,
      distinct_domain_count: 1,
      distinct_platform_count: 1,
      field_count: 1,
      strategy_count: 3,
    },
    policy: {
      selection_changed: false,
      extraction_precedence_changed: false,
      database_writes_performed: false,
      worker_queue_touched: false,
    },
  });

  expect(report.aggregation.deduplicated_sampled_record_count).toBe(120);
  expect(report.aggregation.recommendation_counts.candidate_for_holdout).toBeGreaterThan(0);
  expect(report.holdout.evaluation_count).toBeGreaterThan(0);
  expect(report.holdout.recommendation_counts.holdout_supported).toBeGreaterThan(0);
  expect(report.holdout.preview.length).toBeLessThanOrEqual(10);
  expect(report.holdout.truncated_evaluation_count).toBeGreaterThanOrEqual(0);
});

test("held-out evaluation requires independent quality and improvement over the legacy method", () => {
  const training = Array.from({ length: 40 }, (_, index) =>
    makeRecord(index, "shop-a.example", {
      structuredValid: true,
      structuredCorroborated: true,
      legacyValid: false,
    })
  );
  const holdout = Array.from({ length: 12 }, (_, index) =>
    makeRecord(index + 100, "shop-a.example", {
      structuredValid: true,
      structuredCorroborated: true,
      legacyValid: false,
    })
  );

  const evaluations = evaluateStrategyLearningHoldout(training, holdout, { scopes: ["domain"] });
  const strategy = evaluations.find((item) =>
    item.scope === "domain" &&
    item.strategy_id === "brand:json_ld_or_embedded_product"
  );

  expect(strategy).toMatchObject({
    training_attempts: 40,
    holdout_attempts: 12,
    holdout_valid_candidate_page_rate: 1,
    holdout_corroborated_valid_page_rate: 1,
    baseline_legacy_selected_valid_page_rate: 0,
    valid_candidate_improvement_over_legacy: 1,
    corroborated_improvement_over_legacy: 1,
    recommendation: "holdout_supported",
    recommendation_reasons: ["holdout_quality_and_legacy_improvement_passed"],
  });
});

test("compares valid-candidate improvement with the legacy baseline using the same metric", () => {
  const training = Array.from({ length: 40 }, (_, index) =>
    makeRecord(index, "shop-a.example", {
      structuredValid: true,
      structuredCorroborated: true,
      legacyValid: false,
    })
  );
  const holdout = Array.from({ length: 12 }, (_, index) =>
    makeRecord(index + 100, "shop-a.example", {
      // The candidate is valid on 11/12 pages, while independent corroboration
      // is present on 8/12 and the legacy method is valid on 9/12.
      structuredValid: index < 11,
      structuredCorroborated: index < 8,
      legacyValid: index < 9,
    })
  );

  const evaluations = evaluateStrategyLearningHoldout(training, holdout, { scopes: ["domain"] });
  const strategy = evaluations.find((item) =>
    item.scope === "domain" &&
    item.strategy_id === "brand:json_ld_or_embedded_product"
  );

  expect(strategy?.holdout_attempts).toBe(12);
  expect(strategy?.holdout_valid_candidate_page_rate).toBeCloseTo(11 / 12, 4);
  expect(strategy?.holdout_corroborated_valid_page_rate).toBeCloseTo(8 / 12, 4);
  expect(strategy?.baseline_legacy_selected_valid_page_rate).toBeCloseTo(9 / 12, 4);
  expect(strategy?.valid_candidate_improvement_over_legacy).toBeCloseTo(2 / 12, 4);
  expect(strategy?.recommendation).toBe("holdout_supported");
  expect(strategy?.corroborated_improvement_over_legacy).toBeCloseTo(-1 / 12, 4);
});

test("held-out evaluation rejects a candidate whose corroboration collapses on unseen products", () => {
  const training = Array.from({ length: 40 }, (_, index) =>
    makeRecord(index, "shop-a.example", {
      structuredValid: true,
      structuredCorroborated: true,
      legacyValid: false,
    })
  );
  const holdout = Array.from({ length: 12 }, (_, index) =>
    makeRecord(index + 100, "shop-a.example", {
      structuredValid: true,
      structuredCorroborated: false,
      legacyValid: false,
    })
  );

  const evaluations = evaluateStrategyLearningHoldout(training, holdout, { scopes: ["domain"] });
  const strategy = evaluations.find((item) =>
    item.scope === "domain" &&
    item.strategy_id === "brand:json_ld_or_embedded_product"
  );

  expect(strategy?.recommendation).toBe("holdout_rejected");
  expect(strategy?.recommendation_reasons).toContain("holdout_corroborated_valid_rate_below_threshold");
  expect(strategy?.recommendation_reasons).toContain("holdout_wilson_lower_bound_below_threshold");
});

test("held-out evaluation never rejects a strategy when the holdout sample is too small", () => {
  const training = Array.from({ length: 40 }, (_, index) =>
    makeRecord(index, "shop-a.example", {
      structuredValid: true,
      structuredCorroborated: true,
      legacyValid: false,
    })
  );
  const holdout = Array.from({ length: 5 }, (_, index) =>
    makeRecord(index + 100, "shop-a.example", {
      structuredValid: false,
      structuredCorroborated: false,
      legacyValid: false,
    })
  );

  const evaluations = evaluateStrategyLearningHoldout(training, holdout, { scopes: ["domain"] });
  const strategy = evaluations.find((item) =>
    item.scope === "domain" &&
    item.strategy_id === "brand:json_ld_or_embedded_product"
  );

  expect(strategy?.recommendation).toBe("insufficient_holdout_evidence");
  expect(strategy?.recommendation_reasons).toContain("minimum_holdout_attempts_not_met");
});

test("the benchmark uses product holdout for domain strategies and domain holdout for cross-domain strategies", () => {
  const rows = Array.from({ length: 60 }, (_, index) =>
    makeRecord(index, "shop-a.example", {
      structuredValid: true,
      structuredCorroborated: true,
      legacyValid: false,
    })
  );

  const benchmark = evaluateStrategyLearningBenchmark(rows, {
    holdoutRate: 0.2,
    seed: "benchmark-split-regression",
  });

  expect(benchmark).toMatchObject({
    version: 1,
    input_record_count: 60,
    domain_product_split: { group_by: "product", holdout_rate: 0.2 },
    cross_domain_split: { group_by: "domain", holdout_rate: 0.2 },
  });
  expect(benchmark.evaluations.some((item) => item.scope === "domain")).toBe(true);
  expect(benchmark.evaluations.some((item) => item.scope === "platform" || item.scope === "global")).toBe(false);
});
test("held-out evaluation rejects a valid strategy that does not improve on the legacy baseline", () => {
  const training = Array.from({ length: 40 }, (_, index) =>
    makeRecord(index, "shop-a.example", {
      structuredValid: true,
      structuredCorroborated: true,
      legacyValid: true,
    })
  );
  const holdout = Array.from({ length: 12 }, (_, index) =>
    makeRecord(index + 100, "shop-a.example", {
      structuredValid: true,
      structuredCorroborated: true,
      legacyValid: true,
    })
  );

  const evaluations = evaluateStrategyLearningHoldout(training, holdout, { scopes: ["domain"] });
  const strategy = evaluations.find((item) =>
    item.scope === "domain" &&
    item.strategy_id === "brand:json_ld_or_embedded_product"
  );

  expect(strategy?.holdout_corroborated_valid_page_rate).toBe(1);
  expect(strategy?.baseline_legacy_selected_valid_page_rate).toBe(1);
  expect(strategy?.valid_candidate_improvement_over_legacy).toBe(0);
  expect(strategy?.corroborated_improvement_over_legacy).toBe(0);
  expect(strategy?.recommendation).toBe("holdout_rejected");
  expect(strategy?.recommendation_reasons).toContain("holdout_did_not_improve_over_legacy");
});
