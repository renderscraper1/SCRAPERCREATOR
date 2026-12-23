/**
 * Pure, bounded aggregation for the cross-domain extraction strategy shadow lab.
 *
 * This module consumes already-retrieved extraction rows. It performs no I/O,
 * does not alter product records, and never changes extraction precedence.
 * Its recommendations are only candidates for an offline/held-out evaluation.
 */

export type StrategyLearningScope = "global" | "platform" | "domain";
export type StrategyLearningRecommendation =
  | "candidate_for_holdout"
  | "insufficient_evidence"
  | "not_recommended";

export interface StrategyLearningRecord {
  id?: string | number;
  url?: string;
  domain?: string;
  platform?: string;
  updated_at?: string;
  fetched_at?: string;
  evidence?: Record<string, unknown> | null;
  [key: string]: unknown;
}

export interface StrategyLearningThresholds {
  minAttempts: number;
  minCandidatePages: number;
  minValidCandidatePages: number;
  minCorroboratedValidPages: number;
  minDistinctDomains: number;
  minValidCandidatePageRate: number;
  minCorroboratedValidPageRate: number;
  minWilsonLowerBound: number;
}

export type StrategyLearningThresholdProfile =
  Partial<Record<StrategyLearningScope, Partial<StrategyLearningThresholds>>>;

export interface StrategyLearningOptions {
  thresholds?: StrategyLearningThresholdProfile;
}

export interface StrategyLearningStrategySummary {
  scope: StrategyLearningScope;
  scope_key: string;
  domain?: string;
  platform?: string;
  field: string;
  strategy_id: string;
  strategy_kind: string;
  attempts: number;
  sampled_products: number;
  distinct_domains: number;
  distinct_platforms: number;
  candidate_found_pages: number;
  candidate_count: number;
  valid_candidate_pages: number;
  valid_candidate_count: number;
  corroborated_valid_pages: number;
  corroborated_valid_candidate_count: number;
  legacy_selected_pages: number;
  legacy_selected_valid_pages: number;
  candidate_found_page_rate: number;
  valid_candidate_page_rate: number;
  candidate_value_valid_rate: number;
  corroborated_valid_page_rate: number;
  legacy_selected_valid_page_rate: number;
  corroborated_valid_wilson_lower_95: number;
  recommendation: StrategyLearningRecommendation;
  recommendation_reasons: string[];
  thresholds_used: StrategyLearningThresholds;
}

export interface StrategyLearningSummary {
  version: 1;
  input_record_count: number;
  sampled_record_count: number;
  duplicate_record_count: number;
  ignored_record_count: number;
  groups: StrategyLearningStrategySummary[];
}

const DEFAULT_THRESHOLDS: Record<StrategyLearningScope, StrategyLearningThresholds> = {
  // A domain-level candidate needs repeated product evidence; a single success
  // can never be promoted just because it has a high confidence score.
  domain: {
    minAttempts: 30,
    minCandidatePages: 10,
    minValidCandidatePages: 8,
    minCorroboratedValidPages: 5,
    minDistinctDomains: 1,
    minValidCandidatePageRate: 0.20,
    minCorroboratedValidPageRate: 0.15,
    minWilsonLowerBound: 0.06,
  },
  // Platform-level evidence must span multiple independent domains.
  platform: {
    minAttempts: 120,
    minCandidatePages: 25,
    minValidCandidatePages: 20,
    minCorroboratedValidPages: 12,
    minDistinctDomains: 3,
    minValidCandidatePageRate: 0.20,
    minCorroboratedValidPageRate: 0.15,
    minWilsonLowerBound: 0.08,
  },
  // Global priors require broad domain diversity, not just many pages from one shop.
  global: {
    minAttempts: 300,
    minCandidatePages: 80,
    minValidCandidatePages: 60,
    minCorroboratedValidPages: 40,
    minDistinctDomains: 8,
    minValidCandidatePageRate: 0.20,
    minCorroboratedValidPageRate: 0.15,
    minWilsonLowerBound: 0.10,
  },
};

type PlainObject = Record<string, unknown>;

interface StrategyCounters {
  strategy_id: string;
  strategy_kind: string;
  attempts: number;
  candidate_found_pages: number;
  candidate_count: number;
  valid_candidate_pages: number;
  valid_candidate_count: number;
  corroborated_valid_pages: number;
  corroborated_valid_candidate_count: number;
  legacy_selected_pages: number;
  legacy_selected_valid_pages: number;
}

