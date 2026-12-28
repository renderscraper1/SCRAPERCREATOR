import { hasExplicitAiInputPermission, robotsPolicyForUrl } from "../_shared/robots-policy.ts";
import { visitTimeRetryAfterSeconds } from "../_shared/visit-time-policy.ts";
import { emptyResponseErrorCode, isEmptyResponseErrorCode, readLimitedResponseBody } from "../_shared/fetch-diagnostics.ts";
import { buildEvidenceAwareEnrichmentContext, estimateGeminiInputTokenReservation, missingProductFields } from "../_shared/enrichment-planning.ts";
import { shouldWriteExtractionRun, type ExtractionRunOrigin } from "../_shared/extraction-run-policy.ts";
import { buildStrategyLearningReport } from "../_shared/strategy-learning-report.ts";
import { classifyGeminiFailure, nextGeminiDailyReset, parseGeminiCredentials, projectGeminiQuotaLimits, rotateGeminiCredentials, type GeminiCredentialConfig } from "../_shared/gemini-key-pool.ts";
import {
  validateUrl, decodeEntities, cleanText, parsePriceValue, validGtin, planGeminiEnrichmentFields,
  deriveUrlFallbackData, firstValue, firstStructuredValue, walk, productType,
  parseScripts, fromProductObject, extractMeta, extractItemprops, breadcrumbPath,
  splitCategory, detectPlatform, extractData, visibleText, confidenceScore,
  isUsableProductBrand, isUsableProductCategory, isSingleLevelCatalogCategoryContext,
  extractVisibleProductFieldsFromExcerpt,
  buildProfileStrategyGuidanceShadow, isStrategyShadowSample,
  buildEanCandidateConsensusShadow, normalizeSiteProfileGuidancePayload,
} from "./extraction-core.ts";

// Universal Product Extractor — Supabase Edge Function
// Deterministic-first extraction; Gemini is a sparse fallback only.
// Does not bypass authentication, CAPTCHA, paywalls, or anti-bot controls.

type Dict = Record<string, any>;

const CORS_HEADERS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, apikey, content-type, x-worker-token",
  "Access-Control-Allow-Methods": "GET, POST, OPTIONS",
};

const MODEL_DEFAULT = "gemini-3.5-flash-lite";
const MAX_HTML_BYTES = 2_500_000;
const MAX_AI_CHARS = 7_000;
const EXTRACTOR_USER_AGENT = "Mozilla/5.0 (compatible; UniversalProductExtractor/1.0; +https://supabase.com)";
const ROBOTS_USER_AGENT = "UniversalProductExtractor";

function json(data: unknown, status = 200) {
  return new Response(JSON.stringify(data), {
    status,
    headers: { ...CORS_HEADERS, "Content-Type": "application/json; charset=utf-8" },
  });
}

function env(name: string): string {
  return (Deno.env.get(name) || "").trim();
}

function parseKeyBag(raw: string, wanted: string): string {
  try {
    const parsed = JSON.parse(raw);
    if (typeof parsed === "string") return parsed;
    if (parsed && typeof parsed === "object") {
      const value = parsed[wanted] || parsed.default || Object.values(parsed)[0];
      return typeof value === "string" ? value : "";
    }
  } catch { /* not a JSON key bag */ }
  return "";
}

function serviceKey(): string {
  return env("SUPABASE_SERVICE_ROLE_KEY") ||
    env("SUPABASE_SECRET_KEY") ||
    parseKeyBag(env("SUPABASE_SECRET_KEYS"), "default");
}

function publishableKey(): string {
  return env("SUPABASE_ANON_KEY") ||
    env("SUPABASE_PUBLISHABLE_KEY") ||
    parseKeyBag(env("SUPABASE_PUBLISHABLE_KEYS"), "default");
}

type OriginBudgetIdentity = {
  shard_id?: string;
  coordinator_project_ref?: string;
  coordinator_token?: string | null;
} | null;

async function reserveOriginRequestSlot(
  url: URL,
  policy: Awaited<ReturnType<typeof robotsPolicyForUrl>>,
  identity: OriginBudgetIdentity,
): Promise<void> {
  const domain = url.hostname.toLowerCase().replace(/\.$/, "").replace(/^www\./, "");
  const crawlDelayMs = policy.crawlDelaySeconds === null
    ? 0
    : Math.ceil(policy.crawlDelaySeconds * 1_000);
  const requestRateMs = policy.requestRate
    ? Math.ceil(policy.requestRate.seconds * 1_000 / policy.requestRate.requests)
    : 0;
  const minIntervalMs = Math.max(1_000, crawlDelayMs, requestRateMs);
  const policyMetadata = {
    crawl_delay_seconds: policy.crawlDelaySeconds,
    request_rate: policy.requestRate,
    visit_time: policy.visitTimes,
    content_signals: policy.contentSignals,
    pacing_interval_ms: minIntervalMs,
  };

  let result: Dict;
  if (identity?.shard_id && identity.coordinator_project_ref && identity.coordinator_token) {
    const endpoint = "https://" + identity.coordinator_project_ref +
      ".supabase.co/functions/v1/scraper-cluster-coordinator/v1/origin-budget/reserve";
    const response = await fetchCoordinatorWithRetry(endpoint, {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        "x-shard-id": identity.shard_id,
        "x-shard-token": identity.coordinator_token,
      },
      body: JSON.stringify({
        domain,
        min_interval_ms: minIntervalMs,
        policy_metadata: policyMetadata,
      }),
    }, 10_000, 1);
    if (!response.ok) throw new Error("origin_request_budget_http_" + response.status);
    result = await response.json() as Dict;
  } else if (isCoordinatorProject()) {
    const response = await dbFetch("rpc/reserve_scraper_cluster_origin_request", {
      method: "POST",
      body: JSON.stringify({
        p_domain: domain,
        p_min_interval_ms: minIntervalMs,
        p_policy_metadata: policyMetadata,
      }),
    });
    if (!response.ok) throw new Error("origin_request_budget_rpc_" + response.status);
    result = await response.json() as Dict;
  } else {
    throw new Error("origin_request_budget_identity_unavailable");
  }

  if (result.granted !== true) {
    const waitSeconds = Math.max(
      1,
      Math.min(86_400, Math.ceil(Number(result.retry_after_ms || 1_000) / 1_000)),
    );
    throw new Error("origin_rate_limited_retry_after_" + waitSeconds);
  }
}

async function fetchHtml(start: URL, budgetIdentity: OriginBudgetIdentity = null): Promise<{ html: string; finalUrl: URL; status: number; contentType: string; policy: Awaited<ReturnType<typeof robotsPolicyForUrl>> }> {
  let current = start;
  for (let hop = 0; hop <= 4; hop++) {
    const robotsPolicy = await robotsPolicyForUrl(current, ROBOTS_USER_AGENT);
    if (!robotsPolicy.allowed) throw new Error("robots_disallow");
    // The original Extended Robots Exclusion v2.0 proposal defines its
    // time values as UT/GMT. This is not part of RFC 9309, but when a site
    // publishes Visit-time we honor that proposed UTC meaning and defer the
    // queue item until a permitted window instead of guessing local time.
    if (robotsPolicy.visitTimes.length > 0) {
      let retryAfterSeconds: number;
      try {
        retryAfterSeconds = visitTimeRetryAfterSeconds(robotsPolicy.visitTimes);
      } catch {
        // Invalid/ambiguous values must never result in an out-of-window fetch.
        throw new Error("robots_visit_time_invalid");
      }
      if (retryAfterSeconds > 0) {
        throw new Error("origin_rate_limited_retry_after_" + retryAfterSeconds);
      }
    }
    // The experimental use=immediate signal permits interaction but forbids
    // storing or reusing page content. Do not fetch the product page at all.
    if (robotsPolicy.contentSignals.includes("use=immediate")) {
      throw new Error("robots_content_use_immediate");
    }
    await reserveOriginRequestSlot(current, robotsPolicy, budgetIdentity);
    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), 12_000);
    let response: Response;
    try {
      response = await fetch(current.toString(), {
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
      throw new Error(error instanceof Error && error.name === "AbortError" ? "fetch_timeout" : "fetch_failed");
    }
    if ([301, 302, 303, 307, 308].includes(response.status)) {
      clearTimeout(timer);
      const location = response.headers.get("location");
      if (!location || hop === 4) throw new Error("redirect_limit");
      current = validateUrl(location, current);
      continue;
    }
    if (!response.ok) { clearTimeout(timer); throw new Error("http_" + response.status); }
    const contentType = response.headers.get("content-type") || "";
    if (!/text\/html|application\/xhtml\+xml|application\/json/i.test(contentType)) {
      clearTimeout(timer);
      throw new Error("not_html_content");
    }
    if (!response.body) {
      clearTimeout(timer);
      throw new Error(emptyResponseErrorCode("no_body_stream", response.status, contentType));
    }
    let merged: Uint8Array;
    try {
      merged = await readLimitedResponseBody(response.body, MAX_HTML_BYTES, controller.signal);
    } finally {
      clearTimeout(timer);
    }
    if (merged.byteLength === 0) throw new Error(emptyResponseErrorCode("zero_bytes", response.status, contentType));
    const html = new TextDecoder("utf-8", { fatal: false }).decode(merged);
    if (!html.trim()) throw new Error(emptyResponseErrorCode("whitespace_only", response.status, contentType));
    return { html, finalUrl: current, status: response.status, contentType, policy: robotsPolicy };
  }
  throw new Error("redirect_limit");
}

async function dbFetch(path: string, options: RequestInit = {}): Promise<Response> {
  const base = env("SUPABASE_URL");
  const key = serviceKey();
  if (!base || !key) throw new Error("supabase_service_key_missing");
  const headers = new Headers(options.headers || {});
  headers.set("apikey", key);
  headers.set("Authorization", "Bearer " + key);
  headers.set("Content-Type", "application/json");
  return await fetch(base + "/rest/v1/" + path, { ...options, headers });
}

type SiteProfileLoadResult = {
  profile: Dict | null;
  rpcStatus: string;
  payloadShape: string;
  legacyFallback: boolean;
};

function describeProfileRpcPayloadShape(payload: unknown): string {
  if (payload === null) return "null";
  if (Array.isArray(payload)) return "array:" + payload.length;
  if (typeof payload === "object") return "object";
  return typeof payload;
}

async function loadLegacySiteProfile(domain: string): Promise<Dict | null> {
  try {
    const response = await dbFetch(
      "site_profiles?domain=eq." + encodeURIComponent(domain) + "&select=platform,hints,ean_locations&limit=1",
    );
    if (!response.ok) return null;
    const rows = await response.json();
    return Array.isArray(rows) && rows.length ? rows[0] : null;
  } catch {
    return null;
  }
}

async function loadSiteProfile(
  domain: string,
  includeStrategyGuidance: boolean,
): Promise<SiteProfileLoadResult> {
  let rpcStatus = "request_error";
  let payloadShape = "unavailable";
  try {
    const response = await dbFetch("rpc/get_site_profile_extraction_guidance", {
      method: "POST",
      body: JSON.stringify({ p_domain: domain, p_include_guidance: includeStrategyGuidance }),
    });
    if (!response.ok) {
      rpcStatus = "http_" + response.status;
    } else {
      const payload = await response.json();
      payloadShape = describeProfileRpcPayloadShape(payload);
      const profile = normalizeSiteProfileGuidancePayload(payload);
      if (profile) {
        return { profile, rpcStatus: "ok", payloadShape, legacyFallback: false };
      }
      rpcStatus = "invalid_payload";
    }
  } catch {
    rpcStatus = "request_error";
  }

  // Preserve the pre-v51 platform/profile behavior if the new RPC is not
  // reachable. Historical recommendations remain unavailable in this case.
  const legacyProfile = await loadLegacySiteProfile(domain);
  return {
    profile: legacyProfile,
    rpcStatus,
    payloadShape,
    legacyFallback: legacyProfile !== null,
  };
}

/**
 * On-demand, read-only shadow strategy report.
 * The fetched_at range and status predicate use product_extractions_price_refresh_idx;
 * this endpoint is not called from the extraction or queue hot path.
 */
async function runStrategyLearningReport(windowHours: number, limit: number): Promise<Dict> {
  const generatedAt = new Date();
  const since = new Date(generatedAt.getTime() - windowHours * 60 * 60 * 1_000).toISOString();
  const params = new URLSearchParams();
  params.set("select", "id,url,domain,platform,fetched_at,updated_at,evidence,status");
  params.set("status", "in.(complete,partial)");
  params.set("fetched_at", "gte." + since);
  params.set("order", "fetched_at.desc");
  params.set("limit", String(limit));

  const response = await dbFetch("product_extractions?" + params.toString());
  if (!response.ok) throw new Error("strategy_learning_read_failed_" + response.status);
  const rows = await response.json();
  if (!Array.isArray(rows)) throw new Error("strategy_learning_invalid_sample_response");

  const report = buildStrategyLearningReport(rows, {
    generatedAt: generatedAt.toISOString(),
    maxItems: 60,
  });
  return {
    ...report,
    source: {
      table: "public.product_extractions",
      timestamp_column: "fetched_at",
      window_hours: windowHours,
      fetched_at_gte: since,
      row_limit: limit,
      rows_fetched: rows.length,
      index_expected: "product_extractions_price_refresh_idx",
    },
    safeguards: {
      worker_only: true,
      advisory_only: true,
      selection_changed: false,
      extraction_precedence_changed: false,
      database_writes_performed: false,
      product_rows_modified: false,
      queue_or_worker_jobs_touched: false,
    },
  };
}


