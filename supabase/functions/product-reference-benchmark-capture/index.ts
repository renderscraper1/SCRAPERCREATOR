import { robotsPolicyForUrl, type RobotsPolicyDecision } from "../_shared/robots-policy.ts";
import { readLimitedResponseBody } from "../_shared/fetch-diagnostics.ts";
import { visitTimeRetryAfterSeconds } from "../_shared/visit-time-policy.ts";
import { validateUrl } from "../universal-product-extractor/extraction-core.ts";
import {
  contentSignalRestrictions,
  hostBelongsToRootDomain,
  isSafeProductRedirect,
  minimumOriginIntervalMs,
  normalizedHost,
} from "./capture-policy.ts";

type Dict = Record<string, any>;
export type CaptureStatus = "captured" | "blocked" | "failed" | "indeterminate";
export type RobotsStatus = "allowed" | "disallowed" | "unknown";

export type CaptureJob = {
  page_id: string;
  manifest_id: string;
  reference_url: string;
  root_domain: string;
  partition_name: string;
  reference_gtin: string | null;
  product_family_key: string | null;
  variant_key: string | null;
  variant_review_status: string;
  lease_token: string;
  lease_expires_at: string;
  capture_attempts: number;
  page_capture_metadata: Dict;
};

export type CaptureOutcome = {
  status: CaptureStatus;
  robotsStatus: RobotsStatus;
  finalUrl: string | null;
  httpStatus: number | null;
  pageSha256: string | null;
  errorCode: string | null;
  retryAfterSeconds: number;
  resumeUrl: string | null;
  metadata: Dict;
};

const VERSION = "1.0.0";
const ROBOTS_USER_AGENT = "UniversalProductExtractor";
const EXTRACTOR_USER_AGENT =
  "Mozilla/5.0 (compatible; UniversalProductExtractor/1.0; +https://supabase.com)";
const MAX_PAGE_BYTES = 2_500_000;
const FETCH_TIMEOUT_MS = 12_000;
const MAX_REDIRECTS = 4;
const MAX_BATCH_SIZE = 5;
const DEFAULT_RETRY_SECONDS = 300;
const CORS_HEADERS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, apikey, content-type, x-worker-token",
  "Access-Control-Allow-Methods": "GET, POST, OPTIONS",
};

export class CaptureError extends Error {
  readonly captureStatus: Exclude<CaptureStatus, "captured">;
  readonly robotsStatus: RobotsStatus;
  readonly retryAfterSeconds: number;
  readonly httpStatus: number | null;
  readonly resumeUrl: string | null;
  readonly policyObservations: Dict[];

  constructor(
    code: string,
    captureStatus: Exclude<CaptureStatus, "captured">,
    robotsStatus: RobotsStatus = "unknown",
    retryAfterSeconds = 0,
    httpStatus: number | null = null,
    resumeUrl: string | null = null,
    policyObservations: Dict[] = [],
  ) {
    super(code);
    this.name = "CaptureError";
    this.captureStatus = captureStatus;
    this.robotsStatus = robotsStatus;
    this.retryAfterSeconds = retryAfterSeconds;
    this.httpStatus = httpStatus;
    this.resumeUrl = resumeUrl;
    this.policyObservations = policyObservations;
  }
}

function json(data: unknown, status = 200): Response {
  return new Response(JSON.stringify(data), {
    status,
    headers: { ...CORS_HEADERS, "Content-Type": "application/json; charset=utf-8" },
  });
}

function env(name: string): string {
  return (Deno.env.get(name) || "").trim();
}

function parseKeyBag(raw: string): string {
  try {
    const parsed = JSON.parse(raw);
    if (typeof parsed === "string") return parsed;
    if (parsed && typeof parsed === "object") {
      const value = parsed.default || Object.values(parsed)[0];
      return typeof value === "string" ? value : "";
    }
  } catch { /* single secret or legacy bag */ }
  return "";
}

function serviceKey(): string {
  return env("SUPABASE_SECRET_KEY") ||
    env("SUPABASE_SERVICE_ROLE_KEY") ||
    parseKeyBag(env("SUPABASE_SECRET_KEYS"));
}