interface FieldBucket {
  scope: StrategyLearningScope;
  scope_key: string;
  field: string;
  domain?: string;
  platform?: string;
  products: Set<string>;
  domains: Set<string>;
  platforms: Set<string>;
  legacy_selected_pages: number;
  legacy_selected_valid_pages: number;
  strategies: Map<string, StrategyCounters>;
}

interface DedupedRecord {
  record: StrategyLearningRecord;
  identity: string;
  input_index: number;
}

function asObject(value: unknown): PlainObject | null {
  if (!value || typeof value !== "object" || Array.isArray(value)) return null;
  return value as PlainObject;
}

function finiteCount(value: unknown): number {
  const count = Number(value);
  return Number.isFinite(count) && count > 0 ? Math.floor(count) : 0;
}

function normalizedUrl(value: unknown): string {
  const source = String(value ?? "").trim();
  if (!source) return "";
  try {
    const url = new URL(source);
    url.hash = "";
    url.hostname = url.hostname.toLowerCase().replace(/^www\./, "");
    return url.toString();
  } catch {
    return source.toLowerCase().replace(/#.*$/, "");
  }
}

function normalizedDomain(record: StrategyLearningRecord): string {
  const raw = String(record.domain ?? "").trim();
  if (raw) {
    try {
      const url = new URL(raw.includes("://") ? raw : "https://" + raw);
      return url.hostname.toLowerCase().replace(/^www\./, "").replace(/\.$/, "");
    } catch {
      return raw.toLowerCase().replace(/^www\./, "").replace(/\/.*$/, "").replace(/\.$/, "");
    }
  }
  try {
    return new URL(String(record.url ?? "")).hostname.toLowerCase().replace(/^www\./, "").replace(/\.$/, "");
  } catch {
    return "unknown";
  }
}

function normalizedPlatform(record: StrategyLearningRecord): string {
  return String(record.platform ?? "").trim().toLowerCase() || "unknown";
}

function recordIdentity(record: StrategyLearningRecord): string {
  const url = normalizedUrl(record.url);
  if (url) return "url:" + url;
  if (record.id != null && String(record.id).trim()) return "id:" + String(record.id).trim();
  return "";
}

function recordTimestamp(record: StrategyLearningRecord): number {
  const raw = record.updated_at ?? record.fetched_at;
  const parsed = raw == null ? 0 : Date.parse(String(raw));
  return Number.isFinite(parsed) ? parsed : 0;
}

function dedupeRecords(records: StrategyLearningRecord[]): {
  rows: DedupedRecord[];
  duplicateCount: number;
} {
  const selected = new Map<string, DedupedRecord>();
  const anonymous: DedupedRecord[] = [];
  let duplicateCount = 0;

  records.forEach((record, inputIndex) => {
    const identity = recordIdentity(record);
    const row: DedupedRecord = {
      record,
      identity: identity || "anonymous:" + inputIndex,
      input_index: inputIndex,
    };
    if (!identity) {
      anonymous.push(row);
      return;
    }
    const previous = selected.get(identity);
    if (!previous) {
      selected.set(identity, row);
      return;
    }
    duplicateCount++;
    // Keep the newest persisted observation for a URL. Ties prefer the later
    // input row so callers can pass a refreshed bounded snapshot.
    if (recordTimestamp(record) >= recordTimestamp(previous.record)) {
      selected.set(identity, row);
    }
  });

  return {
    rows: [...selected.values(), ...anonymous].sort((a, b) => a.input_index - b.input_index),
    duplicateCount,
  };
}

function roundRate(value: number): number {
  return Math.round(Math.max(0, Math.min(1, value)) * 10_000) / 10_000;
}

function wilsonLowerBound(successes: number, attempts: number): number {
  if (attempts <= 0 || successes <= 0) return 0;
  const z = 1.96;
  const n = attempts;
  const p = Math.min(1, successes / n);
  const z2 = z * z;
  const denominator = 1 + z2 / n;
  const center = p + z2 / (2 * n);
  const margin = z * Math.sqrt((p * (1 - p) / n) + (z2 / (4 * n * n)));
  return roundRate((center - margin) / denominator);
}

function mergedThresholds(
  scope: StrategyLearningScope,
  overrides?: StrategyLearningThresholdProfile,
): StrategyLearningThresholds {
  return {
    ...DEFAULT_THRESHOLDS[scope],
    ...(overrides?.[scope] ?? {}),
  };
}

function assessRecommendation(
  scope: StrategyLearningScope,
  counters: StrategyCounters,
  sampledProducts: number,
  distinctDomains: number,
  corroboratedRate: number,
  validPageRate: number,
  wilsonLower: number,
  overrides?: StrategyLearningThresholdProfile,
): { recommendation: StrategyLearningRecommendation; reasons: string[]; thresholds: StrategyLearningThresholds } {
  const thresholds = mergedThresholds(scope, overrides);
  const supportReasons: string[] = [];
  const qualityReasons: string[] = [];

  if (counters.attempts < thresholds.minAttempts) supportReasons.push("minimum_attempts_not_met");
  if (counters.candidate_found_pages < thresholds.minCandidatePages) supportReasons.push("minimum_candidate_pages_not_met");
  if (counters.valid_candidate_pages < thresholds.minValidCandidatePages) supportReasons.push("minimum_valid_pages_not_met");
  if (counters.corroborated_valid_pages < thresholds.minCorroboratedValidPages) supportReasons.push("minimum_corroborated_pages_not_met");
  if (distinctDomains < thresholds.minDistinctDomains) supportReasons.push("minimum_domain_diversity_not_met");

  if (validPageRate < thresholds.minValidCandidatePageRate) qualityReasons.push("valid_candidate_rate_below_threshold");
  if (corroboratedRate < thresholds.minCorroboratedValidPageRate) qualityReasons.push("corroborated_valid_rate_below_threshold");
  if (wilsonLower < thresholds.minWilsonLowerBound) qualityReasons.push("wilson_lower_bound_below_threshold");

  if (supportReasons.length) {
    return { recommendation: "insufficient_evidence", reasons: supportReasons.concat(qualityReasons), thresholds };
  }
  if (qualityReasons.length) {
    return { recommendation: "not_recommended", reasons: qualityReasons, thresholds };
  }
  return {
    recommendation: "candidate_for_holdout",
    reasons: ["support_and_shadow_quality_gates_passed_holdout_still_required"],
    thresholds,
  };
}

/**
 * Aggregate sampled strategy trials at global, platform and domain scopes.
 * Duplicate URLs are counted once, using their most recently updated row.
 */
export function aggregateStrategyLearningOutcomes(
  records: StrategyLearningRecord[],
  options: StrategyLearningOptions = {},
): StrategyLearningSummary {
  const { rows, duplicateCount } = dedupeRecords(Array.isArray(records) ? records : []);
  const buckets = new Map<string, FieldBucket>();
  let sampledRecordCount = 0;
  let ignoredRecordCount = 0;

  const getBucket = (
    scope: StrategyLearningScope,
    scopeKey: string,
    field: string,
    domain?: string,
    platform?: string,
  ): FieldBucket => {
    const key = [scope, scopeKey, field].join("\u0000");
    let bucket = buckets.get(key);
    if (!bucket) {
      bucket = {
        scope,
        scope_key: scopeKey,
        field,
        domain,
        platform,
        products: new Set<string>(),
        domains: new Set<string>(),
        platforms: new Set<string>(),
        legacy_selected_pages: 0,
        legacy_selected_valid_pages: 0,
        strategies: new Map<string, StrategyCounters>(),
      };
      buckets.set(key, bucket);
    }
    return bucket;
  };

  for (const row of rows) {
    const record = row.record;
    const evidence = asObject(record.evidence);
    const shadowMarker = asObject(evidence?._strategy_shadow);
    const shadowTrials = asObject(evidence?._strategy_trials);
    const trials = shadowTrials?.trials;

    if (
      shadowTrials?.mode !== "shadow" ||
      !Array.isArray(trials) ||
      (shadowMarker && shadowMarker.sampled === false)
    ) {
      ignoredRecordCount++;
      continue;
    }

    const domain = normalizedDomain(record);
    const platform = normalizedPlatform(record);
    const fieldTrials = new Map<string, PlainObject[]>();

    for (const rawTrial of trials) {
      const trial = asObject(rawTrial);
      const field = String(trial?.field ?? "").trim().toLowerCase();
      if (!trial || !field || trial.attempted !== true) continue;
      if (!fieldTrials.has(field)) fieldTrials.set(field, []);
      fieldTrials.get(field)!.push(trial);
    }

    if (!fieldTrials.size) {
      ignoredRecordCount++;
      continue;
    }

    sampledRecordCount++;
    const scopes: Array<{
      scope: StrategyLearningScope;
      scopeKey: string;
      domain?: string;
      platform?: string;
    }> = [
      { scope: "global", scopeKey: "global" },
      { scope: "platform", scopeKey: platform, platform },
      { scope: "domain", scopeKey: domain, domain },
    ];

    for (const [field, trialsForField] of fieldTrials) {
      const uniqueTrials = new Map<string, PlainObject>();
      for (const trial of trialsForField) {
        const strategyId = String(trial.strategy_id ?? "").trim();
        if (!strategyId || !strategyId.startsWith(field + ":")) continue;
        if (!uniqueTrials.has(strategyId)) uniqueTrials.set(strategyId, trial);
      }
      if (!uniqueTrials.size) continue;

      const selectedTrials = [...uniqueTrials.values()].filter((trial) => {
        const candidateValues = Array.isArray(trial.candidate_values) ? trial.candidate_values : [];
        return trial.selected === true ||
          candidateValues.some((value) => asObject(value)?.selected === true);
      });
      const selectedValid = selectedTrials.some((trial) => {
        const candidateValues = Array.isArray(trial.candidate_values) ? trial.candidate_values : [];
        return candidateValues.some((value) => {
          const candidate = asObject(value);
          return candidate?.selected === true && candidate.valid === true;
        });
      });

      for (const scope of scopes) {
        const bucket = getBucket(scope.scope, scope.scopeKey, field, scope.domain, scope.platform);
        bucket.products.add(row.identity);
        if (domain !== "unknown") bucket.domains.add(domain);
        if (platform !== "unknown") bucket.platforms.add(platform);
        if (selectedTrials.length) bucket.legacy_selected_pages++;
        if (selectedValid) bucket.legacy_selected_valid_pages++;

        for (const [strategyId, trial] of uniqueTrials) {
          let counters = bucket.strategies.get(strategyId);
          if (!counters) {
            counters = {
              strategy_id: strategyId,
              strategy_kind: String(trial.strategy_kind ?? "unknown"),
              attempts: 0,
              candidate_found_pages: 0,
              candidate_count: 0,
              valid_candidate_pages: 0,
              valid_candidate_count: 0,
              corroborated_valid_pages: 0,
              corroborated_valid_candidate_count: 0,
              legacy_selected_pages: 0,
              legacy_selected_valid_pages: 0,
            };
            bucket.strategies.set(strategyId, counters);
          }

          counters.attempts++;
          const candidateValues = Array.isArray(trial.candidate_values)
            ? trial.candidate_values.map(asObject).filter((value): value is PlainObject => value !== null)
            : [];
          const candidateCount = Math.max(finiteCount(trial.candidate_count), candidateValues.length);
          const validCandidateCount = Math.min(
            candidateCount,
            Math.max(finiteCount(trial.valid_candidate_count), candidateValues.filter((value) => value.valid === true).length),
          );
          const corroboratedValidCandidates = candidateValues.filter(
            (value) => value.valid === true && value.corroborated === true,
          );
          const candidateFound = trial.candidate_found === true || candidateCount > 0;
          const selectedPage = trial.selected === true ||
            candidateValues.some((value) => value.selected === true);
          const selectedValidPage = candidateValues.some(
            (value) => value.selected === true && value.valid === true,
          );

          if (candidateFound) counters.candidate_found_pages++;
          counters.candidate_count += candidateCount;
          counters.valid_candidate_count += validCandidateCount;
          if (validCandidateCount > 0) counters.valid_candidate_pages++;
          counters.corroborated_valid_candidate_count += corroboratedValidCandidates.length;
          if (corroboratedValidCandidates.length > 0) counters.corroborated_valid_pages++;
          if (selectedPage) counters.legacy_selected_pages++;
          if (selectedValidPage) counters.legacy_selected_valid_pages++;
        }
      }
    }
  }

  const scopeOrder: Record<StrategyLearningScope, number> = { global: 0, platform: 1, domain: 2 };
  const summaries: StrategyLearningStrategySummary[] = [];

  for (const bucket of buckets.values()) {
    const sampledProducts = bucket.products.size;
    for (const counters of bucket.strategies.values()) {
      const validPageRate = counters.attempts
        ? counters.valid_candidate_pages / counters.attempts
        : 0;
      const corroboratedRate = counters.attempts
        ? counters.corroborated_valid_pages / counters.attempts
        : 0;
      const wilsonLower = wilsonLowerBound(counters.corroborated_valid_pages, counters.attempts);
      const assessment = assessRecommendation(
        bucket.scope,
        counters,
        sampledProducts,
        bucket.domains.size,
        corroboratedRate,
        validPageRate,
        wilsonLower,
        options.thresholds,
      );

      summaries.push({
        scope: bucket.scope,
        scope_key: bucket.scope_key,
        ...(bucket.domain ? { domain: bucket.domain } : {}),
        ...(bucket.platform ? { platform: bucket.platform } : {}),
        field: bucket.field,
        strategy_id: counters.strategy_id,
        strategy_kind: counters.strategy_kind,
        attempts: counters.attempts,
        sampled_products: sampledProducts,
        distinct_domains: bucket.domains.size,
        distinct_platforms: bucket.platforms.size,
        candidate_found_pages: counters.candidate_found_pages,
        candidate_count: counters.candidate_count,
        valid_candidate_pages: counters.valid_candidate_pages,
        valid_candidate_count: counters.valid_candidate_count,
        corroborated_valid_pages: counters.corroborated_valid_pages,
        corroborated_valid_candidate_count: counters.corroborated_valid_candidate_count,
        legacy_selected_pages: counters.legacy_selected_pages,
        legacy_selected_valid_pages: counters.legacy_selected_valid_pages,
        candidate_found_page_rate: roundRate(counters.candidate_found_pages / Math.max(1, counters.attempts)),
        valid_candidate_page_rate: roundRate(validPageRate),
        candidate_value_valid_rate: roundRate(counters.valid_candidate_count / Math.max(1, counters.candidate_count)),
        corroborated_valid_page_rate: roundRate(corroboratedRate),
        legacy_selected_valid_page_rate: roundRate(bucket.legacy_selected_valid_pages / Math.max(1, sampledProducts)),
        corroborated_valid_wilson_lower_95: wilsonLower,
        recommendation: assessment.recommendation,
        recommendation_reasons: assessment.reasons,
        thresholds_used: assessment.thresholds,
      });
    }
  }

  summaries.sort((a, b) =>
    scopeOrder[a.scope] - scopeOrder[b.scope] ||
    a.field.localeCompare(b.field) ||
    a.scope_key.localeCompare(b.scope_key) ||
    a.strategy_id.localeCompare(b.strategy_id)
  );

  return {
    version: 1,
    input_record_count: Array.isArray(records) ? records.length : 0,
    sampled_record_count: sampledRecordCount,
    duplicate_record_count: duplicateCount,
    ignored_record_count: ignoredRecordCount,
    groups: summaries,
  };
}

export type StrategyHoldoutGrouping = "product" | "domain";

export interface StrategyHoldoutOptions {
  holdoutRate?: number;
  seed?: string;
  groupBy?: StrategyHoldoutGrouping;
}

export interface StrategyHoldoutSplit<T extends StrategyLearningRecord> {
  train: T[];
  holdout: T[];
  unassigned: T[];
  holdout_rate: number;
  group_by: StrategyHoldoutGrouping;
  seed: string;
  assigned_group_count: number;
  train_group_count: number;
  holdout_group_count: number;
}

/** Stable FNV-1a hash used only to make holdout assignment reproducible. */
function stableHash(value: string): number {
  let hash = 0x811c9dc5;
  for (let index = 0; index < value.length; index++) {
    hash ^= value.charCodeAt(index);
    hash = Math.imul(hash, 0x01000193);
  }
  return hash >>> 0;
}

/**
 * Deterministic holdout split. Product mode keeps duplicate URLs together;
 * domain mode keeps every product from a domain on the same side of the split.
 * Rows without a stable grouping key are returned as unassigned and must not
 * be silently mixed into the holdout evaluation.
 */
export function splitStrategyLearningRecords<T extends StrategyLearningRecord>(
  records: T[],
  options: StrategyHoldoutOptions = {},
): StrategyHoldoutSplit<T> {
  const holdoutRate = options.holdoutRate ?? 0.2;
  const groupBy = options.groupBy ?? "product";
  const seed = String(options.seed ?? "scrapercreator-shadow-v1");

  if (!Number.isFinite(holdoutRate) || holdoutRate < 0.05 || holdoutRate > 0.5) {
    throw new Error("holdout_rate_out_of_range");
  }
  if (groupBy !== "product" && groupBy !== "domain") {
    throw new Error("unsupported_holdout_grouping");
  }

  const train: T[] = [];
  const holdout: T[] = [];
  const unassigned: T[] = [];
  const assignments = new Map<string, boolean>();
  const threshold = Math.floor(holdoutRate * 10_000);

  for (const record of records ?? []) {
    let groupingKey = "";
    if (groupBy === "domain") {
      const domain = normalizedDomain(record);
      if (domain !== "unknown") groupingKey = "domain:" + domain;
    } else {
      const url = normalizedUrl(record.url);
      if (url) groupingKey = "product:" + url;
      else if (record.id != null && String(record.id).trim()) {
        groupingKey = "id:" + String(record.id).trim();
      }
    }

    if (!groupingKey) {
      unassigned.push(record);
      continue;
    }

    let isHoldout = assignments.get(groupingKey);
    if (isHoldout === undefined) {
      isHoldout = stableHash(seed + "|" + groupBy + "|" + groupingKey) % 10_000 < threshold;
      assignments.set(groupingKey, isHoldout);
    }
    (isHoldout ? holdout : train).push(record);
  }

  let trainGroupCount = 0;
  let holdoutGroupCount = 0;
  for (const isHoldout of assignments.values()) {
    if (isHoldout) holdoutGroupCount++;
    else trainGroupCount++;
  }

  return {
    train,
    holdout,
    unassigned,
    holdout_rate: holdoutRate,
    group_by: groupBy,
    seed,
    assigned_group_count: assignments.size,
    train_group_count: trainGroupCount,
    holdout_group_count: holdoutGroupCount,
  };
}
export type StrategyHoldoutEvaluationRecommendation =
  | "insufficient_holdout_evidence"
  | "holdout_rejected"
  | "holdout_supported";

export interface StrategyHoldoutEvaluationOptions extends StrategyLearningOptions {
  /** Minimum absolute improvement over the legacy selected-method validity rate. */
  minImprovementOverLegacy?: number;
  /** Optional per-scope overrides for the independent holdout sample size. */
  minHoldoutAttempts?: Partial<Record<StrategyLearningScope, number>>;
  /** Optional per-scope overrides for independent holdout domain diversity. */
  minHoldoutDistinctDomains?: Partial<Record<StrategyLearningScope, number>>;
  /** Limit the evaluator to selected scopes when composing multiple splits. */
  scopes?: StrategyLearningScope[];
}

export interface StrategyHoldoutEvaluation {
  scope: StrategyLearningScope;
  scope_key: string;
  domain?: string;
  platform?: string;
  field: string;
  strategy_id: string;
  training_attempts: number;
  training_sampled_products: number;
  holdout_attempts: number;
  holdout_sampled_products: number;
  holdout_distinct_domains: number;
  holdout_valid_candidate_pages: number;
  holdout_corroborated_valid_pages: number;
  holdout_valid_candidate_page_rate: number;
  holdout_corroborated_valid_page_rate: number;
  holdout_corroborated_valid_wilson_lower_95: number;
  baseline_legacy_selected_valid_page_rate: number;
  /** Same-metric comparison: valid candidate pages minus legacy selected valid pages. */
  valid_candidate_improvement_over_legacy: number;
  /** Retained diagnostic: corroborated candidate pages minus legacy selected valid pages. */
  corroborated_improvement_over_legacy: number;
  recommendation: StrategyHoldoutEvaluationRecommendation;
  recommendation_reasons: string[];
  thresholds_used: StrategyLearningThresholds;
  min_holdout_attempts_used: number;
  min_holdout_distinct_domains_used: number;
  min_improvement_over_legacy_used: number;
}

/**
 * Evaluate only strategies that passed the training-data support gates.
 *
 * The caller must provide disjoint training and holdout records. For domain
 * profiles, split by product so the same domain exists on both sides. For
 * platform/global profiles, split by domain so the holdout contains unseen
 * stores. Corroboration is an evidence-quality proxy, not labelled ground
 * truth, so "holdout_supported" remains advisory and never changes precedence.
 */
export function evaluateStrategyLearningHoldout(
  trainingRecords: StrategyLearningRecord[],
  holdoutRecords: StrategyLearningRecord[],
  options: StrategyHoldoutEvaluationOptions = {},
): StrategyHoldoutEvaluation[] {
  const minImprovement = options.minImprovementOverLegacy ?? 0.02;
  if (!Number.isFinite(minImprovement) || minImprovement < 0 || minImprovement > 1) {
    throw new Error("invalid_min_improvement_over_legacy");
  }

  const training = aggregateStrategyLearningOutcomes(trainingRecords, options);
  const holdout = aggregateStrategyLearningOutcomes(holdoutRecords, options);
  const allowedScopes = options.scopes ? new Set(options.scopes) : null;
  const evaluations: StrategyHoldoutEvaluation[] = [];

  for (const candidate of training.groups) {
    if (candidate.recommendation !== "candidate_for_holdout") continue;
    if (allowedScopes && !allowedScopes.has(candidate.scope)) continue;

    const heldOut = holdout.groups.find((item) =>
      item.scope === candidate.scope &&
      item.scope_key === candidate.scope_key &&
      item.field === candidate.field &&
      item.strategy_id === candidate.strategy_id
    );

    const holdoutAttempts = heldOut?.attempts ?? 0;
    const holdoutProducts = heldOut?.sampled_products ?? 0;
    const holdoutDomains = heldOut?.distinct_domains ?? 0;
    const validPageRate = heldOut?.valid_candidate_page_rate ?? 0;
    const corroboratedPageRate = heldOut?.corroborated_valid_page_rate ?? 0;
    const wilsonLower = heldOut?.corroborated_valid_wilson_lower_95 ?? 0;
    const legacySelectedValidRate = heldOut?.legacy_selected_valid_page_rate ?? 0;
    // Compare like with like for promotion: both rates measure valid product-page
    // candidates. Corroboration remains an independent quality gate below.
    const validCandidateImprovement = Math.round((validPageRate - legacySelectedValidRate) * 10_000) / 10_000;
    // Keep the stricter corroboration-vs-baseline diagnostic for observability,
    // but do not use this mixed metric as the promotion improvement test.
    const corroboratedImprovement = Math.round((corroboratedPageRate - legacySelectedValidRate) * 10_000) / 10_000;

    const minHoldoutAttempts = options.minHoldoutAttempts?.[candidate.scope] ??
      Math.max(8, Math.ceil(candidate.thresholds_used.minAttempts * 0.2));
    const minHoldoutDomains = options.minHoldoutDistinctDomains?.[candidate.scope] ??
      (candidate.scope === "domain"
        ? 1
        : Math.max(2, Math.ceil(candidate.thresholds_used.minDistinctDomains * 0.5)));

    if (!Number.isInteger(minHoldoutAttempts) || minHoldoutAttempts < 1) {
      throw new Error("invalid_min_holdout_attempts");
    }
    if (!Number.isInteger(minHoldoutDomains) || minHoldoutDomains < 1) {
      throw new Error("invalid_min_holdout_distinct_domains");
    }

    const supportReasons: string[] = [];
    const qualityReasons: string[] = [];
    if (holdoutAttempts < minHoldoutAttempts) {
      supportReasons.push("minimum_holdout_attempts_not_met");
    }
    if (holdoutDomains < minHoldoutDomains) {
      supportReasons.push("minimum_holdout_domain_diversity_not_met");
    }

    if (validPageRate < candidate.thresholds_used.minValidCandidatePageRate) {
      qualityReasons.push("holdout_valid_candidate_rate_below_threshold");
    }
    if (corroboratedPageRate < candidate.thresholds_used.minCorroboratedValidPageRate) {
      qualityReasons.push("holdout_corroborated_valid_rate_below_threshold");
    }
    if (wilsonLower < candidate.thresholds_used.minWilsonLowerBound) {
      qualityReasons.push("holdout_wilson_lower_bound_below_threshold");
    }
    if (validCandidateImprovement < minImprovement) {
      qualityReasons.push("holdout_did_not_improve_over_legacy");
    }

    let recommendation: StrategyHoldoutEvaluationRecommendation;
    let reasons: string[];
    if (supportReasons.length) {
      recommendation = "insufficient_holdout_evidence";
      reasons = [...supportReasons, ...qualityReasons];
    } else if (qualityReasons.length) {
      recommendation = "holdout_rejected";
      reasons = qualityReasons;
    } else {
      recommendation = "holdout_supported";
      reasons = ["holdout_quality_and_legacy_improvement_passed"];
    }

    evaluations.push({
      scope: candidate.scope,
      scope_key: candidate.scope_key,
      ...(candidate.domain ? { domain: candidate.domain } : {}),
      ...(candidate.platform ? { platform: candidate.platform } : {}),
      field: candidate.field,
      strategy_id: candidate.strategy_id,
      training_attempts: candidate.attempts,
      training_sampled_products: candidate.sampled_products,
      holdout_attempts: holdoutAttempts,
      holdout_sampled_products: holdoutProducts,
      holdout_distinct_domains: holdoutDomains,
      holdout_valid_candidate_pages: heldOut?.valid_candidate_pages ?? 0,
      holdout_corroborated_valid_pages: heldOut?.corroborated_valid_pages ?? 0,
      holdout_valid_candidate_page_rate: validPageRate,
      holdout_corroborated_valid_page_rate: corroboratedPageRate,
      holdout_corroborated_valid_wilson_lower_95: wilsonLower,
      baseline_legacy_selected_valid_page_rate: legacySelectedValidRate,
      valid_candidate_improvement_over_legacy: validCandidateImprovement,
      corroborated_improvement_over_legacy: corroboratedImprovement,
      recommendation,
      recommendation_reasons: reasons,
      thresholds_used: candidate.thresholds_used,
      min_holdout_attempts_used: minHoldoutAttempts,
      min_holdout_distinct_domains_used: minHoldoutDomains,
      min_improvement_over_legacy_used: minImprovement,
    });
  }

  const scopeOrder: Record<StrategyLearningScope, number> = { global: 0, platform: 1, domain: 2 };
  evaluations.sort((a, b) =>
    scopeOrder[a.scope] - scopeOrder[b.scope] ||
    a.field.localeCompare(b.field) ||
    a.scope_key.localeCompare(b.scope_key) ||
    a.strategy_id.localeCompare(b.strategy_id)
  );
  return evaluations;
}

export interface StrategyLearningBenchmarkOptions extends StrategyHoldoutEvaluationOptions {
  holdoutRate?: number;
  seed?: string;
}

export interface StrategyLearningBenchmarkSummary {
  version: 1;
  input_record_count: number;
  evaluations: StrategyHoldoutEvaluation[];
  domain_product_split: {
    group_by: "product";
    holdout_rate: number;
    seed: string;
    train_record_count: number;
    holdout_record_count: number;
    unassigned_record_count: number;
    train_group_count: number;
    holdout_group_count: number;
  };
  cross_domain_split: {
    group_by: "domain";
    holdout_rate: number;
    seed: string;
    train_record_count: number;
    holdout_record_count: number;
    unassigned_record_count: number;
    train_group_count: number;
    holdout_group_count: number;
  };
}

/**
 * Run leakage-aware evaluation at the two learning levels:
 * - domain strategies are tested on different products from the same domain;
 * - platform/global strategies are tested on domains excluded from training.
 */
export function evaluateStrategyLearningBenchmark(
  records: StrategyLearningRecord[],
  options: StrategyLearningBenchmarkOptions = {},
): StrategyLearningBenchmarkSummary {
  const holdoutRate = options.holdoutRate ?? 0.2;
  const seed = String(options.seed ?? "scrapercreator-holdout-benchmark-v1");
  const domainProductSplit = splitStrategyLearningRecords(records, {
    groupBy: "product",
    holdoutRate,
    seed: seed + "|domain-product",
  });
  const crossDomainSplit = splitStrategyLearningRecords(records, {
    groupBy: "domain",
    holdoutRate,
    seed: seed + "|cross-domain",
  });

  const domainEvaluations = evaluateStrategyLearningHoldout(
    domainProductSplit.train,
    domainProductSplit.holdout,
    { ...options, scopes: ["domain"] },
  );
  const crossDomainEvaluations = evaluateStrategyLearningHoldout(
    crossDomainSplit.train,
    crossDomainSplit.holdout,
    { ...options, scopes: ["platform", "global"] },
  );

  return {
    version: 1,
    input_record_count: Array.isArray(records) ? records.length : 0,
    evaluations: [...domainEvaluations, ...crossDomainEvaluations],
    domain_product_split: {
      group_by: "product",
      holdout_rate: domainProductSplit.holdout_rate,
      seed: domainProductSplit.seed,
      train_record_count: domainProductSplit.train.length,
      holdout_record_count: domainProductSplit.holdout.length,
      unassigned_record_count: domainProductSplit.unassigned.length,
      train_group_count: domainProductSplit.train_group_count,
      holdout_group_count: domainProductSplit.holdout_group_count,
    },
    cross_domain_split: {
      group_by: "domain",
      holdout_rate: crossDomainSplit.holdout_rate,
      seed: crossDomainSplit.seed,
      train_record_count: crossDomainSplit.train.length,
      holdout_record_count: crossDomainSplit.holdout.length,
      unassigned_record_count: crossDomainSplit.unassigned.length,
      train_group_count: crossDomainSplit.train_group_count,
      holdout_group_count: crossDomainSplit.holdout_group_count,
    },
  };
}