async function loadCatalogCategoryContext(categoryId: string | null | undefined): Promise<Dict | null> {
  const id = String(categoryId || "").trim();
  if (!id) return null;
  try {
    const response = await dbFetch("site_categories?id=eq." + encodeURIComponent(id) +
      "&select=id,name,canonical_url,signals&limit=1");
    if (!response.ok) return null;
    const rows = await response.json();
    if (!Array.isArray(rows) || !rows.length) return null;
    const row = rows[0] as Dict;
    const signals = row.signals && typeof row.signals === "object" ? row.signals : {};
    const breadcrumbPath = Array.isArray(signals.breadcrumb_path)
      ? signals.breadcrumb_path.map((value: unknown) => cleanText(value)).filter(Boolean).slice(-6)
      : [];
    return {
      category_id: String(row.id || id),
      category_name: cleanText(row.name),
      category_url: String(row.canonical_url || ""),
      breadcrumb_path: breadcrumbPath,
      breadcrumb_source: String(signals.breadcrumb_source || "validated_catalog_listing"),
    };
  } catch { return null; }
}

/**
 * Coordinator category IDs belong to the central catalog and are not valid
 * foreign keys in worker-local site_categories. Keep the bounded catalog
 * snapshot as JSON metadata on the worker queue row instead.
 */
function normalizeClusterCategoryContext(value: unknown, expectedDomain: string): Dict | null {
  if (!value || typeof value !== "object" || Array.isArray(value)) return null;
  const raw = value as Dict;
  const categoryName = cleanText(raw.category_name).slice(0, 180);
  const categoryId = String(raw.category_id || "").trim().toLowerCase();
  const safeCategoryId = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/.test(categoryId)
    ? categoryId
    : "";
  let categoryUrl = "";
  const rawCategoryUrl = String(raw.category_url || "").trim();
  if (rawCategoryUrl) {
    try {
      const parsed = validateUrl(rawCategoryUrl);
      if (workerResultDomain(parsed.toString()) === expectedDomain) {
        categoryUrl = parsed.toString().slice(0, 2048);
      }
    } catch { /* An invalid optional category URL does not block product work. */ }
  }
  const breadcrumbPath = Array.isArray(raw.breadcrumb_path)
    ? raw.breadcrumb_path
      .map((value: unknown) => cleanText(value).slice(0, 160))
      .filter(Boolean)
      .slice(-6)
    : [];
  const allowedSources = new Set([
    "html_breadcrumbs",
    "category_url_path",
    "validated_catalog_listing",
    "schema_breadcrumbs",
  ]);
  const source = String(raw.breadcrumb_source || "");
  const breadcrumbSource = allowedSources.has(source) ? source : "validated_catalog_listing";
  if (!categoryName && breadcrumbPath.length === 0) return null;
  return {
    category_id: safeCategoryId,
    category_name: categoryName,
    category_url: categoryUrl,
    breadcrumb_path: breadcrumbPath,
    breadcrumb_source: breadcrumbSource,
  };
}

function normalizeClusterDiscoverySource(value: unknown, expectedDomain: string): string | null {
  const raw = String(value || "").trim();
  if (!raw) return null;
  if (raw.length > 2048) throw new Error("cluster_product_discovery_source_invalid");
  const parsed = validateUrl(raw);
  if (workerResultDomain(parsed.toString()) !== expectedDomain) {
    throw new Error("cluster_product_discovery_source_domain_mismatch");
  }
  return raw.slice(0, 2048);
}

function sameClusterCategoryContext(
  actualValue: unknown,
  expected: Dict | null,
  expectedDomain: string,
): boolean {
  const actual = normalizeClusterCategoryContext(actualValue, expectedDomain);
  if (expected === null) return actual === null;
  if (actual === null) return false;
  const actualPath = Array.isArray(actual.breadcrumb_path) ? actual.breadcrumb_path : [];
  const expectedPath = Array.isArray(expected.breadcrumb_path) ? expected.breadcrumb_path : [];
  return String(actual.category_id || "") === String(expected.category_id || "") &&
    String(actual.category_name || "") === String(expected.category_name || "") &&
    String(actual.category_url || "") === String(expected.category_url || "") &&
    String(actual.breadcrumb_source || "") === String(expected.breadcrumb_source || "") &&
    JSON.stringify(actualPath) === JSON.stringify(expectedPath);
}


type GeminiReservation = {
  credential: GeminiCredentialConfig;
  reservedInputTokens: number;
  reservedOutputTokens: number;
};

type GeminiReservationResult = {
  reservation: GeminiReservation | null;
  retryAt: string | null;
  error: string | null;
};

async function reserveGeminiBudget(
  inputTokens: number,
  outputTokens: number,
  model: string,
): Promise<GeminiReservationResult> {
  const inputBudget = Math.max(2_400, Number(env("GEMINI_DAILY_INPUT_TOKEN_BUDGET") || 80_000));
  const outputBudget = Math.max(180, Number(env("GEMINI_DAILY_OUTPUT_TOKEN_BUDGET") || 10_000));
  const reservedInputTokens = Math.max(512, Math.min(4_000, Math.ceil(Number(inputTokens) || 0)));
  const reservedOutputTokens = Math.max(1, Math.min(180, Math.ceil(Number(outputTokens) || 0)));
  const credentials = parseGeminiCredentials(
    env("GEMINI_API_KEYS"),
    env("GEMINI_API_KEY"),
    env("GEMINI_PROJECT_ID"),
    { dailyInputTokenBudget: inputBudget, dailyOutputTokenBudget: outputBudget },
  );
  if (!credentials.length) {
    return { reservation: null, retryAt: null, error: "gemini_api_key_not_configured" };
  }

  const blockedProjects = new Set<string>();
  const retryTimes: string[] = [];
  for (const credential of rotateGeminiCredentials(credentials)) {
    if (blockedProjects.has(credential.projectId)) continue;
    const projectLimits = projectGeminiQuotaLimits(credentials, credential.projectId);
    let response: Response;
    try {
      response = await dbFetch("rpc/reserve_gemini_project_budget", {
        method: "POST",
        body: JSON.stringify({
          p_project_id: credential.projectId,
          p_project_label: credential.projectId,
          p_credential_id: credential.id,
          p_credential_label: credential.label,
          p_model: model,
          p_input_tokens: reservedInputTokens,
          p_output_tokens: reservedOutputTokens,
          p_daily_input_budget: projectLimits.dailyInputTokenBudget,
          p_daily_output_budget: projectLimits.dailyOutputTokenBudget,
          p_rpm_limit: projectLimits.rpmLimit,
          p_tpm_limit: projectLimits.tpmLimit,
          p_rpd_limit: projectLimits.rpdLimit,
        }),
      });
    } catch {
      return { reservation: null, retryAt: new Date(Date.now() + 60_000).toISOString(),
        error: "gemini_quota_tracking_unavailable" };
    }
    if (!response.ok) {
      return { reservation: null, retryAt: new Date(Date.now() + 60_000).toISOString(),
        error: "gemini_quota_tracking_unavailable" };
    }
    let state: Dict = {};
    try { state = await response.json(); } catch { state = {}; }
    if (state.allowed === true) {
      return {
        reservation: { credential, reservedInputTokens, reservedOutputTokens },
        retryAt: null,
        error: null,
      };
    }
    const reason = String(state.reason || "gemini_project_capacity_exhausted");
    if (state.retry_at) retryTimes.push(String(state.retry_at));
    if (reason === "credential_cooldown") {
      // A bad/restricted credential does not quarantine other keys belonging
      // to the same Google project. The next key is tried against the same
      // project-level quota state.
      continue;
    }
    // RPM/TPM/RPD and local budget are project-scoped. Rotating another key
    // from this project cannot create more quota, so skip the whole project.
    blockedProjects.add(credential.projectId);
  }

  retryTimes.sort((a, b) => Date.parse(a) - Date.parse(b));
  return {
    reservation: null,
    retryAt: retryTimes[0] || new Date(Date.now() + 60_000).toISOString(),
    error: "gemini_all_projects_temporarily_exhausted",
  };
}

async function recordGeminiApiUsage(
  reservation: GeminiReservation,
  model: string,
  outcome: string,
  httpStatus: number | null,
  inputTokens: number,
  outputTokens: number,
  errorCode: string | null,
  cooldownSeconds = 0,
  credentialCooldownSeconds = 0,
): Promise<boolean> {
  try {
    const response = await dbFetch("rpc/record_gemini_api_usage", {
      method: "POST",
      body: JSON.stringify({
        p_project_id: reservation.credential.projectId,
        p_credential_id: reservation.credential.id,
        p_credential_label: reservation.credential.label,
        p_model: model,
        p_outcome: outcome,
        p_http_status: httpStatus,
        p_input_tokens: Math.max(0, Math.trunc(inputTokens)),
        p_output_tokens: Math.max(0, Math.trunc(outputTokens)),
        p_reserved_input_tokens: reservation.reservedInputTokens,
        p_reserved_output_tokens: reservation.reservedOutputTokens,
        p_error_code: errorCode,
        p_cooldown_seconds: Math.max(0, Math.trunc(cooldownSeconds)),
        p_credential_cooldown_seconds: Math.max(0, Math.trunc(credentialCooldownSeconds)),
      }),
    });
    if (!response.ok) {
      console.error("gemini_usage_telemetry_write_failed", {
        credential_id: reservation.credential.id,
        project_id: reservation.credential.projectId,
        http_status: response.status,
      });
      return false;
    }
    return true;
  } catch {
    // Never log or persist the API key. The next audit can identify missing
    // telemetry by comparing reservations with usage events.
    console.error("gemini_usage_telemetry_write_failed", {
      credential_id: reservation.credential.id,
      project_id: reservation.credential.projectId,
      http_status: null,
    });
    return false;
  }
}