async function dbFetch(path: string, options: RequestInit = {}): Promise<Response> {
  const base = env("SUPABASE_URL").replace(/\/$/, "");
  const key = serviceKey();
  if (!base || !key) throw new Error("benchmark_capture_supabase_credentials_missing");
  const headers = new Headers(options.headers || {});
  headers.set("apikey", key);
  headers.set("Authorization", "Bearer " + key);
  headers.set("Content-Type", "application/json");
  return await fetch(base + "/rest/v1/" + path, { ...options, headers });
}

async function rpc(name: string, args: Dict = {}): Promise<any> {
  const response = await dbFetch("rpc/" + name, {
    method: "POST",
    body: JSON.stringify(args),
  });
  if (!response.ok) throw new Error(name + "_failed_" + response.status);
  return await response.json();
}

async function isAuthorizedWorker(req: Request): Promise<boolean> {
  const token = req.headers.get("x-worker-token") || "";
  if (!token) return false;
  try {
    const response = await dbFetch("rpc/verify_extractor_worker_token", {
      method: "POST",
      body: JSON.stringify({ p_token: token }),
    });
    return response.ok && (await response.json()) === true;
  } catch {
    return false;
  }
}

function retryAfterSeconds(header: string | null): number {
  if (!header) return DEFAULT_RETRY_SECONDS;
  const numeric = Number(header.trim());
  if (Number.isFinite(numeric) && numeric > 0) {
    return Math.max(1, Math.min(86_400, Math.ceil(numeric)));
  }
  const date = Date.parse(header);
  if (Number.isFinite(date)) {
    return Math.max(1, Math.min(86_400, Math.ceil((date - Date.now()) / 1_000)));
  }
  return DEFAULT_RETRY_SECONDS;
}

function isAcceptedContentType(contentType: string): boolean {
  return /^(text\/html|application\/xhtml\+xml|application\/json|[a-z0-9.+-]+\/[a-z0-9.+-]+\+json)(?:\s*;|$)/i
    .test(contentType.trim());
}

function sanitizeErrorCode(value: string): string {
  return value.toLowerCase().replace(/[^a-z0-9_]+/g, "_").slice(0, 64) ||
    "unexpected_error";
}

async function sha256Hex(bytes: Uint8Array): Promise<string> {
  const digestInput = Uint8Array.from(bytes).buffer as ArrayBuffer;
  const digest = await crypto.subtle.digest("SHA-256", digestInput);
  return [...new Uint8Array(digest)]
    .map((byte) => byte.toString(16).padStart(2, "0"))
    .join("");
}

export function makeResultMetadata(
  job: CaptureJob,
  outcome: Omit<CaptureOutcome, "metadata">,
  policyObservations: Dict[],
  startedAt: number,
): Dict {
  const previousCapture = job.page_capture_metadata?.benchmark_capture || {};
  const storedSignals = job.page_capture_metadata?.robots_audit?.content_signals;
  const previousSignals = previousCapture.content_signals_observed;
  const signals = [...new Set([
    ...(Array.isArray(storedSignals) ? storedSignals : []),
    ...(Array.isArray(previousSignals) ? previousSignals : []),
    ...policyObservations.flatMap((item) =>
      Array.isArray(item.content_signals) ? item.content_signals as string[] : []
    ),
  ].filter((value): value is string => typeof value === 'string').map((value) => value.slice(0, 64)))].slice(0, 8);
  const restrictions = contentSignalRestrictions(signals);
  const routeReview = job.page_capture_metadata?.product_page_url_review || {};
  const aiTrainNo = restrictions.aiTrainNo || previousCapture.ai_train_no === true;
  const aiInputNo = restrictions.aiInputNo || previousCapture.ai_input_no === true;
  const evaluationOnly = job.partition_name === "holdout" ||
    restrictions.evaluationOnly ||
    routeReview.evaluation_only === true ||
    previousCapture.evaluation_only === true ||
    aiTrainNo || aiInputNo;
  const referenceOnly = restrictions.referenceOnly || previousCapture.reference_only_signal === true;
  return {
    worker: "product-reference-benchmark-capture",
    worker_version: VERSION,
    capture_role: "benchmark_reference_only",
    training_ingestion: "prohibited",
    evaluation_only: evaluationOnly,
    ai_train_no: aiTrainNo,
    ai_input_no: aiInputNo,
    reference_only_signal: referenceOnly,
    content_signals_observed: signals,
    attempted_at: new Date(startedAt).toISOString(),
    duration_ms: Math.max(0, Math.min(60_000, Date.now() - startedAt)),
    final_url: outcome.finalUrl,
    http_status: outcome.httpStatus,
    page_bytes: null,
    page_sha256: outcome.pageSha256,
    error_code: outcome.errorCode,
    retry_after_seconds: outcome.retryAfterSeconds,
    resume_url: outcome.resumeUrl,
    robots_policy_observations: policyObservations,
    html_retained: false,
    body_retained: false,
    product_extractions_written: false,
    source_partition: job.partition_name,
    source_gtin_identity_only: job.reference_gtin !== null,
    family_variant_review_status: job.variant_review_status || null,
  };
}

