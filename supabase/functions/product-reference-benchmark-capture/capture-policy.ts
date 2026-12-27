import type { RobotsPolicyDecision } from "../_shared/robots-policy.ts";
import { visitTimeRetryAfterSeconds } from "../_shared/visit-time-policy.ts";

export type BenchmarkRouteCandidate = {
  robots_status: string;
  capture_status: string;
  variant_review_status: string;
  capture_metadata: Record<string, unknown>;
};

export function normalizedHost(host: string): string {
  return host.toLowerCase().replace(/^www\./, "").replace(/\.$/, "");
}

export function hostBelongsToRootDomain(host: string, rootDomain: string): boolean {
  const normalized = normalizedHost(host);
  const root = normalizedHost(rootDomain);
  return normalized === root || normalized.endsWith("." + root);
}

/** Only the same host (including its canonical www alias) may receive a redirect. */
export function isSafeProductRedirect(
  current: URL,
  next: URL,
  rootDomain: string,
): boolean {
  if (!["http:", "https:"].includes(next.protocol)) return false;
  if (current.protocol === "https:" && next.protocol !== "https:") return false;
  if (next.username || next.password || current.port !== next.port) return false;
  if (!hostBelongsToRootDomain(current.hostname, rootDomain) ||
      !hostBelongsToRootDomain(next.hostname, rootDomain)) return false;
  return normalizedHost(current.hostname) === normalizedHost(next.hostname);
}

/** Conservative maximum of the default gap, Crawl-delay and Request-rate. */
export function minimumOriginIntervalMs(
  policy: Pick<RobotsPolicyDecision, "crawlDelaySeconds" | "requestRate">,
): number {
  const intervals = [1_000];

  if (policy.crawlDelaySeconds !== null) {
    if (!Number.isFinite(policy.crawlDelaySeconds) ||
        policy.crawlDelaySeconds < 0 ||
        policy.crawlDelaySeconds > 86_400) {
      throw new Error("robots_crawl_delay_invalid");
    }
    intervals.push(Math.ceil(policy.crawlDelaySeconds * 1_000));
  }

  if (policy.requestRate !== null) {
    const { requests, seconds } = policy.requestRate;
    if (!Number.isFinite(requests) || !Number.isFinite(seconds) ||
        requests < 1 || seconds <= 0 || seconds > 86_400) {
      throw new Error("robots_request_rate_invalid");
    }
    intervals.push(Math.ceil((seconds / requests) * 1_000));
  }

  const interval = Math.max(...intervals);
  if (interval > 86_400_000) throw new Error("robots_pacing_interval_out_of_range");
  return interval;
}

export function captureScheduleRetryAfterSeconds(
  policy: Pick<RobotsPolicyDecision, "visitTimes">,
  now: Date = new Date(),
): number {
  return visitTimeRetryAfterSeconds(policy.visitTimes, now);
}

export function contentSignalRestrictions(signals: readonly string[]) {
  const normalized = signals.map((signal) => signal.trim().toLowerCase());
  const aiTrainNo = normalized.includes("ai-train=no");
  const aiInputNo = normalized.includes("ai-input=no");
  const referenceOnly = normalized.includes("use=reference");
  return {
    aiTrainNo,
    aiInputNo,
    referenceOnly,
    evaluationOnly: aiTrainNo || aiInputNo,
    trainingIngestion: "prohibited" as const,
  };
}

/** Mirror the database claim contract for deterministic policy tests. */
export function isEligibleBenchmarkRoute(candidate: BenchmarkRouteCandidate): boolean {
  const metadata = candidate.capture_metadata || {};
  const productReview = metadata.product_page_url_review as Record<string, unknown> | undefined;
  const typeReview = metadata.url_type_review as Record<string, unknown> | undefined;
  return candidate.robots_status === "allowed" &&
    ["pending", "failed"].includes(candidate.capture_status) &&
    candidate.variant_review_status !== "ambiguous" &&
    productReview?.classification === "confirmed_product_detail" &&
    typeReview?.classification === "confirmed_product_detail";
}