async function geminiFallback(
  url: string,
  fields: Dict,
  pageExcerpt: string,
  excludedFields: string[] = [],
): Promise<Dict> {
  const enrichmentPlan = planGeminiEnrichmentFields(fields, pageExcerpt);
  const excluded = new Set(excludedFields);
  const missing = enrichmentPlan.missingFields.filter((field) => !excluded.has(field));
  const skippedFields = enrichmentPlan.skippedFields;
  if (!missing.length) {
    return { used: false, error: null, input_tokens: 0, output_tokens: 0, fields: {}, skipped_fields: skippedFields };
  }

  const model = env("GEMINI_MODEL") || MODEL_DEFAULT;
  const prompt = [
    "Extract product fields from this product page excerpt.",
    "Only use evidence explicitly present in the page. Never invent a barcode or EAN.",
    "For EAN, return only a visible 8/12/13/14 digit GTIN with a valid check digit; otherwise return an empty string.",
    "Do not overwrite the provided values. Fill only missing fields.",
    "Category is the parent category; subcategory is the most specific child category.",
    "Return exactly the JSON schema. Unknown values must be empty strings.",
    "URL: " + url,
    "Existing: " + JSON.stringify(fields),
    "Missing: " + missing.join(","),
    "Page excerpt: " + pageExcerpt,
  ].join("\n");

  const credentials = parseGeminiCredentials(
    env("GEMINI_API_KEYS"),
    env("GEMINI_API_KEY"),
    env("GEMINI_PROJECT_ID"),
    {
      dailyInputTokenBudget: Math.max(2_400, Number(env("GEMINI_DAILY_INPUT_TOKEN_BUDGET") || 80_000)),
      dailyOutputTokenBudget: Math.max(180, Number(env("GEMINI_DAILY_OUTPUT_TOKEN_BUDGET") || 10_000)),
    },
  );
  if (!credentials.length) {
    return { used: false, error: "gemini_api_key_not_configured", retry_at: new Date(Date.now() + 60 * 60_000).toISOString(), input_tokens: 0, output_tokens: 0, skipped_fields: skippedFields };
  }

  const reservationResult = await reserveGeminiBudget(
    estimateGeminiInputTokenReservation(prompt),
    180,
    model,
  );
  if (!reservationResult.reservation) {
    return {
      used: false,
      error: reservationResult.error || "gemini_all_projects_temporarily_exhausted",
      retry_at: reservationResult.retryAt,
      input_tokens: 0,
      output_tokens: 0,
      skipped_fields: skippedFields,
    };
  }

  // Try a different project after a project quota error. Invalid/restricted
  // credentials are cooled down individually, allowing a second key attached
  // to the same project to be tried without bypassing project-level quotas.
  const attemptedCredentialIds = new Set<string>();
  const blockedProjects = new Set<string>();
  let reservation: GeminiReservation | null = reservationResult.reservation;
  let lastFailure: Dict | null = null;
  const maxProviderAttempts = Math.max(1, Math.min(12, credentials.length));

  for (let attempt = 0; attempt < maxProviderAttempts && reservation; attempt++) {
    const credential = reservation.credential;
    attemptedCredentialIds.add(credential.id);
    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), 10_000);
    try {
      const response = await fetch("https://generativelanguage.googleapis.com/v1beta/models/" + encodeURIComponent(model) + ":generateContent", {
        method: "POST",
        signal: controller.signal,
        headers: { "Content-Type": "application/json", "x-goog-api-key": credential.apiKey },
        body: JSON.stringify({
          contents: [{ role: "user", parts: [{ text: prompt }] }],
          generationConfig: {
            temperature: 0,
            maxOutputTokens: 180,
            responseMimeType: "application/json",
            responseSchema: {
              type: "OBJECT",
              properties: {
                ean: { type: "STRING" },
                name: { type: "STRING" },
                brand: { type: "STRING" },
                category: { type: "STRING" },
                subcategory: { type: "STRING" },
              },
              required: ["ean","name","brand","category","subcategory"],
            },
          },
        }),
      });

      if (!response.ok) {
        const responseBody = await response.text().catch(() => "");
        const policy = classifyGeminiFailure(response.status, responseBody, response.headers.get("retry-after"));
        const telemetryRecorded = await recordGeminiApiUsage(
          reservation, model, policy.outcome, response.status, 0, 0,
          policy.errorCode, policy.cooldownSeconds, policy.credentialCooldownSeconds,
        );
        lastFailure = {
          used: true,
          telemetry_recorded: telemetryRecorded,
          error: policy.errorCode,
          model,
          retry_at: policy.retryAt,
          input_tokens: 0,
          output_tokens: 0,
          credential_id: credential.id,
          project_id: credential.projectId,
        };

        if (response.status === 401 || response.status === 403) {
          // Credential cooldown is per key. Try another credential even when
          // it belongs to the same quota project.
        } else if (response.status === 429 || response.status === 503 ||
                   response.status === 500 || response.status === 502 || response.status === 504) {
          blockedProjects.add(credential.projectId);
        } else {
          return lastFailure;
        }
      } else {
        const body = await response.json();
        const responseText = body?.candidates?.[0]?.content?.parts?.map((p: Dict) => p.text || "").join("") || "";
        let parsed: Dict = {};
        try { parsed = JSON.parse(responseText); } catch {
          const candidate = responseText.match(/\{[\s\S]*\}/);
          if (candidate) { try { parsed = JSON.parse(candidate[0]); } catch { parsed = {}; } }
        }
        const usage = body?.usageMetadata || {};
        const inputTokens = Number(usage.promptTokenCount || 0);
        const outputTokens = Number(usage.candidatesTokenCount || 0);
        const telemetryRecorded = await recordGeminiApiUsage(
          reservation, model, "success", response.status, inputTokens, outputTokens, null,
        );

        const enriched: Dict = {};
        for (const key of ["ean","name","brand","category","subcategory"]) {
          const value = cleanText(parsed[key]);
          if (fields[key] || excluded.has(key)) continue;
          if (key === "ean") {
            const valid = validGtin(value);
            if (valid && pageExcerpt.includes(valid)) enriched.ean = valid;
          } else if (key === "brand") {
            if (value && isUsableProductBrand(value, new URL(url))) enriched.brand = value;
          } else if (key === "category" || key === "subcategory") {
            if (value && isUsableProductCategory(value)) enriched[key] = value;
          } else if (value) enriched[key] = value;
        }
        return {
          used: true,
          error: null,
          model,
          input_tokens: inputTokens,
          output_tokens: outputTokens,
          fields: enriched,
          credential_id: credential.id,
          project_id: credential.projectId,
          telemetry_recorded: telemetryRecorded,
          skipped_fields: skippedFields,
        };
      }
    } catch (error) {
      const isTimeout = error instanceof Error && error.name === "AbortError";
      const code = isTimeout ? "gemini_timeout" : "gemini_request_failed";
      const telemetryRecorded = await recordGeminiApiUsage(reservation, model, "transient_error", null, 0, 0, code, 15);
      lastFailure = {
        telemetry_recorded: telemetryRecorded,
        used: true,
        error: code,
        model,
        retry_at: new Date(Date.now() + 15_000).toISOString(),
        input_tokens: 0,
        output_tokens: 0,
        credential_id: credential.id,
        project_id: credential.projectId,
      };
      blockedProjects.add(credential.projectId);
    } finally {
      clearTimeout(timer);
    }

    // Reserve the next eligible credential/project. Do not retry a project
    // already blocked by a quota/capacity response in this same invocation.
    const candidates = rotateGeminiCredentials(credentials);
    reservation = null;
    const retryTimes: string[] = [];
    for (const next of candidates) {
      if (attemptedCredentialIds.has(next.id) || blockedProjects.has(next.projectId)) continue;
      const nextProjectLimits = projectGeminiQuotaLimits(credentials, next.projectId);
      let reserveResponse: Response;
      try {
        reserveResponse = await dbFetch("rpc/reserve_gemini_project_budget", {
          method: "POST",
          body: JSON.stringify({
            p_project_id: next.projectId,
            p_project_label: next.projectId,
            p_credential_id: next.id,
            p_credential_label: next.label,
            p_model: model,
            p_input_tokens: Math.max(512, Math.min(4_000, estimateGeminiInputTokenReservation(prompt))),
            p_output_tokens: 180,
            p_daily_input_budget: nextProjectLimits.dailyInputTokenBudget,
            p_daily_output_budget: nextProjectLimits.dailyOutputTokenBudget,
            p_rpm_limit: nextProjectLimits.rpmLimit,
            p_tpm_limit: nextProjectLimits.tpmLimit,
            p_rpd_limit: nextProjectLimits.rpdLimit,
          }),
        });
      } catch {
        return { used: false, error: "gemini_quota_tracking_unavailable", retry_at: new Date(Date.now() + 60_000).toISOString(),
          input_tokens: 0, output_tokens: 0 };
      }
      if (!reserveResponse.ok) {
        return { used: false, error: "gemini_quota_tracking_unavailable", retry_at: new Date(Date.now() + 60_000).toISOString(),
          input_tokens: 0, output_tokens: 0 };
      }
      let state: Dict = {};
      try { state = await reserveResponse.json(); } catch { state = {}; }
      if (state.allowed === true) {
        reservation = {
          credential: next,
          reservedInputTokens: Math.max(512, Math.min(4_000, estimateGeminiInputTokenReservation(prompt))),
          reservedOutputTokens: 180,
        };
        break;
      }
      if (state.retry_at) retryTimes.push(String(state.retry_at));
      if (state.reason !== "credential_cooldown") blockedProjects.add(next.projectId);
    }
    if (!reservation) {
      retryTimes.sort((a, b) => Date.parse(a) - Date.parse(b));
      if (lastFailure) {
        return { used: false, error: "gemini_all_projects_temporarily_exhausted", last_provider_error: lastFailure.error, model, retry_at: retryTimes[0] || lastFailure.retry_at, input_tokens: 0, output_tokens: 0 };
      }
      return {
        used: false,
        error: "gemini_all_projects_temporarily_exhausted",
        retry_at: retryTimes[0] || new Date(Date.now() + 60_000).toISOString(),
        input_tokens: 0,
        output_tokens: 0,
      };
    }
  }

  return lastFailure || {
    used: false,
    error: "gemini_all_projects_temporarily_exhausted",
    retry_at: new Date(Date.now() + 60_000).toISOString(),
    input_tokens: 0,
    output_tokens: 0,
  };
}

async function verifyUserOrWorker(req: Request): Promise<"user" | "worker" | null> {
  const token = req.headers.get("x-worker-token") || "";
  if (token) {
    try {
      const response = await dbFetch("rpc/verify_extractor_worker_token", {
        method: "POST",
        body: JSON.stringify({ p_token: token }),
      });
      if (response.ok && (await response.json()) === true) return "worker";
    } catch { /* fall through to user auth */ }
  }

  const auth = req.headers.get("authorization") || "";
  const match = auth.match(/^Bearer\s+(.+)$/i);
  const anon = publishableKey();
  const base = env("SUPABASE_URL");
  if (!match || !anon || !base) return null;
  try {
    const response = await fetch(base + "/auth/v1/user", {
      headers: { "apikey": anon, "Authorization": "Bearer " + match[1] },
    });
    return response.ok ? "user" : null;
  } catch { return null; }
}

async function saveExtraction(
  record: Dict,
  run: Dict,
  runOrigin: ExtractionRunOrigin = "page_extraction",
): Promise<boolean> {
  const response = await dbFetch(
    "product_extractions?on_conflict=url&select=price,currency,price_observed_at,price_observation_status",
    {
      method: "POST",
      headers: { "Prefer": "resolution=merge-duplicates,return=representation" },
      body: JSON.stringify(record),
    },
  );
  if (!response.ok) {
    let detailCode = "unknown";
    try {
      const payload = await response.json();
      if (typeof payload?.code === "string" && /^[0-9A-Z_]{3,20}$/i.test(payload.code)) {
        detailCode = payload.code;
      }
    } catch { /* status remains sufficient when response body is not JSON */ }
    throw new Error("persist_product_failed_" + response.status + "_" + detailCode);
  }
  try {
    const saved = await response.json();
    if (Array.isArray(saved) && saved[0]) {
      record.price = saved[0].price;
      record.currency = saved[0].currency;
      record.price_observed_at = saved[0].price_observed_at;
      record.price_observation_status = saved[0].price_observation_status;
    }
  } catch { /* the persisted database row remains the source of truth */ }
  if (shouldWriteExtractionRun(runOrigin)) {
    try {
      await dbFetch("product_extraction_runs", {
        method: "POST",
        headers: { "Prefer": "return=minimal" },
        body: JSON.stringify(run),
      });
    } catch { /* extraction data is already saved */ }
  }
  return true;
}


async function persistUrlFallback(inputUrl: string, errorCode: string): Promise<boolean> {
  const url = validateUrl(inputUrl);
  const domain = url.hostname.toLowerCase().replace(/^www\./, "");
  const fallback = deriveUrlFallbackData(url.toString());
  if (!fallback.name && !fallback.ean) return false;
  const existingResponse = await dbFetch(
    "product_extractions?url=eq." + encodeURIComponent(url.toString()) + "&select=ean,name,status,evidence&limit=1"
  );
  if (!existingResponse.ok) throw new Error("url_fallback_read_" + existingResponse.status);
  const existingRows = await existingResponse.json();
  const now = new Date().toISOString();
  if (Array.isArray(existingRows) && existingRows[0]) {
    const existing = existingRows[0] as Dict;
    const evidence = existing.evidence && typeof existing.evidence === "object" ? { ...existing.evidence } : {};
    const patch: Dict = { evidence, updated_at: now };
    let changed = false;
    if (!existing.name && fallback.name) {
      patch.name = fallback.name;
      evidence.name = { method: "product_url_slug", confidence: 0.62 };
      changed = true;
    }
    if (!existing.ean && fallback.ean) {
      patch.ean = fallback.ean;
      patch.ean_verified = true;
      evidence.ean = { method: "product_url_gtin", confidence: 0.93 };
      changed = true;
    }
    if (changed) {
      evidence.page_fetch_failure = { method: errorCode, source: "url_only_fallback" };
      patch.confidence = confidenceScore(evidence);
      patch.status = existing.status === "complete" ? "complete" : "partial";
      const update = await dbFetch("product_extractions?url=eq." + encodeURIComponent(url.toString()), {
        method: "PATCH", body: JSON.stringify(patch),
      });
      if (!update.ok) throw new Error("url_fallback_update_" + update.status);
    }
    return changed;
  }
  const evidence: Dict = { page_fetch_failure: { method: errorCode, source: "url_only_fallback" } };
  if (fallback.name) evidence.name = { method: "product_url_slug", confidence: 0.62 };
  if (fallback.ean) evidence.ean = { method: "product_url_gtin", confidence: 0.93 };
  const record = {
    url: url.toString(), domain, platform: null,
    ean: fallback.ean || null, ean_verified: Boolean(fallback.ean),
    name: fallback.name || null, brand: null, category: null, subcategory: null,
    image_url: null, price: null, price_observed_at: null,
    price_observation_status: "missing", currency: null, status: "partial",
    confidence: confidenceScore(evidence), evidence, ai_used: false, ai_model: null,
    ai_input_tokens: 0, ai_output_tokens: 0, last_error: errorCode,
    fetched_at: now, updated_at: now,
  };
  const run = {
    url: url.toString(), domain, status: "partial", platform: null, ai_used: false,
    ai_input_tokens: 0, ai_output_tokens: 0, duration_ms: 0, error_code: errorCode,
  };
  // processQueue's catch handler records this failed fetch once. Persist only
  // the URL-derived product facts here to avoid a second, partial run event.
  return await saveExtraction(record, run, "url_fallback");
}