export type CaptureFetchDependencies = {
  robotsPolicy: typeof robotsPolicyForUrl;
  visitTimeRetryAfterSeconds: typeof visitTimeRetryAfterSeconds;
  reserveOriginRequest: (args: Dict) => Promise<Dict>;
  fetchPage: typeof fetch;
  maxPageBytes: number;
  fetchTimeoutMs: number;
};

const defaultCaptureFetchDependencies: CaptureFetchDependencies = {
  robotsPolicy: robotsPolicyForUrl,
  visitTimeRetryAfterSeconds,
  reserveOriginRequest: (args) => rpc("reserve_scraper_cluster_origin_request", {
    ...args,
    p_shard_id: env("SCRAPER_CLUSTER_SHARD_ID") || null,
  }),
  fetchPage: (input, init) => fetch(input, init),
  maxPageBytes: MAX_PAGE_BYTES,
  fetchTimeoutMs: FETCH_TIMEOUT_MS,
};

export async function fetchReferencePage(
  job: CaptureJob,
  startedAt: number,
  dependencies: CaptureFetchDependencies = defaultCaptureFetchDependencies,
): Promise<CaptureOutcome> {
  let initialUrl: URL;
  try {
    initialUrl = validateUrl(String(job.reference_url || ""));
  } catch (error) {
    throw new CaptureError(
      sanitizeErrorCode(error instanceof Error ? error.message : "invalid_url"),
      "blocked",
    );
  }

  const rootDomain = normalizedHost(String(job.root_domain || ""));
  if (!rootDomain || !hostBelongsToRootDomain(initialUrl.hostname, rootDomain)) {
    throw new CaptureError("reference_domain_mismatch", "indeterminate");
  }

  let current = initialUrl;
  const storedResumeUrl = job.page_capture_metadata?.benchmark_capture?.resume_url;
  if (typeof storedResumeUrl === "string" && storedResumeUrl.length > 0) {
    try {
      current = validateUrl(storedResumeUrl, initialUrl);
    } catch {
      throw new CaptureError("stored_resume_url_invalid", "indeterminate");
    }
    if (!isSafeProductRedirect(initialUrl, current, rootDomain)) {
      throw new CaptureError("stored_resume_url_out_of_scope", "indeterminate");
    }
  }

  const policyObservations: Dict[] = [];

  for (let hop = 0; hop <= MAX_REDIRECTS; hop++) {
    if (!hostBelongsToRootDomain(current.hostname, rootDomain) ||
        normalizedHost(current.hostname) !== normalizedHost(initialUrl.hostname)) {
      throw new CaptureError("cross_domain_redirect", "blocked", "allowed", 0, null, null, policyObservations);
    }

    let policy: RobotsPolicyDecision;
    try {
      policy = await dependencies.robotsPolicy(current, ROBOTS_USER_AGENT);
    } catch {
      throw new CaptureError("robots_unavailable", "failed", "unknown", 1_800, null, current.toString(), policyObservations);
    }
    policyObservations.push({
      host: normalizedHost(current.hostname),
      robots_allowed: policy.allowed,
      crawl_delay_seconds: policy.crawlDelaySeconds,
      request_rate: policy.requestRate,
      visit_times: policy.visitTimes.slice(0, 6).map((value) => value.slice(0, 32)),
      content_signals: policy.contentSignals.slice(0, 8).map((value) => value.slice(0, 64)),
    });
    if (!policy.allowed) {
      throw new CaptureError("robots_disallowed", "blocked", "disallowed", 0, null, null, policyObservations);
    }

    let visitRetrySeconds: number;
    try {
      visitRetrySeconds = dependencies.visitTimeRetryAfterSeconds(policy.visitTimes, new Date());
    } catch {
      throw new CaptureError("robots_visit_time_invalid", "blocked", "allowed", 0, null, null, policyObservations);
    }
    if (visitRetrySeconds > 0) {
      throw new CaptureError(
        "visit_time_window_closed",
        "failed",
        "allowed",
        visitRetrySeconds,
        null,
        current.toString(),
        policyObservations,
      );
    }

    let minimumIntervalMs: number;
    try {
      minimumIntervalMs = minimumOriginIntervalMs(policy);
    } catch (error) {
      throw new CaptureError(
        sanitizeErrorCode(error instanceof Error ? error.message : "robots_pacing_invalid"),
        "blocked",
        "allowed",
        0,
        null,
        null,
        policyObservations,
      );
    }

    let budget: Dict;
    try {
      budget = await dependencies.reserveOriginRequest({
        p_domain: rootDomain,
        p_min_interval_ms: minimumIntervalMs,
        p_policy_metadata: {
          consumer: "product-reference-benchmark-capture",
          url_host: normalizedHost(current.hostname),
          crawl_delay_seconds: policy.crawlDelaySeconds,
          request_rate: policy.requestRate,
          visit_times: policy.visitTimes,
        },
      });
    } catch {
      throw new CaptureError(
        "origin_budget_unavailable",
        "failed",
        "allowed",
        DEFAULT_RETRY_SECONDS,
        null,
        current.toString(),
        policyObservations,
      );
    }

    const currentObservation = policyObservations[policyObservations.length - 1];
    currentObservation.minimum_interval_ms = minimumIntervalMs;
    currentObservation.origin_budget_granted = budget?.granted === true;

    if (budget?.granted !== true) {
      const retry = Math.max(1, Math.min(
        86_400,
        Math.ceil(Number(budget?.retry_after_ms || 1_000) / 1_000),
      ));
      throw new CaptureError("origin_rate_limited", "failed", "allowed", retry, null, current.toString(), policyObservations);
    }

    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), dependencies.fetchTimeoutMs);
    let response: Response;
    try {
      response = await dependencies.fetchPage(current.toString(), {
        method: "GET",
        redirect: "manual",
        signal: controller.signal,
        headers: {
          "Accept": "text/html,application/xhtml+xml,application/json;q=0.9,*/*;q=0.7",
          "Accept-Language": "es-AR,es;q=0.9,en;q=0.7",
          "User-Agent": EXTRACTOR_USER_AGENT,
        },
      });
    } catch (error) {
      clearTimeout(timer);
      throw new CaptureError(
        error instanceof Error && error.name === "AbortError"
          ? "fetch_timeout"
          : "fetch_failed",
        "failed",
        "allowed",
        DEFAULT_RETRY_SECONDS,
        null,
        current.toString(),
        policyObservations,
      );
    }

    if ([301, 302, 303, 307, 308].includes(response.status)) {
      const location = response.headers.get("location");
      clearTimeout(timer);
      try { await response.body?.cancel(); } catch { /* redirect body is not used */ }
      if (!location || hop === MAX_REDIRECTS) {
        throw new CaptureError("redirect_limit", "blocked", "allowed", 0, response.status, null, policyObservations);
      }

      let next: URL;
      try {
        next = validateUrl(location, current);
      } catch (error) {
        throw new CaptureError(
          sanitizeErrorCode(error instanceof Error ? error.message : "invalid_redirect"),
          "blocked",
          "allowed",
          0,
          response.status,
          null,
          policyObservations,
        );
      }
      if (!isSafeProductRedirect(current, next, rootDomain)) {
        throw new CaptureError(
          "cross_domain_redirect",
          "blocked",
          "allowed",
          0,
          response.status,
          null,
          policyObservations,
        );
      }
      if (next.pathname === "/" && initialUrl.pathname !== "/") {
        throw new CaptureError("redirected_to_homepage", "indeterminate", "allowed", 0, response.status, null, policyObservations);
      }
      current = next;
      continue;
    }

    if (!response.ok) {
      const httpStatus = response.status;
      const retry = retryAfterSeconds(response.headers.get("retry-after"));
      clearTimeout(timer);
      try { await response.body?.cancel(); } catch { /* error body is not used */ }
      if ([408, 425, 429].includes(httpStatus) || httpStatus >= 500) {
        throw new CaptureError("http_" + httpStatus, "failed", "allowed", retry, httpStatus, current.toString(), policyObservations);
      }
      if ([404, 410].includes(httpStatus)) {
        throw new CaptureError("http_" + httpStatus, "indeterminate", "allowed", 0, httpStatus, null, policyObservations);
      }
      throw new CaptureError("http_" + httpStatus, "blocked", "allowed", 0, httpStatus, null, policyObservations);
    }

    const contentType = response.headers.get("content-type") || "";
    if (!isAcceptedContentType(contentType)) {
      clearTimeout(timer);
      try { await response.body?.cancel(); } catch { /* unsupported body is not retained */ }
      throw new CaptureError("unsupported_content_type", "indeterminate", "allowed", 0, response.status, null, policyObservations);
    }
    if (!response.body) {
      clearTimeout(timer);
      throw new CaptureError("empty_response", "indeterminate", "allowed", 0, response.status, null, policyObservations);
    }

    let bytes: Uint8Array;
    try {
      bytes = await readLimitedResponseBody(response.body, dependencies.maxPageBytes, controller.signal);
    } catch (error) {
      const code = sanitizeErrorCode(error instanceof Error ? error.message : "fetch_body_failed");
      clearTimeout(timer);
      if (code === "page_too_large") {
        throw new CaptureError(code, "blocked", "allowed", 0, response.status, null, policyObservations);
      }
      throw new CaptureError(code, "failed", "allowed", DEFAULT_RETRY_SECONDS, response.status, current.toString(), policyObservations);
    } finally {
      clearTimeout(timer);
    }

    if (!bytes.byteLength) {
      throw new CaptureError(
        "empty_response",
        "indeterminate",
        "allowed",
        0,
        response.status,
        null,
        policyObservations,
      );
    }

    let pageSha256: string;
    try {
      pageSha256 = await sha256Hex(bytes);
    } catch {
      throw new CaptureError(
        "sha256_failed",
        "failed",
        "allowed",
        DEFAULT_RETRY_SECONDS,
        response.status,
        current.toString(),
        policyObservations,
      );
    }
    const base = {
      status: "captured" as const,
      robotsStatus: "allowed" as const,
      finalUrl: current.toString(),
      httpStatus: response.status,
      pageSha256,
      errorCode: null,
      retryAfterSeconds: 0,
      resumeUrl: null,
    };
    const metadata = makeResultMetadata(job, base, policyObservations, startedAt);
    metadata.page_bytes = bytes.byteLength;
    metadata.content_type = contentType.split(";")[0].trim().toLowerCase();
    metadata.redirect_hops = hop;
    return { ...base, metadata };
  }

  throw new CaptureError("redirect_limit", "blocked", "allowed", 0, null, null, policyObservations);
}

