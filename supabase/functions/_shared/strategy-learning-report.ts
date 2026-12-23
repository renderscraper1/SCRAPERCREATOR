import {
  aggregateStrategyLearningOutcomes,
  evaluateStrategyLearningBenchmark,
  type StrategyLearningRecord,
} from "./strategy-learning.ts";

type PlainObject = Record<string, unknown>;

function asObject(value: unknown): PlainObject | null {
  return value && typeof value === "object" && !Array.isArray(value)
    ? value as PlainObject
    : null;
}

function normalizedDomain(record: StrategyLearningRecord): string {
  const raw = String(record.domain || "").trim().toLowerCase();
  if (raw) return raw.replace(/^www\./, "").replace(/\.$/, "");
  try {
    return new URL(String(record.url || "")).hostname.toLowerCase().replace(/^www\./, "");
  } catch {
    return "unknown";
  }
}

function normalizedPlatform(record: StrategyLearningRecord): string {
  return String(record.platform || "").trim().toLowerCase() || "unknown";
}

function recommendationCounts<T extends string>(
  values: T[],
  known: readonly T[],
): Record<string, number> {
  return Object.fromEntries(known.map((value) => [
    value,
    values.filter((candidate) => candidate === value).length,
  ]));
}

/**
 * Build a bounded advisory report from already-fetched extraction records.
 * This function is pure: it does not read/write Supabase or change precedence.
 */
export function buildStrategyLearningReport(
  records: StrategyLearningRecord[],
  options: {
    generatedAt?: string;
    holdoutRate?: number;
    seed?: string;
    maxItems?: number;
  } = {},
) {
  const input = Array.isArray(records) ? records : [];
  const eligible = input.filter((record) => {
    const evidence = asObject(record.evidence);
    const shadow = asObject(evidence?._strategy_shadow);
    const trials = asObject(evidence?._strategy_trials);
    return shadow?.mode === "shadow" &&
      shadow.sampled === true &&
      trials?.mode === "shadow" &&
      Array.isArray(trials.trials) &&
      trials.trials.length > 0;
  });

  const aggregation = aggregateStrategyLearningOutcomes(eligible);
  const benchmark = evaluateStrategyLearningBenchmark(eligible, {
    holdoutRate: options.holdoutRate ?? 0.2,
    seed: options.seed ?? "scrapercreator-advisory-report-v1",
  });

  const domains = new Set(eligible.map(normalizedDomain).filter((value) => value !== "unknown"));
  const platforms = new Set(eligible.map(normalizedPlatform).filter((value) => value !== "unknown"));
  const fields = new Set<string>();
  const strategies = new Set<string>();
  for (const record of eligible) {
    const trials = asObject(asObject(record.evidence)?._strategy_trials)?.trials;
    if (!Array.isArray(trials)) continue;
    for (const rawTrial of trials) {
      const trial = asObject(rawTrial);
      const field = String(trial?.field || "").trim().toLowerCase();
      const strategyId = String(trial?.strategy_id || "").trim();
      if (field) fields.add(field);
      if (field && strategyId.startsWith(field + ":")) strategies.add(strategyId);
    }
  }

  const aggregateRecommendationCounts = recommendationCounts(
    aggregation.groups.map((item) => item.recommendation),
    ["candidate_for_holdout", "not_recommended", "insufficient_evidence"] as const,
  );
  const holdoutRecommendationCounts = recommendationCounts(
    benchmark.evaluations.map((item) => item.recommendation),
    ["holdout_supported", "holdout_rejected", "insufficient_holdout_evidence"] as const,
  );

  const maxItems = Math.max(1, Math.min(100, Math.trunc(options.maxItems ?? 60)));
  const aggregatePreview = [...aggregation.groups]
    .sort((a, b) =>
      Number(b.attempts) - Number(a.attempts) ||
      a.scope.localeCompare(b.scope) ||
      a.field.localeCompare(b.field) ||
      a.strategy_id.localeCompare(b.strategy_id)
    )
    .slice(0, maxItems);

  const recommendationRank: Record<string, number> = {
    holdout_supported: 0,
    holdout_rejected: 1,
    insufficient_holdout_evidence: 2,
  };
  const evaluationPreview = [...benchmark.evaluations]
    .sort((a, b) =>
      (recommendationRank[a.recommendation] ?? 9) -
        (recommendationRank[b.recommendation] ?? 9) ||
      b.valid_candidate_improvement_over_legacy - a.valid_candidate_improvement_over_legacy ||
      b.holdout_corroborated_valid_wilson_lower_95 -
        a.holdout_corroborated_valid_wilson_lower_95 ||
      a.scope.localeCompare(b.scope) ||
      a.field.localeCompare(b.field) ||
      a.strategy_id.localeCompare(b.strategy_id)
    )
    .slice(0, maxItems);

  return {
    version: 1 as const,
    mode: "advisory" as const,
    generated_at: options.generatedAt ?? null,
    policy: {
      selection_changed: false,
      extraction_precedence_changed: false,
      database_writes_performed: false,
      worker_queue_touched: false,
    },
    sample: {
      input_record_count: input.length,
      eligible_shadow_record_count: eligible.length,
      excluded_record_count: input.length - eligible.length,
      distinct_domain_count: domains.size,
      distinct_platform_count: platforms.size,
      field_count: fields.size,
      strategy_count: strategies.size,
    },
    aggregation: {
      deduplicated_sampled_record_count: aggregation.sampled_record_count,
      duplicate_record_count: aggregation.duplicate_record_count,
      ignored_record_count: aggregation.ignored_record_count,
      group_count: aggregation.groups.length,
      recommendation_counts: aggregateRecommendationCounts,
      preview: aggregatePreview,
      preview_limit: maxItems,
      truncated_group_count: Math.max(0, aggregation.groups.length - aggregatePreview.length),
    },
    holdout: {
      evaluation_count: benchmark.evaluations.length,
      recommendation_counts: holdoutRecommendationCounts,
      domain_product_split: benchmark.domain_product_split,
      cross_domain_split: benchmark.cross_domain_split,
      preview: evaluationPreview,
      preview_limit: maxItems,
      truncated_evaluation_count: Math.max(
        0,
        benchmark.evaluations.length - evaluationPreview.length,
      ),
    },
  };
}