async function extractOne(inputUrl: string, useAi = true, includeEnrichmentExcerpt = false, catalogContext: Dict | null = null, budgetIdentity: OriginBudgetIdentity = null): Promise<Dict> {
  const started = Date.now();
  const startUrl = validateUrl(inputUrl);
  const resolvedBudgetIdentity = budgetIdentity ?? (isCoordinatorProject() ? null : await loadWorkerResultOutboxConfig());
  const fetched = await fetchHtml(startUrl, resolvedBudgetIdentity);
  const finalUrl = fetched.finalUrl;
  const host = finalUrl.hostname.toLowerCase().replace(/^www\./, "");
  const profileGuidanceSampled = isStrategyShadowSample(finalUrl.toString());
  const profileLoad = await loadSiteProfile(host, profileGuidanceSampled);
  const profile = profileLoad.profile;
  const extracted = extractData(fetched.html, finalUrl);
  const fields = extracted.fields;
  const platform = detectPlatform(fetched.html, new Headers(), profile?.platform);
  const evidence = extracted.evidence;
  const contentSignals = fetched.policy.contentSignals.map((signal) => signal.trim().toLowerCase());
  const aiInputAllowed = fetched.policy.allowed && hasExplicitAiInputPermission(contentSignals);
  const aiTrainAllowed = contentSignals.some((signal) => signal === "ai-train=yes");
  evidence._content_policy = {
    source: "robots.txt",
    signals: contentSignals,
    ai_input_allowed: aiInputAllowed,
    ai_train_allowed: aiTrainAllowed,
    training_restriction_applies_to: "training_or_fine_tuning_only",
  };
  const urlFallback = deriveUrlFallbackData(finalUrl.toString());
  if (!fields.name && urlFallback.name) {
    fields.name = urlFallback.name;
    evidence.name = { method: "product_url_slug", confidence: 0.62 };
  }
  if (!fields.ean && urlFallback.ean) {
    fields.ean = urlFallback.ean;
    evidence.ean = { method: "product_url_gtin", confidence: 0.93 };
  }

  if (catalogContext) {
    const path = Array.isArray(catalogContext.breadcrumb_path)
      ? catalogContext.breadcrumb_path.map((value: unknown) => cleanText(value)).filter(Boolean).slice(-6)
      : [];
    const contextName = cleanText(catalogContext.category_name);
    const categoryFromPath = path.length >= 2 ? path[path.length - 2] : (path[0] || contextName);
    const subcategoryFromPath = path.length >= 2 ? path[path.length - 1] : "";
    const pathSource = String(catalogContext.breadcrumb_source || "validated_catalog_listing");
    const isHtmlBreadcrumb = pathSource === "html_breadcrumbs";
    const pathMethod = isHtmlBreadcrumb ? "discovered_catalog_breadcrumbs" : "discovered_catalog_url_path";
    const pathConfidence = isHtmlBreadcrumb ? 0.78 : 0.70;
    const provenance = {
      category_id: String(catalogContext.category_id || ""),
      category_url: String(catalogContext.category_url || ""),
      source: pathSource,
    };
    if (!fields.category && isUsableProductCategory(categoryFromPath)) {
      fields.category = categoryFromPath;
      evidence.category = {
        method: path.length >= 2 ? pathMethod : "discovered_catalog_category",
        confidence: path.length >= 2 ? pathConfidence : 0.68,
        ...provenance,
      };
    }
    const normalizeLabel = (value: unknown) => String(value || "").normalize("NFD")
      .replace(/[\u0300-\u036f]/g, "").toLowerCase().trim();
    const existingCategoryMatchesPath = path.length >= 2 && fields.category &&
      normalizeLabel(fields.category) === normalizeLabel(path[path.length - 2]);
    if (!fields.subcategory && isUsableProductCategory(subcategoryFromPath) &&
        (!fields.category || existingCategoryMatchesPath)) {
      fields.subcategory = subcategoryFromPath;
      evidence.subcategory = {
        method: pathMethod,
        confidence: pathConfidence,
        ...provenance,
      };
    }
  }

  const subcategoryNotApplicable = !fields.subcategory &&
    isSingleLevelCatalogCategoryContext(catalogContext, fields.category);
  if (subcategoryNotApplicable) {
    const quality = evidence._quality && typeof evidence._quality === "object" &&
      !Array.isArray(evidence._quality) ? evidence._quality : {};
    evidence._quality = {
      ...quality,
      subcategory_not_applicable: {
        method: "validated_single_level_catalog_category",
        category_id: String(catalogContext?.category_id || ""),
        category_url: String(catalogContext?.category_url || ""),
        breadcrumb_source: String(catalogContext?.breadcrumb_source || "validated_catalog_listing"),
      },
    };
  }
  const required = ["ean","name","brand","category", ...(subcategoryNotApplicable ? [] : ["subcategory"])];
  const excerpt = visibleText(fetched.html);
  const needsAi = required.some((key) => !fields[key]);
  const ai = useAi && needsAi && aiInputAllowed
    ? await geminiFallback(
      finalUrl.toString(),
      fields,
      excerpt,
      subcategoryNotApplicable ? ["subcategory"] : [],
    )
    : {
      used: false,
      error: useAi && needsAi && !aiInputAllowed ? "robots_content_signal_ai_input_denied" : null,
      input_tokens: 0,
      output_tokens: 0,
    };

  if (ai.credential_id) {
    evidence._gemini_usage = { credential_id: ai.credential_id, project_id: ai.project_id, model: ai.model, telemetry_recorded: ai.telemetry_recorded !== false };
  }

  if (ai.fields) {
    for (const [key, value] of Object.entries(ai.fields)) {
      if (!fields[key] && value) {
        fields[key] = value;
        evidence[key] = { method: "gemini_evidence_limited_fallback", confidence: 0.62 };
      }
    }
  }

  const profileGuidanceShadow = buildProfileStrategyGuidanceShadow(
    profile?.field_recommendations,
    evidence,
  );
  if (profileGuidanceSampled) {
    evidence._strategy_profile_guidance = {
      ...profileGuidanceShadow,
      profile_available: profile !== null,
      rpc_status: profileLoad.rpcStatus,
      rpc_payload_shape: profileLoad.payloadShape,
      legacy_profile_fallback: profileLoad.legacyFallback,
      recommendation_count: profileGuidanceShadow.field_count,
    };
    evidence._ean_candidate_consensus_shadow = buildEanCandidateConsensusShadow(evidence);
  }

  const missing = required.filter((key) => !fields[key]);
  const status = missing.length === 0 ? "complete" : "partial";
  const confidence = confidenceScore(evidence);
  const fetchedAt = new Date().toISOString();
  const record = {
    url: finalUrl.toString(),
    domain: host,
    platform,
    ean: fields.ean || null,
    ean_verified: Boolean(validGtin(fields.ean)),
    name: fields.name || null,
    brand: fields.brand || null,
    category: fields.category || null,
    subcategory: fields.subcategory || null,
    image_url: fields.image_url || null,
    price: fields.price ?? null,
    price_observed_at: fields.price != null && Number(fields.price) > 0 ? fetchedAt : null,
    price_observation_status: fields.price != null && Number(fields.price) > 0
      ? "observed"
      : evidence.price?.method === "out_of_stock" ? "out_of_stock"
      : evidence.price?.method === "quote_required" ? "quote_required"
      : evidence.price?.method === "price_unpublished" ? "price_unpublished"
      : fields.price == null ? "missing" : "nonpositive",
    currency: fields.currency || null,
    status,
    confidence,
    evidence,
    ai_used: Boolean(ai.used),
    ai_model: ai.model || null,
    ai_input_tokens: Number(ai.input_tokens || 0),
    ai_output_tokens: Number(ai.output_tokens || 0),
    last_error: ai.error || null,
    fetched_at: fetchedAt,
    updated_at: fetchedAt,
  };
  const run = {
    url: finalUrl.toString(),
    domain: host,
    status,
    platform,
    ai_used: Boolean(ai.used),
    ai_model: ai.model || null,
    ai_input_tokens: Number(ai.input_tokens || 0),
    ai_output_tokens: Number(ai.output_tokens || 0),
    duration_ms: Date.now() - started,
    error_code: ai.error || null,
  };
  try {
    await dbFetch("rpc/record_site_profile_observation", {
      method: "POST",
      body: JSON.stringify({
        p_domain: host,
        p_platform: platform,
        p_evidence: evidence,
      }),
    });
  } catch { /* extraction remains valid if profile learning fails */ }

  const persisted = await saveExtraction(record, run);
  return {
    ...record,
    missing_fields: missing,
    ai_error: ai.error || null,
    persisted,
    diagnostics: extracted.platformHints,
    ...(includeEnrichmentExcerpt && aiInputAllowed ? { enrichment_excerpt: excerpt } : {}),
  };
}

async function enqueue(urls: string[]): Promise<Dict> {
  const normalized = [...new Set(urls.map((raw) => validateUrl(raw).toString()))];
  if (!normalized.length) throw new Error("no_valid_urls");
  if (normalized.length > 100) throw new Error("maximum_100_urls_per_enqueue");
  const rows = normalized.map((url) => ({
    url, status: "pending", attempts: 0, max_attempts: 5,
    next_attempt_at: new Date().toISOString(), locked_at: null,
    last_error: null, updated_at: new Date().toISOString(),
  }));
  const response = await dbFetch("product_extraction_queue?on_conflict=url", {
    method: "POST",
    headers: { "Prefer": "resolution=merge-duplicates,return=representation" },
    body: JSON.stringify(rows),
  });
  if (!response.ok) throw new Error("enqueue_failed_" + response.status);
  const saved = await response.json();
  return { queued: Array.isArray(saved) ? saved.length : normalized.length, urls: normalized };
}