async function persistOutcome(job: CaptureJob, outcome: CaptureOutcome): Promise<any> {
  return await rpc("record_product_reference_benchmark_capture_result", {
    p_page_id: job.page_id,
    p_lease_token: job.lease_token,
    p_capture_status: outcome.status,
    p_robots_status: outcome.robotsStatus,
    p_final_url: outcome.finalUrl,
    p_http_status: outcome.httpStatus,
    p_page_sha256: outcome.pageSha256,
    p_error_code: outcome.errorCode,
    p_retry_after_seconds: outcome.retryAfterSeconds,
    p_result_metadata: outcome.metadata,
  });
}

async function collectOne(job: CaptureJob): Promise<Dict> {
  const startedAt = Date.now();
  try {
    const outcome = await fetchReferencePage(job, startedAt);
    const persisted = await persistOutcome(job, outcome);
    return {
      page_id: job.page_id,
      partition: job.partition_name,
      domain: job.root_domain,
      status: persisted?.capture_status || "captured",
      http_status: outcome.httpStatus,
      page_sha256: outcome.pageSha256,
      html_retained: false,
      training_ingestion: "prohibited",
    };
  } catch (error) {
    const captureError = error instanceof CaptureError
      ? error
      : new CaptureError(
        sanitizeErrorCode(error instanceof Error ? error.message : "unexpected_error"),
        "failed",
        "unknown",
        DEFAULT_RETRY_SECONDS,
      );
    const outcomeWithoutMetadata = {
      status: captureError.captureStatus,
      robotsStatus: captureError.robotsStatus,
      finalUrl: null,
      httpStatus: captureError.httpStatus,
      pageSha256: null,
      errorCode: sanitizeErrorCode(captureError.message),
      retryAfterSeconds: captureError.retryAfterSeconds,
      resumeUrl: captureError.resumeUrl ??
        (typeof job.page_capture_metadata?.benchmark_capture?.resume_url === "string"
          ? job.page_capture_metadata.benchmark_capture.resume_url
          : null),
    };
    const metadata = makeResultMetadata(job, outcomeWithoutMetadata, captureError.policyObservations, startedAt);
    const outcome: CaptureOutcome = { ...outcomeWithoutMetadata, metadata };
    const persisted = await persistOutcome(job, outcome);
    return {
      page_id: job.page_id,
      partition: job.partition_name,
      domain: job.root_domain,
      status: persisted?.capture_status || outcome.status,
      error_code: outcome.errorCode,
      retry_after_seconds: outcome.retryAfterSeconds,
      robots_status: outcome.robotsStatus,
      html_retained: false,
    };
  }
}