async function enqueueProductEnrichment(url:string,domain:string,pageExcerpt:string,missingFields:string[],aiInputAllowed:boolean):Promise<boolean>{
  const missing=[...new Set(missingFields)].filter((key)=>["ean","name","brand","category","subcategory"].includes(key));
  const excerpt=String(pageExcerpt||"").slice(0,MAX_AI_CHARS);
  if(!url||!domain||!missing.length||!excerpt)return false;
  const now=new Date().toISOString();
  const response=await dbFetch("product_enrichment_queue?on_conflict=url",{
    method:"POST",headers:{"Prefer":"resolution=merge-duplicates,return=minimal"},
    body:JSON.stringify([{url,domain,page_excerpt:excerpt,missing_fields:missing,ai_input_allowed:aiInputAllowed===true,status:"pending",
      attempts:0,max_attempts:8,next_attempt_at:now,locked_at:null,last_error:null,updated_at:now}]),
  });
  if(!response.ok)throw new Error("enqueue_product_enrichment_"+response.status);
  return true;
}
async function processEnrichmentQueue(batchSize:number):Promise<Dict>{
  const size=Math.max(1,Math.min(2,Math.trunc(batchSize||1)));
  const claimedResponse=await dbFetch("rpc/claim_product_enrichment_jobs",{
    method:"POST",body:JSON.stringify({p_limit:size}),
  });
  if(!claimedResponse.ok)throw new Error("enrichment_claim_failed_"+claimedResponse.status);
  const claimed=await claimedResponse.json();
  const jobs=Array.isArray(claimed)?claimed:[];
  const results:Dict[]=[];
  for(const job of jobs){
    const startedAt=Date.now();
    try{
      // The GTIN-scoped service RPC supplies conservative peer resolutions for
      // this URL only. They guide enrichment but never overwrite source data.
      const productResponse=await dbFetch("rpc/get_product_enrichment_context",{
        method:"POST",body:JSON.stringify({p_url:String(job.url)}),
      });
      if(!productResponse.ok)throw new Error("enrichment_product_read_"+productResponse.status);
      const products=await productResponse.json();
      if(!Array.isArray(products)||!products.length){
        await dbFetch("product_enrichment_queue?id=eq."+encodeURIComponent(job.id),{
          method:"PATCH",body:JSON.stringify({status:"failed",locked_at:null,last_error:"product_record_not_found",
            page_excerpt:"",updated_at:new Date().toISOString()}),
        });
        results.push({id:job.id,url:job.url,status:"failed",error:"product_record_not_found"});
        continue;
      }
      const record=products[0] as Dict;
      const context=buildEvidenceAwareEnrichmentContext(record);
      const rawFields=context.rawFields;
      const fieldsForAi=context.fieldsForAi;
      const peerResolvedFields=context.peerResolvedFields;
      const evidence=record.evidence&&typeof record.evidence==="object"?{...record.evidence}:{};
      const deterministicResolvedFields:string[]=[];
      const urlForEvidence=(()=>{try{return validateUrl(String(job.url));}catch{return undefined;}})();
      const excerptName=rawFields.name;
      const excerptFields=extractVisibleProductFieldsFromExcerpt(
        String(job.page_excerpt||""),excerptName,urlForEvidence,
      );
      for(const field of ["brand","category","subcategory"] as const){
        const candidate=excerptFields[field];
        if(!candidate||rawFields[field])continue;
        rawFields[field]=candidate;
        fieldsForAi[field]=candidate;
        evidence[field]={
          method:"visible_text_labelled_"+field,
          confidence:field==="brand"?0.86:0.84,
          source:"persisted_product_page_excerpt",
        };
        deterministicResolvedFields.push(field);
      }
      // Persist visible-label evidence before any Gemini attempt. If the quota
      // pool defers this job, deterministic recovery is already durable.
      if(deterministicResolvedFields.length){
        const deterministicNow=new Date().toISOString();
        const deterministicStatus=missingProductFields(rawFields).length?"partial":"complete";
        const deterministicUpdate={
          brand:rawFields.brand||null,
          category:rawFields.category||null,
          subcategory:rawFields.subcategory||null,
          status:deterministicStatus,
          confidence:confidenceScore(evidence),
          evidence,
          updated_at:deterministicNow,
          fetched_at:deterministicNow,
        };
        const deterministicResponse=await dbFetch(
          "product_extractions?url=eq."+encodeURIComponent(job.url),
          {method:"PATCH",body:JSON.stringify(deterministicUpdate)},
        );
        if(!deterministicResponse.ok){
          throw new Error("enrichment_deterministic_update_"+deterministicResponse.status);
        }
        Object.assign(record,deterministicUpdate);
        try{
          await dbFetch("product_extraction_runs",{
            method:"POST",headers:{"Prefer":"return=minimal"},
            body:JSON.stringify({
              url:job.url,domain:job.domain,status:deterministicStatus,platform:record.platform,
              ai_used:false,ai_model:null,ai_input_tokens:0,ai_output_tokens:0,
              duration_ms:Date.now()-startedAt,error_code:null,
            }),
          });
        }catch{/* field evidence is already persisted; run telemetry is best-effort */}
      }
      const missingBefore=missingProductFields(fieldsForAi);
      if(!missingBefore.length){
        const queueResponse=await dbFetch("product_enrichment_queue?id=eq."+encodeURIComponent(job.id),{
          method:"PATCH",body:JSON.stringify({status:"completed",locked_at:null,last_error:null,page_excerpt:"",
            missing_fields:[],updated_at:new Date().toISOString()}),
        });
        if(!queueResponse.ok)throw new Error("enrichment_queue_update_"+queueResponse.status);
        results.push({id:job.id,url:job.url,status:"resolved_by_existing_evidence",
          peer_resolved_fields:peerResolvedFields,
          deterministic_fields:deterministicResolvedFields,
          raw_fields_missing:missingProductFields(rawFields)});
        continue;
      }

      // Stored queue permissions are snapshots, not durable consent. Re-read
      // robots.txt on every attempt so stale true values cannot grant Gemini
      // input, and a newly explicit ai-input=yes can be recognized safely.
      let aiInputAllowed = false;
      try {
        const enrichmentUrl = validateUrl(String(job.url));
        const livePolicy = await robotsPolicyForUrl(enrichmentUrl, ROBOTS_USER_AGENT);
        aiInputAllowed = livePolicy.allowed && hasExplicitAiInputPermission(livePolicy.contentSignals);
      } catch {
        aiInputAllowed = false;
      }
      if (job.ai_input_allowed !== aiInputAllowed) {
        const policyPatch = await dbFetch(
          "product_enrichment_queue?id=eq." + encodeURIComponent(job.id) + "&status=eq.processing",
          {
            method:"PATCH",
            body:JSON.stringify({ai_input_allowed:aiInputAllowed,updated_at:new Date().toISOString()}),
          },
        );
        if (!policyPatch.ok) throw new Error("enrichment_ai_policy_persist_failed_" + policyPatch.status);
      }
      const ai = aiInputAllowed
        ? await geminiFallback(String(job.url),fieldsForAi,String(job.page_excerpt||""))
        : {
          used:false,error:null,input_tokens:0,output_tokens:0,fields:{},
          skipped_fields:missingBefore,policy_denied:true,
        };
      const aiError=String(ai.error||"");
      if(aiError==="gemini_api_key_not_configured"||aiError==="gemini_all_projects_temporarily_exhausted"||
        aiError==="gemini_rate_limited"||aiError==="gemini_quota_tracking_unavailable"){
        const retryAt=String(ai.retry_at||new Date(Date.now()+60*60_000).toISOString());
        await dbFetch("product_enrichment_queue?id=eq."+encodeURIComponent(job.id),{
          method:"PATCH",body:JSON.stringify({status:"pending",attempts:Math.max(0,Number(job.attempts||1)-1),
            missing_fields:missingProductFields(fieldsForAi),locked_at:null,last_error:aiError,next_attempt_at:retryAt,updated_at:new Date().toISOString()}),
        });
        results.push({id:job.id,url:job.url,status:"deferred_until_budget_reset",retry_at:retryAt,error:aiError,
          peer_resolved_fields:peerResolvedFields,deterministic_fields:deterministicResolvedFields});
        continue;
      }
      const retryable=/^(gemini_rate_limited|gemini_timeout|gemini_request_failed|gemini_http_(408|429|500|502|503|504))$/.test(aiError);
      if(retryable){
        const attempts=Number(job.attempts||1),maxAttempts=Number(job.max_attempts||8);
        const nextStatus=attempts>=maxAttempts?"failed":"pending";
        const delayMinutes=Math.min(360,Math.pow(2,Math.max(0,attempts-1)));
        await dbFetch("product_enrichment_queue?id=eq."+encodeURIComponent(job.id),{
          method:"PATCH",body:JSON.stringify({status:nextStatus,missing_fields:missingProductFields(fieldsForAi),locked_at:null,last_error:aiError,
            next_attempt_at:new Date(Date.now()+delayMinutes*60_000).toISOString(),updated_at:new Date().toISOString()}),
        });
        results.push({id:job.id,url:job.url,status:nextStatus,error:aiError,
          peer_resolved_fields:peerResolvedFields});
        continue;
      }
      if(aiError){
        await dbFetch("product_extractions?url=eq."+encodeURIComponent(job.url),{
          method:"PATCH",body:JSON.stringify({last_error:aiError,updated_at:new Date().toISOString()}),
        });
        await dbFetch("product_enrichment_queue?id=eq."+encodeURIComponent(job.id),{
          method:"PATCH",body:JSON.stringify({status:"failed",locked_at:null,last_error:aiError,page_excerpt:"",
            updated_at:new Date().toISOString()}),
        });
        results.push({id:job.id,url:job.url,status:"failed",error:aiError,
          peer_resolved_fields:peerResolvedFields});
        continue;
      }

      if(ai.credential_id){evidence._gemini_usage={credential_id:ai.credential_id,project_id:ai.project_id,model:ai.model,telemetry_recorded:ai.telemetry_recorded!==false};}
      for(const [key,value] of Object.entries(ai.fields||{})){
        // AI only fills genuinely absent source fields. Peer context is not copied back.
        if(!rawFields[key as keyof typeof rawFields]&&value){
          rawFields[key as keyof typeof rawFields]=String(value);
          evidence[key]={method:"gemini_evidence_limited_fallback",confidence:0.62};
        }
      }
      const rawMissing=missingProductFields(rawFields);
      const effectiveFields={...fieldsForAi};
      for(const [key,value] of Object.entries(ai.fields||{})){
        if(!effectiveFields[key as keyof typeof effectiveFields]&&value){
          effectiveFields[key as keyof typeof effectiveFields]=String(value);
        }
      }
      const effectiveMissing=missingProductFields(effectiveFields);
      // Raw status tracks source-store evidence; consensus stays in the enriched view.
      const rawStatus=rawMissing.length?"partial":"complete";
      const now=new Date().toISOString();
      const update={
        ean:rawFields.ean||null,ean_verified:Boolean(validGtin(rawFields.ean)),
        name:rawFields.name||null,brand:rawFields.brand||null,category:rawFields.category||null,
        subcategory:rawFields.subcategory||null,status:rawStatus,confidence:confidenceScore(evidence),evidence,
        ai_used:Boolean(ai.used)||Boolean(record.ai_used),ai_model:ai.model||record.ai_model||null,
        ai_input_tokens:Number(record.ai_input_tokens||0)+Number(ai.input_tokens||0),
        ai_output_tokens:Number(record.ai_output_tokens||0)+Number(ai.output_tokens||0),
        last_error:!aiInputAllowed&&effectiveMissing.length
          ?"robots_content_signal_ai_input_denied"
          :effectiveMissing.length?"ai_returned_no_new_evidence":null,
        updated_at:now,fetched_at:now,
      };
      const updateResponse=await dbFetch("product_extractions?url=eq."+encodeURIComponent(job.url),{
        method:"PATCH",body:JSON.stringify(update),
      });
      if(!updateResponse.ok)throw new Error("enrichment_product_update_"+updateResponse.status);
      try{
        await dbFetch("product_extraction_runs",{
          method:"POST",headers:{"Prefer":"return=minimal"},
          body:JSON.stringify({url:job.url,domain:job.domain,status:rawStatus,platform:record.platform,ai_used:Boolean(ai.used),
            ai_model:ai.model||null,ai_input_tokens:Number(ai.input_tokens||0),ai_output_tokens:Number(ai.output_tokens||0),
            duration_ms:Date.now()-startedAt,error_code:effectiveMissing.length?"ai_returned_no_new_evidence":null}),
        });
      }catch{/* persisted product fields remain the source of truth */}
      const queueResponse=await dbFetch("product_enrichment_queue?id=eq."+encodeURIComponent(job.id),{
        method:"PATCH",body:JSON.stringify({
          status:"completed",locked_at:null,
          last_error:!aiInputAllowed&&effectiveMissing.length?"robots_content_signal_ai_input_denied":
            effectiveMissing.length?"ai_returned_no_new_evidence":null,
          page_excerpt:!aiInputAllowed&&effectiveMissing.length?String(job.page_excerpt||""):"",
          missing_fields:effectiveMissing,updated_at:now,
        }),
      });
      if(!queueResponse.ok)throw new Error("enrichment_queue_update_"+queueResponse.status);
      results.push({id:job.id,url:job.url,status:"completed",product_status:rawStatus,
        fields_missing:effectiveMissing,raw_fields_missing:rawMissing,peer_resolved_fields:peerResolvedFields,
        ai_used:Boolean(ai.used),ai_skipped_fields:Array.isArray(ai.skipped_fields)?ai.skipped_fields:[],
        deterministic_fields:deterministicResolvedFields,
        duration_ms:Date.now()-startedAt});
    }catch(error){
      const code=error instanceof Error?error.message.slice(0,120):"unknown_error";
      const attempts=Number(job.attempts||1),maxAttempts=Number(job.max_attempts||8);
      const nextStatus=attempts>=maxAttempts?"failed":"pending";
      const delayMinutes=Math.min(360,Math.pow(2,Math.max(0,attempts-1)));
      await dbFetch("product_enrichment_queue?id=eq."+encodeURIComponent(job.id),{
        method:"PATCH",body:JSON.stringify({status:nextStatus,locked_at:null,last_error:code,
          next_attempt_at:new Date(Date.now()+delayMinutes*60_000).toISOString(),updated_at:new Date().toISOString()}),
      });
      results.push({id:job.id,url:job.url,status:nextStatus,error:code});
    }
  }
  return {claimed:jobs.length,results};
}
type WorkerResultOutboxConfig = {
  available?: boolean;
  shard_id?: string;
  coordinator_project_ref?: string;
  publishing_enabled?: boolean;
  coordinator_token?: string | null;
};

function isCoordinatorProject(): boolean {
  try {
    const projectRef = new URL(env("SUPABASE_URL")).hostname.split(".")[0];
    return projectRef === "dqbutacrhqqdlvcaheuh";
  } catch {
    return false;
  }
}

async function loadWorkerResultOutboxConfig(): Promise<WorkerResultOutboxConfig | null> {
  const response = await dbFetch("rpc/get_scraper_cluster_result_publisher_config", {
    method: "POST",
    body: JSON.stringify({}),
  });
  // The central coordinator intentionally keeps its own direct extraction
  // queue path. Worker projects, however, must have the outbox migration
  // before this code can process anything; never silently fall back there.
  if (response.status === 404) {
    if (isCoordinatorProject()) return null;
    throw new Error("worker_result_outbox_schema_not_installed");
  }
  if (!response.ok) throw new Error("worker_result_outbox_config_failed_" + response.status);
  const value = await response.json() as WorkerResultOutboxConfig;
  // A missing runtime identity is not a reason to fall back to non-durable
  // worker queue completion.
  if (!value || typeof value !== "object" || value.available !== true) {
    throw new Error("worker_result_outbox_runtime_unavailable");
  }
  return value;
}