async function collectBatch(batchSize: number): Promise<Dict> {
  const workerId = env("BENCHMARK_CAPTURE_WORKER_ID") || "coordinator";
  const claimed = await rpc("claim_product_reference_benchmark_capture_jobs", {
    p_batch_size: batchSize,
    p_lease_seconds: 600,
    p_worker_id: workerId,
    p_shard_id: env("SCRAPER_CLUSTER_SHARD_ID") || null,
  });
  if (!Array.isArray(claimed)) throw new Error("benchmark_capture_claim_invalid_response");

  const results: Dict[] = [];
  for (let index = 0; index < claimed.length; index++) {
    if (index > 0) await new Promise((resolve) => setTimeout(resolve, 1_000));
    results.push(await collectOne(claimed[index] as CaptureJob));
  }

  return {
    claimed: claimed.length,
    results,
    status: await rpc("get_product_reference_benchmark_capture_status"),
    safeguards: {
      dedicated_benchmark_table_only: true,
      robots_rechecked_on_every_redirect_hop: true,
      cross_domain_redirects_blocked: true,
      visit_time_utc_enforced: true,
      shared_origin_budget_enforced: true,
      max_html_bytes_in_memory: MAX_PAGE_BYTES,
      fetch_timeout_ms_per_hop: FETCH_TIMEOUT_MS,
      sha256_over_raw_response_bytes: true,
      html_retained: false,
      product_extractions_written: false,
      normal_extraction_queues_touched: false,
      ai_train_no_evaluation_only: true,
      training_ingestion: "prohibited",
      one_url_per_domain_per_batch: true,
      max_batch_size: MAX_BATCH_SIZE,
      on_demand_only: true,
    },
  };
}

if (import.meta.main) {
Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS_HEADERS });
  if (req.method === "GET") {
    return json({
      service: "product-reference-benchmark-capture",
      version: VERSION,
      actions: ["collect", "status"],
      worker_only: true,
      on_demand_only: true,
    });
  }
  if (req.method !== "POST") return json({ error: "method_not_allowed" }, 405);
  if (!(await isAuthorizedWorker(req))) return json({ error: "worker_only" }, 403);

  let body: Dict;
  try {
    const raw = await req.text();
    if (raw.length > 8_000) return json({ error: "request_too_large" }, 413);
    body = JSON.parse(raw);
    if (!body || typeof body !== "object" || Array.isArray(body)) {
      return json({ error: "json_object_required" }, 400);
    }
  } catch {
    return json({ error: "invalid_json" }, 400);
  }

  const action = String(body.action || "status");
  try {
    if (action === "status") {
      return json(await rpc("get_product_reference_benchmark_capture_status"));
    }
    if (action === "collect") {
      const batchSize = Number(body.batch_size ?? 3);
      if (!Number.isInteger(batchSize) || batchSize < 1 || batchSize > MAX_BATCH_SIZE) {
        return json({ error: "benchmark_capture_batch_size_out_of_range" }, 400);
      }
      return json(await collectBatch(batchSize));
    }
    return json({ error: "unknown_action" }, 400);
  } catch (error) {
    const code = error instanceof Error ? error.message : "unexpected_error";
    return json({ error: code }, 502);
  }
});
}