type WorkerCommandConsumerConfig = {
  available?: boolean;
  enabled?: boolean;
  shard_id?: string;
  coordinator_project_ref?: string;
  coordinator_token?: string | null;
};

async function loadWorkerCommandConsumerConfig(): Promise<WorkerCommandConsumerConfig> {
  const response = await dbFetch("rpc/get_scraper_cluster_command_consumer_config", {
    method: "POST",
    body: JSON.stringify({}),
  });
  if (!response.ok) throw new Error("worker_command_consumer_config_failed_" + response.status);
  const value = await response.json() as WorkerCommandConsumerConfig;
  if (!value || typeof value !== "object" || value.available !== true) {
    throw new Error("worker_command_consumer_runtime_unavailable");
  }
  return value;
}

async function fetchCoordinatorWithRetry(
  url: string,
  init: RequestInit,
  timeoutMs = 30_000,
  maxAttempts = 2,
): Promise<Response> {
  let lastError: Error = new Error("coordinator_request_failed");
  const retryableStatuses = new Set([408, 425, 429, 500, 502, 503, 504]);
  const attempts = Math.max(1, Math.min(2, Math.trunc(maxAttempts)));

  for (let attempt = 1; attempt <= attempts; attempt += 1) {
    try {
      const response = await fetch(url, {
        ...init,
        signal: AbortSignal.timeout(Math.max(1_000, Math.min(timeoutMs, 45_000))),
      });
      if (retryableStatuses.has(response.status) && attempt < attempts) {
        try { await response.body?.cancel(); } catch { /* response is already closed */ }
        await new Promise((resolve) => setTimeout(resolve, 500 * attempt));
        continue;
      }
      return response;
    } catch (error) {
      lastError = error instanceof Error ? error : new Error("coordinator_request_failed");
      if (attempt < attempts) {
        await new Promise((resolve) => setTimeout(resolve, 500 * attempt));
      }
    }
  }

  throw new Error("coordinator_request_failed_after_" + attempts + "_attempts: " + lastError.message.slice(0, 240));
}

async function loadWorkerEnrichmentHandoffConfig(): Promise<Dict> {
  const response = await dbFetch("rpc/get_scraper_cluster_enrichment_handoff_config", {
    method: "POST",
    body: JSON.stringify({}),
  });
  if (!response.ok) throw new Error("worker_enrichment_handoff_config_failed_" + response.status);
  const config = await response.json() as Dict;
  if (!config || typeof config !== "object" || config.available !== true) {
    throw new Error("worker_enrichment_handoff_config_unavailable");
  }
  return config;
}

async function submitWorkerEnrichmentHandoffs(requestedLimit = 1): Promise<Dict> {
  const config = await loadWorkerEnrichmentHandoffConfig();
  if (config.enabled !== true) {
    return { enabled: false, claimed: 0, accepted: 0, retried: 0 };
  }
  const shardId = String(config.shard_id || "");
  const coordinatorRef = String(config.coordinator_project_ref || "");
  const coordinatorToken = String(config.coordinator_token || "");
  if (!/^[a-z][a-z0-9_-]{1,47}$/.test(shardId) ||
      !/^[a-z0-9]{20}$/.test(coordinatorRef) ||
      coordinatorToken.length < 40) {
    throw new Error("worker_enrichment_handoff_identity_invalid");
  }

  const claim = await dbFetch("rpc/claim_product_enrichment_jobs", {
    method: "POST",
    body: JSON.stringify({ p_limit: Math.max(1, Math.min(1, Math.trunc(requestedLimit || 1))) }),
  });
  if (!claim.ok) throw new Error("worker_enrichment_handoff_claim_failed_" + claim.status);
  const value = await claim.json();
  const jobs = Array.isArray(value) ? value as Dict[] : [];
  const endpoint = "https://" + coordinatorRef +
    ".supabase.co/functions/v1/scraper-cluster-coordinator/v1/enrichment/request";
  let accepted = 0;
  let retried = 0;

  for (const job of jobs) {
    const queueId = String(job.id || "").toLowerCase();
    const url = String(job.url || "");
    const domain = String(job.domain || workerResultDomain(url)).toLowerCase().replace(/^www\./, "");
    const excerpt = String(job.page_excerpt || "").slice(0, 7_000);
    const missingFields = Array.isArray(job.missing_fields)
      ? [...new Set(job.missing_fields.map((field: unknown) => String(field))
        .filter((field: string) => ["ean","name","brand","category","subcategory"].includes(field)))]
      : [];
    try {
      if (!/^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/.test(queueId)) {
        throw new Error("worker_enrichment_queue_id_invalid");
      }
      const validatedUrl = validateUrl(url);
      if (workerResultDomain(validatedUrl.toString()) !== domain || !excerpt || !missingFields.length) {
        throw new Error("worker_enrichment_handoff_payload_invalid");
      }
      const idempotencyKey = "product-enrichment-request:" + shardId + ":" + queueId;
      const payload = {
        schema_version: 1,
        source_queue_id: queueId,
        source_queue_attempt: Math.max(1, Math.trunc(Number(job.attempts || 1))),
        url,
        domain,
        missing_fields: missingFields,
        page_excerpt: excerpt,
        idempotency_key: idempotencyKey,
      };
      const response = await fetchCoordinatorWithRetry(endpoint, {
        method: "POST",
        headers: {
          "Content-Type": "application/json",
          "x-shard-id": shardId,
          "x-shard-token": coordinatorToken,
        },
        body: JSON.stringify({ payload }),
      }, 30_000, 2);
      const result = await response.json().catch(() => ({})) as Dict;
      if (!response.ok || result.accepted !== true) {
        throw new Error("coordinator_enrichment_request_http_" + response.status + ":" +
          String(result.error || result.reason || "not_accepted"));
      }

      // The coordinator now owns the enrichment attempt. The shard retains the
      // product row and waits for a versioned result before changing any fields.
      const patch = await dbFetch(
        "product_enrichment_queue?id=eq." + encodeURIComponent(queueId) +
        "&status=eq.processing",
        {
          method: "PATCH",
          body: JSON.stringify({
            status: "handoff_pending",
            locked_at: null,
            last_error: null,
            next_attempt_at: new Date(Date.now() + 6 * 60 * 60_000).toISOString(),
            updated_at: new Date().toISOString(),
          }),
        },
      );
      if (!patch.ok) throw new Error("worker_enrichment_handoff_local_defer_" + patch.status);
      accepted += 1;
    } catch (error) {
      const message = error instanceof Error ? error.message.slice(0, 300) : "worker_enrichment_handoff_failed";
      const delayMinutes = Math.min(360, Math.pow(2, Math.max(0, Number(job.attempts || 1) - 1)));
      try {
        await dbFetch(
          "product_enrichment_queue?id=eq." + encodeURIComponent(queueId) +
          "&status=eq.processing",
          {
            method: "PATCH",
            body: JSON.stringify({
              status: "pending",
              locked_at: null,
              last_error: message,
              next_attempt_at: new Date(Date.now() + delayMinutes * 60_000).toISOString(),
              updated_at: new Date().toISOString(),
            }),
          },
        );
      } catch { /* stale processing lease remains the recovery path */ }
      retried += 1;
    }
  }
  return { enabled: true, shard_id: shardId, claimed: jobs.length, accepted, retried };
}

async function consumeCoordinatorProductCommands(requestedLimit = 2): Promise<Dict> {
  const config = await loadWorkerCommandConsumerConfig();
  if (config.enabled !== true) {
    return { enabled: false, claimed: 0, acknowledged: 0, retried: 0 };
  }

  const shardId = String(config.shard_id || "");
  const coordinatorRef = String(config.coordinator_project_ref || "");
  const coordinatorToken = String(config.coordinator_token || "");
  if (!/^[a-z][a-z0-9_-]{1,47}$/.test(shardId) ||
      !/^[a-z0-9]{20}$/.test(coordinatorRef) ||
      coordinatorToken.length < 40) {
    throw new Error("worker_command_consumer_identity_invalid");
  }

  const coordinatorBase = "https://" + coordinatorRef +
    ".supabase.co/functions/v1/scraper-cluster-coordinator/v1";
  const authHeaders = {
    "Content-Type": "application/json",
    "x-shard-id": shardId,
    "x-shard-token": coordinatorToken,
  };
  // Claim mutates leases, so keep it single-attempt and use a longer
  // bounded deadline rather than risking a second batch after a lost response.
  const claimResponse = await fetch(coordinatorBase + "/outbox/claim", {
    method: "POST",
    headers: authHeaders,
    body: JSON.stringify({
      limit: Math.max(1, Math.min(20, Math.trunc(requestedLimit || 2))),
      lease_seconds: 90,
    }),
    signal: AbortSignal.timeout(30_000),
  });
  if (!claimResponse.ok) {
    throw new Error("coordinator_command_claim_http_" + claimResponse.status);
  }
  const claimBody = await claimResponse.json() as Dict;
  const events = Array.isArray(claimBody.events) ? claimBody.events as Dict[] : [];
  let acknowledged = 0;
  let retried = 0;

  for (const event of events) {
    const eventId = String(event.event_id || "");
    const leaseToken = String(event.lease_token || "");
    const attempts = Math.max(1, Number(event.attempt_count || 1));
    try {
      if (!eventId || !leaseToken) throw new Error("coordinator_command_lease_missing");
      if (event.event_type === "product.enrichment.apply") {
        const payload = event.payload && typeof event.payload === "object" && !Array.isArray(event.payload)
          ? event.payload as Dict : {};
        if (String(payload.source_shard_id || "") !== shardId) {
          throw new Error("cluster_enrichment_result_wrong_owner");
        }
        const applyResponse = await dbFetch("rpc/apply_scraper_cluster_enrichment_result", {
          method: "POST",
          body: JSON.stringify({ p_payload: payload }),
        });
        if (!applyResponse.ok) {
          throw new Error("worker_enrichment_result_apply_http_" + applyResponse.status);
        }
        const applied = await applyResponse.json() as Dict;
        if (applied.applied !== true && applied.stale !== true) {
          throw new Error("worker_enrichment_result_not_applied");
        }

        const acknowledgeEndpoint = "https://" + coordinatorRef +
          ".supabase.co/functions/v1/scraper-cluster-coordinator/v1/enrichment/ack";
        const acknowledgeResponse = await fetchCoordinatorWithRetry(acknowledgeEndpoint, {
          method: "POST",
          headers: authHeaders,
          body: JSON.stringify({
            source_queue_id: payload.source_queue_id,
            result_sha256: payload.result_sha256,
          }),
        }, 20_000, 2);
        const acknowledgedResult = await acknowledgeResponse.json().catch(() => ({})) as Dict;
        if (!acknowledgeResponse.ok || acknowledgedResult.acknowledged !== true) {
          throw new Error("coordinator_enrichment_handoff_ack_http_" + acknowledgeResponse.status);
        }

        const ackResponse = await fetch(coordinatorBase + "/outbox/ack", {
          method: "POST",
          headers: authHeaders,
          body: JSON.stringify({ event_id: eventId, lease_token: leaseToken }),
          signal: AbortSignal.timeout(20_000),
        });
        const ackBody = await ackResponse.json().catch(() => ({})) as Dict;
        if (!ackResponse.ok || ackBody.acknowledged !== true) {
          throw new Error("coordinator_enrichment_outbox_ack_http_" + ackResponse.status);
        }
        acknowledged += 1;
        continue;
      }
      if (event.event_type !== "product.extract") {
        throw new Error("unsupported_cluster_command_" + String(event.event_type || "unknown"));
      }

      const payload = event.payload && typeof event.payload === "object" && !Array.isArray(event.payload)
        ? event.payload as Dict : {};
      const taskId = String(payload.task_id || "").toLowerCase();
      const taskUrl = String(payload.url || "");
      const expectedDomain = String(event.domain || "").toLowerCase().replace(/^www\./, "");
      const discoveredFrom = normalizeClusterDiscoverySource(payload.discovered_from, expectedDomain);
      const categoryContext = normalizeClusterCategoryContext(payload.category_context, expectedDomain);
      if (!/^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/.test(taskId)) {
        throw new Error("cluster_product_task_id_invalid");
      }
      if (!taskUrl || taskUrl.length > 2048) throw new Error("cluster_product_task_url_invalid");

      const validatedUrl = validateUrl(taskUrl);
      if (workerResultDomain(validatedUrl.toString()) !== expectedDomain) {
        throw new Error("cluster_product_task_domain_mismatch");
      }

      const startingAttempts = Math.max(0, Math.min(9, Math.trunc(Number(payload.starting_attempts || 0))));
      const maxAttempts = Math.max(1, Math.min(10, Math.trunc(Number(payload.max_attempts || 5))));
      const insertResponse = await dbFetch("product_extraction_queue?on_conflict=id", {
        method: "POST",
        headers: { "Prefer": "resolution=ignore-duplicates,return=minimal" },
        body: JSON.stringify([{
          id: taskId,
          url: taskUrl,
          discovered_from: discoveredFrom,
          cluster_category_context: categoryContext,
          status: "pending",
          attempts: startingAttempts,
          max_attempts: maxAttempts,
          next_attempt_at: new Date().toISOString(),
          locked_at: null,
          last_error: null,
          updated_at: new Date().toISOString(),
        }]),
      });
      if (!insertResponse.ok) {
        throw new Error("cluster_product_task_persist_http_" + insertResponse.status);
      }

      // A duplicate command is safe to ack only after the exact task UUID and
      // URL are already durable on this worker. A UUID/URL collision is fatal.
      const verifyResponse = await dbFetch(
        "product_extraction_queue?id=eq." + encodeURIComponent(taskId) +
        "&select=id,url,status,attempts,discovered_from,cluster_category_context&limit=1",
      );
      if (!verifyResponse.ok) {
        throw new Error("cluster_product_task_verify_http_" + verifyResponse.status);
      }
      const rows = await verifyResponse.json();
      if (!Array.isArray(rows) || !rows.length ||
          String(rows[0].url || "") !== taskUrl ||
          String(rows[0].discovered_from || "") !== String(discoveredFrom || "") ||
          !sameClusterCategoryContext(rows[0].cluster_category_context, categoryContext, expectedDomain)) {
        throw new Error("cluster_product_task_idempotency_conflict");
      }

      const ackResponse = await fetch(coordinatorBase + "/outbox/ack", {
        method: "POST",
        headers: authHeaders,
        body: JSON.stringify({ event_id: eventId, lease_token: leaseToken }),
        signal: AbortSignal.timeout(20_000),
      });
      const ackBody = await ackResponse.json().catch(() => ({})) as Dict;
      if (!ackResponse.ok || ackBody.acknowledged !== true) {
        throw new Error("coordinator_command_ack_http_" + ackResponse.status);
      }
      acknowledged += 1;
    } catch (error) {
      const message = error instanceof Error ? error.message.slice(0, 300) : "worker_command_consume_failed";
      if (eventId && leaseToken) {
        try {
          await fetch(coordinatorBase + "/outbox/nack", {
            method: "POST",
            headers: authHeaders,
            body: JSON.stringify({
              event_id: eventId,
              lease_token: leaseToken,
              error: message,
              retry_after_seconds: Math.min(3600, 30 * Math.pow(2, Math.min(7, attempts - 1))),
            }),
            signal: AbortSignal.timeout(20_000),
          });
        } catch { /* lease expiry remains the recovery path */ }
      }
      retried += 1;
    }
  }

  return { enabled: true, shard_id: shardId, claimed: events.length, acknowledged, retried };
}

async function recordWorkerExtractionResult(
  eventType: "product.extraction.completed" | "product.extraction.failed",
  domain: string,
  payload: Dict,
  retryAfterSeconds: number,
): Promise<Dict> {
  let lastError = "worker_result_outbox_record_failed";
  for (let attempt = 0; attempt < 3; attempt += 1) {
    try {
      const response = await dbFetch("rpc/record_scraper_cluster_extraction_result", {
        method: "POST",
        body: JSON.stringify({
          p_event_type: eventType,
          p_domain: domain,
          p_payload: payload,
          p_retry_after_seconds: retryAfterSeconds,
        }),
      });
      if (!response.ok) {
        lastError = "worker_result_outbox_record_http_" + response.status;
        if (response.status < 500 && response.status !== 408 && response.status !== 429) {
          throw new Error(lastError);
        }
      } else {
        const result = await response.json() as Dict;
        if (result.recorded === true) return result;
        throw new Error("worker_result_outbox_record_not_acknowledged");
      }
    } catch (error) {
      lastError = error instanceof Error ? error.message.slice(0, 120) : lastError;
      if (/record_http_(400|401|403|404|409|422)$/.test(lastError)) throw new Error(lastError);
    }
    if (attempt < 2) await new Promise((resolve) => setTimeout(resolve, 250 * (attempt + 1)));
  }
  throw new Error(lastError);
}

function workerResultDomain(url: string): string {
  return new URL(url).hostname.toLowerCase().replace(/^www\./, "");
}

function buildWorkerExtractionResultPayload(job: Dict, data: Dict): Dict {
  const taskId = String(job.id || "").toLowerCase();
  const taskAttempt = Math.trunc(Number(job.attempts || 0));
  const taskUrl = String(job.url || "");
  if (!taskId || !taskUrl || !Number.isInteger(taskAttempt) || taskAttempt < 1) {
    throw new Error("worker_result_task_identity_missing");
  }
  const extraction: Dict = {};
  for (const field of [
    "status", "confidence", "platform", "ean", "name", "brand", "category",
    "subcategory", "image_url", "price", "currency", "evidence", "ai_used",
    "ai_model", "ai_input_tokens", "ai_output_tokens", "fetched_at",
  ]) {
    if (field === "confidence") {
      extraction.confidence = Number(data.confidence ?? 0);
    } else if (field === "evidence") {
      extraction.evidence = data.evidence && typeof data.evidence === "object" && !Array.isArray(data.evidence)
        ? data.evidence : {};
    } else if (field === "status") {
      extraction.status = String(data.status || "partial");
    } else if (data[field] !== undefined) {
      extraction[field] = data[field];
    }
  }
  const allowedMissingFields = new Set(["ean", "name", "brand", "category", "subcategory"]);
  const missingFields = Array.isArray(data.missing_fields)
    ? [...new Set(data.missing_fields.map((value: unknown) => String(value))
      .filter((field: string) => allowedMissingFields.has(field)))]
    : [];
  const pageExcerpt = String(data.enrichment_excerpt || "").slice(0, MAX_AI_CHARS);
  const enrichment = missingFields.length && pageExcerpt
    ? { missing_fields: missingFields, page_excerpt: pageExcerpt }
    : null;
  return {
    schema_version: 1,
    task_id: taskId,
    task_attempt: taskAttempt,
    idempotency_key: "product-extraction:" + taskId + ":" + taskAttempt,
    // The coordinator validates this against the originally claimed queue row.
    // Do not substitute a redirected/final URL here.
    url: taskUrl,
    extraction,
    ...(enrichment ? { enrichment } : {}),
  };
}

function buildWorkerExtractionFailurePayload(job: Dict, code: string, terminal: boolean, retryAfterSeconds: number): Dict {
  const taskId = String(job.id || "").toLowerCase();
  const taskAttempt = Math.trunc(Number(job.attempts || 0));
  const taskUrl = String(job.url || "");
  if (!taskId || !taskUrl || !Number.isInteger(taskAttempt) || taskAttempt < 1) {
    throw new Error("worker_result_task_identity_missing");
  }
  return {
    schema_version: 1,
    task_id: taskId,
    task_attempt: taskAttempt,
    idempotency_key: "product-extraction:" + taskId + ":" + taskAttempt,
    url: taskUrl,
    retry_after_seconds: retryAfterSeconds,
    error: {
      code: String(code).slice(0, 120),
      message: String(code).slice(0, 500),
      terminal,
    },
  };
}

async function publishWorkerResultOutbox(
  config: WorkerResultOutboxConfig | null,
  requestedLimit = 10,
): Promise<Dict> {
  if (!config || config.publishing_enabled !== true) {
    return { enabled: false, claimed: 0, delivered: 0, retried: 0 };
  }
  const shardId = String(config.shard_id || "");
  const coordinatorRef = String(config.coordinator_project_ref || "");
  const coordinatorToken = String(config.coordinator_token || "");
  if (!/^[a-z][a-z0-9_-]{1,47}$/.test(shardId) ||
      !/^[a-z0-9]{20}$/.test(coordinatorRef) ||
      coordinatorToken.length < 40) {
    throw new Error("worker_result_publisher_identity_invalid");
  }

  const claimResponse = await dbFetch("rpc/claim_scraper_cluster_result_outbox", {
    method: "POST",
    body: JSON.stringify({
      p_limit: Math.max(1, Math.min(20, Math.trunc(requestedLimit || 10))),
      p_lease_seconds: 90,
    }),
  });
  if (!claimResponse.ok) throw new Error("worker_result_outbox_claim_failed_" + claimResponse.status);
  const claimedValue = await claimResponse.json();
  const events = Array.isArray(claimedValue) ? claimedValue as Dict[] : [];
  const endpoint = "https://" + coordinatorRef +
    ".supabase.co/functions/v1/scraper-cluster-coordinator/v1/inbox/receive";

  let delivered = 0;
  let retried = 0;
  for (const event of events) {
    const eventId = String(event.event_id || "");
    const leaseToken = String(event.lease_token || "");
    const attempts = Math.max(1, Number(event.attempts || 1));
    if (!eventId || !leaseToken) {
      retried += 1;
      continue;
    }
    try {
      const response = await fetchCoordinatorWithRetry(endpoint, {
        method: "POST",
        headers: {
          "Content-Type": "application/json",
          "x-shard-id": shardId,
          "x-shard-token": coordinatorToken,
        },
        body: JSON.stringify({
          event_id: eventId,
          event_type: event.event_type,
          domain: event.domain,
          payload: event.payload,
        }),
      }, 30_000, 2);
      let responseBody: Dict = {};
      try { responseBody = await response.json() as Dict; } catch { /* status is enough to retry */ }
      if (!response.ok || responseBody.accepted !== true) {
        throw new Error("coordinator_inbox_http_" + response.status);
      }
      const ack = await dbFetch("rpc/ack_scraper_cluster_result_outbox", {
        method: "POST",
        body: JSON.stringify({ p_event_id: eventId, p_lease_token: leaseToken }),
      });
      if (!ack.ok || (await ack.json()) !== true) {
        throw new Error("worker_result_outbox_ack_failed");
      }
      delivered += 1;
    } catch (error) {
      const retrySeconds = Math.min(3600, 30 * Math.pow(2, Math.min(7, attempts - 1)));
      const message = error instanceof Error ? error.message.slice(0, 300) : "coordinator_inbox_delivery_failed";
      try {
        await dbFetch("rpc/release_scraper_cluster_result_outbox", {
          method: "POST",
          body: JSON.stringify({
            p_event_id: eventId,
            p_lease_token: leaseToken,
            p_error: message,
            p_retry_seconds: retrySeconds,
          }),
        });
      } catch { /* lease expiry remains the recovery path */ }
      retried += 1;
    }
  }
  return { enabled: true, claimed: events.length, delivered, retried };
}

async function processQueue(
  batchSize: number,
  enrichmentBatchSize = 1,
  admitLocalCandidates = true,
): Promise<Dict> {
  // Only worker projects have this RPC. The coordinator keeps its existing
  // direct, local extraction queue path until it is deliberately sharded.
  const outboxConfig = await loadWorkerResultOutboxConfig();
  const size = Math.max(1, Math.min(5, Math.trunc(batchSize || 2)));
  let admitted = 0;
  if (admitLocalCandidates) {
    const admissionResponse = await dbFetch("rpc/admit_site_product_candidates", {
      method: "POST",
      body: JSON.stringify({ p_limit: size, p_backlog_limit: 10_000 }),
    });
    if (!admissionResponse.ok) throw new Error("product_candidate_admission_failed_" + admissionResponse.status);
    admitted = Number(await admissionResponse.json()) || 0;
  }
  const claimedResponse = await dbFetch("rpc/claim_product_extraction_jobs", {
    method: "POST",
    body: JSON.stringify({ p_limit: size }),
  });
  if (!claimedResponse.ok) throw new Error("queue_claim_failed_" + claimedResponse.status);
  const claimed = await claimedResponse.json();
  const jobs = Array.isArray(claimed) ? claimed as Dict[] : [];
  const results: Dict[] = [];

  for (const job of jobs) {
    const startedAt = Date.now();
    let data: Dict | null = null;
    let extractionError: unknown = null;
    try {
      const localCatalogContext = await loadCatalogCategoryContext(job.category_id ? String(job.category_id) : null);
      const distributedCatalogContext = normalizeClusterCategoryContext(
        job.cluster_category_context,
        workerResultDomain(String(job.url)),
      );
      const catalogContext = distributedCatalogContext || localCatalogContext;
      data = await extractOne(String(job.url), false, true, catalogContext, outboxConfig);
      if (data.persisted !== true) throw new Error("product_extraction_not_persisted");
    } catch (error) {
      extractionError = error;
    }

    if (!extractionError && data) {
      let enrichmentQueued = false;
      let enrichmentError: string | null = null;
      const missingFields = Array.isArray(data.missing_fields) ? data.missing_fields.map(String) : [];
      // Distributed workers send bounded page evidence with the durable result
      // event. The coordinator materializer creates the central enrichment job;
      // workers without provider credentials must not strand another local queue.
      if (missingFields.length && !outboxConfig) {
        try {
          enrichmentQueued = await enqueueProductEnrichment(
            String(data.url || job.url),
            String(data.domain || new URL(String(job.url)).hostname),
            String(data.enrichment_excerpt || ""),
            missingFields,
            data.evidence?._content_policy?.ai_input_allowed === true,
          );
        } catch (error) {
          enrichmentError = error instanceof Error ? error.message.slice(0, 120) : "enrichment_enqueue_failed";
        }
      }

      if (outboxConfig) {
        try {
          const payload = buildWorkerExtractionResultPayload(job, data);
          const domain = workerResultDomain(String(job.url));
          const recorded = await recordWorkerExtractionResult(
            "product.extraction.completed",
            domain,
            payload,
            60,
          );
          results.push({
            id: job.id,
            status: "completed",
            url: job.url,
            product_status: data.status,
            fields_missing: missingFields,
            enrichment_queued: enrichmentQueued,
            enrichment_error: enrichmentError,
            enrichment_handoff_in_payload: Boolean(outboxConfig && missingFields.length && data.enrichment_excerpt),
            result_outbox_recorded: true,
            result_event_id: recorded.event_id,
            result_duplicate: recorded.duplicate === true,
            diagnostics: data.diagnostics || {},
          });
        } catch (error) {
          // Keep the local queue lease in processing. The next stale-lease
          // recovery can safely retry the same product without falsely
          // marking it complete when no durable event was recorded.
          results.push({
            id: job.id,
            status: "result_record_pending_recovery",
            url: job.url,
            error: error instanceof Error ? error.message.slice(0, 120) : "worker_result_outbox_record_failed",
          });
        }
      } else {
        const queueResponse = await dbFetch("product_extraction_queue?id=eq." + encodeURIComponent(String(job.id)), {
          method: "PATCH",
          body: JSON.stringify({
            status: "completed",
            locked_at: null,
            last_error: null,
            updated_at: new Date().toISOString(),
          }),
        });
        if (!queueResponse.ok) throw new Error("product_queue_complete_" + queueResponse.status);
        results.push({
          id: job.id,
          status: "completed",
          url: job.url,
          product_status: data.status,
          fields_missing: missingFields,
          enrichment_queued: enrichmentQueued,
          enrichment_error: enrichmentError,
          diagnostics: data.diagnostics || {},
        });
      }
      continue;
    }

    const code = extractionError instanceof Error
      ? extractionError.message.slice(0, 120)
      : "unknown_error";
    const rateLimit = /^origin_rate_limited_retry_after_(\d+)$/.exec(code);
    if (rateLimit) {
      const retrySeconds = Math.max(1, Math.min(86_400, Number(rateLimit[1])));
      const nextAttemptAt = new Date(Date.now() + retrySeconds * 1_000).toISOString();
      const currentAttempts = Math.max(0, Number(job.attempts || 1));
      const localPatch = await dbFetch(
        "product_extraction_queue?id=eq." + encodeURIComponent(String(job.id)),
        {
          method: "PATCH",
          body: JSON.stringify({
            status: "pending",
            attempts: Math.max(0, currentAttempts - 1),
            locked_at: null,
            last_error: "origin_rate_limit_deferred",
            next_attempt_at: nextAttemptAt,
            updated_at: new Date().toISOString(),
          }),
        },
      );
      if (!localPatch.ok) {
        results.push({
          id: job.id,
          status: "defer_pending_recovery",
          url: job.url,
          error: "origin_rate_limit_local_defer_failed_" + localPatch.status,
        });
        continue;
      }

      if (outboxConfig?.shard_id && outboxConfig.coordinator_project_ref && outboxConfig.coordinator_token) {
        const endpoint = "https://" + outboxConfig.coordinator_project_ref +
          ".supabase.co/functions/v1/scraper-cluster-coordinator/v1/product/defer";
        try {
          const response = await fetchCoordinatorWithRetry(endpoint, {
            method: "POST",
            headers: {
              "Content-Type": "application/json",
              "x-shard-id": outboxConfig.shard_id,
              "x-shard-token": outboxConfig.coordinator_token,
            },
            body: JSON.stringify({
              task_id: job.id,
              url: job.url,
              retry_after_seconds: retrySeconds,
            }),
          }, 10_000, 1);
          if (!response.ok) {
            throw new Error("coordinator_task_defer_http_" + response.status);
          }
        } catch (error) {
          // The central processing lease is recovered by the dispatcher if this
          // authenticated deferral cannot be confirmed. The local row is safe.
          results.push({
            id: job.id,
            status: "deferred_local_central_recovery_pending",
            url: job.url,
            retry_after_seconds: retrySeconds,
            error: error instanceof Error ? error.message.slice(0, 120) : "coordinator_task_defer_failed",
          });
          continue;
        }
      }

      results.push({
        id: job.id,
        status: "deferred",
        url: job.url,
        retry_after_seconds: retrySeconds,
        attempt_consumed: false,
      });
      continue;
    }

    if (code !== "robots_content_use_immediate" && code !== "robots_visit_time_unenforced" && code !== "robots_visit_time_invalid") {
      try { await persistUrlFallback(String(job.url), code); } catch { /* keep retry state as the source of truth */ }
    }
    let failedDomain = "";
    try { failedDomain = new URL(String(job.url)).hostname.toLowerCase().replace(/^www\./, ""); }
    catch { /* invalid URL already represented by the task error */ }
    try {
      await dbFetch("product_extraction_runs", {
        method: "POST",
        headers: { "Prefer": "return=minimal" },
        body: JSON.stringify({
          url: job.url,
          domain: failedDomain || "unknown",
          status: "failed",
          platform: null,
          ai_used: false,
          ai_input_tokens: 0,
          ai_output_tokens: 0,
          duration_ms: Date.now() - startedAt,
          error_code: code,
        }),
      });
    } catch { /* the task/outbox state remains authoritative */ }

    const attempts = Number(job.attempts || 1);
    const permanentHttpFailure = /^http_(401|403|404)(?:$|_)/i.test(code) ||
      code === "robots_disallow" || code === "robots_content_use_immediate" ||
      code === "robots_visit_time_unenforced" || code === "robots_visit_time_invalid";
    const repeatedEmptyResponse = isEmptyResponseErrorCode(code) && attempts >= 2;
    const terminal = permanentHttpFailure || repeatedEmptyResponse || attempts >= Number(job.max_attempts || 5);
    const nextStatus = terminal ? "failed" : "pending";
    const delayMinutes = Math.min(60, Math.pow(2, Math.max(0, attempts - 1)));
    const retrySeconds = Math.max(30, delayMinutes * 60);

    if (outboxConfig) {
      try {
        const payload = buildWorkerExtractionFailurePayload(job, code, terminal, retrySeconds);
        const recorded = await recordWorkerExtractionResult(
          "product.extraction.failed",
          workerResultDomain(String(job.url)),
          payload,
          retrySeconds,
        );
        results.push({
          id: job.id,
          status: nextStatus,
          url: job.url,
          error: code,
          result_outbox_recorded: true,
          result_event_id: recorded.event_id,
          result_duplicate: recorded.duplicate === true,
        });
      } catch (error) {
        // Do not release/complete the local task if its result was not durably
        // recorded. A later lease recovery re-attempts it without data loss.
        results.push({
          id: job.id,
          status: "result_record_pending_recovery",
          url: job.url,
          error: error instanceof Error ? error.message.slice(0, 120) : "worker_result_outbox_record_failed",
        });
      }
    } else {
      await dbFetch("product_extraction_queue?id=eq." + encodeURIComponent(String(job.id)), {
        method: "PATCH",
        body: JSON.stringify({
          status: nextStatus,
          locked_at: null,
          last_error: code,
          next_attempt_at: new Date(Date.now() + delayMinutes * 60_000).toISOString(),
          updated_at: new Date().toISOString(),
        }),
      });
      results.push({ id: job.id, status: nextStatus, url: job.url, error: code });
    }
  }

  const enrichmentLimit = Math.max(0, Math.min(2, Math.trunc(enrichmentBatchSize)));
  const enrichment = enrichmentLimit ? await processEnrichmentQueue(enrichmentLimit) : { claimed: 0, results: [] };
  const publisher = outboxConfig?.publishing_enabled === true
    ? await publishWorkerResultOutbox(outboxConfig, Math.min(10, Math.max(1, size * 2)))
    : { enabled: false, claimed: 0, delivered: 0, retried: 0 };
  return { admitted, claimed: jobs.length, results, enrichment, result_publisher: publisher };
}

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS_HEADERS });
  if (req.method === "GET") {
    return json({
      service: "universal-product-extractor",
      version: "1.0.0",
      actions: ["extract","enqueue"],
      worker_actions: ["process","process_cluster_worker","consume_cluster_commands","publish_cluster_results","evaluate_strategy_learning"],
      worker: "scheduled",
    });
  }
  if (req.method !== "POST") return json({ error: "method_not_allowed" }, 405);

  const actor = await verifyUserOrWorker(req);
  if (!actor) return json({ error: "unauthorized" }, 401);

  let body: Dict;
  try {
    const raw = await req.text();
    if (raw.length > 60_000) return json({ error: "request_too_large" }, 413);
    body = JSON.parse(raw);
  } catch { return json({ error: "invalid_json" }, 400); }

  const action = String(body.action || "extract");
  try {
    if (action === "process_cluster_worker") {
      if (actor !== "worker") return json({ error: "worker_only" }, 403);
      const commandConfig = await loadWorkerCommandConsumerConfig();
      if (commandConfig.enabled !== true) {
        return json({ enabled: false, reason: "worker_command_consuming_disabled" });
      }
      const consumed = await consumeCoordinatorProductCommands(Number(body.command_batch_size || 2));
      const processed = await processQueue(Number(body.batch_size || 2), 0, false);
      const enrichment_handoff = await submitWorkerEnrichmentHandoffs(1);
      const enrichment_results = await consumeCoordinatorProductCommands(Number(body.command_batch_size || 2));

      // Extraction writes results to the worker's durable local outbox. Publish
      // that outbox in the same runtime tick so the coordinator can materialize
      // the result instead of leaving successful work stranded on the shard.
      const resultPublisherConfig = await loadWorkerResultOutboxConfig();
      const published = await publishWorkerResultOutbox(
        resultPublisherConfig,
        Number(body.result_batch_size || 10),
      );

      const runtimeSuccess = await dbFetch("rpc/record_scraper_cluster_worker_runtime_success", {
        method: "POST",
        body: JSON.stringify({}),
      });
      if (!runtimeSuccess.ok) {
        throw new Error("worker_runtime_success_record_failed_" + runtimeSuccess.status);
      }
      const runtimeSuccessAt = await runtimeSuccess.json();
      if (!runtimeSuccessAt) throw new Error("worker_runtime_success_timestamp_missing");
      return json({ enabled: true, consumed, processed, enrichment_handoff, enrichment_results, published, runtime_success_at: runtimeSuccessAt });
    }
    if (action === "consume_cluster_commands") {
      if (actor !== "worker") return json({ error: "worker_only" }, 403);
      return json(await consumeCoordinatorProductCommands(Number(body.batch_size || 2)));
    }
    if (action === "process") {
      if (actor !== "worker") return json({ error: "worker_only" }, 403);
      return json(await processQueue(Number(body.batch_size || 2), Number(body.enrichment_batch_size ?? 1)));
    }
    if (action === "publish_cluster_results") {
      if (actor !== "worker") return json({ error: "worker_only" }, 403);
      const config = await loadWorkerResultOutboxConfig();
      if (!config) return json({ enabled: false, claimed: 0, delivered: 0, retried: 0 });
      return json(await publishWorkerResultOutbox(config, Number(body.batch_size || 10)));
    }
    if (action === "evaluate_strategy_learning") {
      if (actor !== "worker") return json({ error: "worker_only" }, 403);
      const windowHours = Number(body.window_hours ?? 24);
      const limit = Number(body.limit ?? 800);
      if (!Number.isInteger(windowHours) || windowHours < 1 || windowHours > 48) {
        return json({ error: "strategy_learning_window_hours_out_of_range" }, 400);
      }
      if (!Number.isInteger(limit) || limit < 100 || limit > 800) {
        return json({ error: "strategy_learning_limit_out_of_range" }, 400);
      }
      return json(await runStrategyLearningReport(windowHours, limit));
    }
    if (actor !== "user") return json({ error: "user_auth_required" }, 403);
    if (action === "enqueue") {
      if (!Array.isArray(body.urls)) return json({ error: "urls_array_required" }, 400);
      return json(await enqueue(body.urls.map(String)));
    }
    if (action === "extract") {
      if (typeof body.url !== "string") return json({ error: "url_required" }, 400);
      const useAi = body.use_ai !== false;
      return json(await extractOne(body.url, useAi));
    }
    return json({ error: "unknown_action" }, 400);
  } catch (error) {
    const code = error instanceof Error ? error.message : "unexpected_error";
    const clientError = /invalid_url|unsupported_protocol|credentials|private_host|ipv6_literal|nonstandard_port|maximum_100|no_valid_urls|url_required/.test(code);
    return json({ error: code }, clientError ? 400 : 502);
  }
});
