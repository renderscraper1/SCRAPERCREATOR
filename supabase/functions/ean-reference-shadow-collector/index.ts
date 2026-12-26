import { robotsAllowed } from "../_shared/robots-policy.ts";
import { readLimitedResponseBody } from "../_shared/fetch-diagnostics.ts";
import {
  cleanText,
  deriveUrlFallbackData,
  extractData,
  validGtin,
  validateUrl,
} from "../universal-product-extractor/extraction-core.ts";

type Dict = Record<string, any>;

const CORS_HEADERS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, apikey, content-type, x-worker-token",
  "Access-Control-Allow-Methods": "GET, POST, OPTIONS",
};
const ROBOTS_USER_AGENT = "UniversalProductExtractor";
const EXTRACTOR_USER_AGENT = "Mozilla/5.0 (compatible; UniversalProductExtractor/1.0; +https://supabase.com)";
const MAX_HTML_BYTES = 2_500_000;
const FETCH_TIMEOUT_MS = 12_000;
const MAX_REDIRECTS = 4;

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
  } catch { /* not a JSON secret bag */ }
  return "";
}

function serviceKey(): string {
  return env("SUPABASE_SERVICE_ROLE_KEY") ||
    env("SUPABASE_SECRET_KEY") ||
    parseKeyBag(env("SUPABASE_SECRET_KEYS"));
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

function normalizedHost(host: string): string {
  return host.toLowerCase().replace(/^www\./, "").replace(/\.$/, "");
}

async function fetchHtmlForReference(
  start: URL,
  expectedDomain: string,
): Promise<{ html: string; finalUrl: URL; status: number; contentType: string }> {
  let current = start;
  for (let hop = 0; hop <= MAX_REDIRECTS; hop++) {
    if (normalizedHost(current.hostname) !== normalizedHost(expectedDomain)) {
      throw new Error("cross_domain_redirect");
    }
    if (!(await robotsAllowed(current, ROBOTS_USER_AGENT))) {
      throw new Error("robots_disallow");
    }

    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), FETCH_TIMEOUT_MS);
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
      if (!location || hop === MAX_REDIRECTS) throw new Error("redirect_limit");
      current = validateUrl(location, current);
      continue;
    }

    if (!response.ok) {
      clearTimeout(timer);
      throw new Error("http_" + response.status);
    }
    const contentType = response.headers.get("content-type") || "";
    if (!/text\/html|application\/xhtml\+xml|application\/json/i.test(contentType)) {
      clearTimeout(timer);
      throw new Error("not_html_content");
    }
    if (!response.body) {
      clearTimeout(timer);
      throw new Error("empty_response");
    }

    let bytes: Uint8Array;
    try {
      bytes = await readLimitedResponseBody(response.body, MAX_HTML_BYTES, controller.signal);
    } finally {
      clearTimeout(timer);
    }
    if (!bytes.byteLength) throw new Error("empty_response");
    const html = new TextDecoder("utf-8", { fatal: false }).decode(bytes);
    if (!html.trim()) throw new Error("empty_response");
    return { html, finalUrl: current, status: response.status, contentType };
  }
  throw new Error("redirect_limit");
}

function isPermanentFetchFailure(code: string): boolean {
  return code === "robots_disallow" ||
    code === "cross_domain_redirect" ||
    code === "reference_domain_mismatch" ||
    code === "redirect_limit" ||
    code === "not_html_content" ||
    code === "invalid_url" ||
    code === "unsupported_protocol" ||
    code === "private_host_not_allowed" ||
    code === "url_credentials_not_allowed" ||
    code === "nonstandard_port_not_allowed" ||
    code === "ipv6_literal_not_allowed" ||
    /^http_(401|403|404|410)$/.test(code);
}

async function sha256Hex(value: string): Promise<string> {
  const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(value));
  return [...new Uint8Array(digest)].map((byte) => byte.toString(16).padStart(2, "0")).join("");
}

async function recordResult(job: Dict, result: Dict): Promise<any> {
  return await rpc("record_ean_reference_shadow_result", {
    p_job_id: job.id,
    p_lease_token: job.lease_token,
    p_status: result.status,
    p_http_status: result.http_status ?? null,
    p_error_code: result.error_code ?? null,
    p_extracted_ean: result.extracted_ean ?? null,
    p_extracted_ean_checksum_valid: result.extracted_ean_checksum_valid ?? null,
    p_selected_ean_method: result.selected_ean_method ?? null,
    p_ean_strategy_trials: result.ean_strategy_trials ?? [],
    p_page_sha256: result.page_sha256 ?? null,
    p_duration_ms: result.duration_ms ?? null,
  });
}

async function collectOne(job: Dict): Promise<Dict> {
  const startedAt = Date.now();
  try {
    const startUrl = validateUrl(String(job.reference_url || ""));
    const expectedDomain = String(job.reference_domain || "").toLowerCase().replace(/^www\./, "");
    if (!expectedDomain || normalizedHost(startUrl.hostname) !== normalizedHost(expectedDomain)) {
      throw new Error("reference_domain_mismatch");
    }

    const fetched = await fetchHtmlForReference(startUrl, expectedDomain);
    const extracted = extractData(fetched.html, fetched.finalUrl, { forceStrategyShadow: true });
    const fields = extracted.fields as Dict;
    const evidence = extracted.evidence as Dict;
    const fallback = deriveUrlFallbackData(fetched.finalUrl.toString());

    if (!fields.ean && fallback.ean) {
      fields.ean = fallback.ean;
      evidence.ean = { method: "product_url_gtin", confidence: 0.93 };
    }

    const shadowTrials = evidence._strategy_trials as Dict | undefined;
    const allTrials = Array.isArray(shadowTrials?.trials) ? shadowTrials.trials as Dict[] : [];
    const eanTrials = allTrials.filter((trial) => trial.field === "ean" && trial.attempted === true);
    if (evidence._strategy_shadow?.sampled !== true || !eanTrials.length) {
      throw new Error("shadow_trials_missing");
    }

    const extractedEan = cleanText(fields.ean).slice(0, 24) || null;
    const validEan = validGtin(extractedEan || "");
    const result = {
      status: "succeeded",
      http_status: fetched.status,
      extracted_ean: extractedEan,
      extracted_ean_checksum_valid: Boolean(validEan),
      selected_ean_method: String(evidence.ean?.method || "").slice(0, 96) || null,
      ean_strategy_trials: eanTrials,
      page_sha256: await sha256Hex(fetched.html),
      duration_ms: Math.max(0, Math.min(60_000, Date.now() - startedAt)),
    };
    const persisted = await recordResult(job, result);
    return {
      id: job.id,
      domain: expectedDomain,
      status: persisted?.status || "succeeded",
      http_status: fetched.status,
      trial_methods: eanTrials.length,
      extracted_ean_checksum_valid: Boolean(validEan),
      duration_ms: result.duration_ms,
    };
  } catch (error) {
    const code = (error instanceof Error ? error.message : "unexpected_error")
      .toLowerCase().replace(/[^a-z0-9_]+/g, "_").slice(0, 64) || "unexpected_error";
    const permanent = isPermanentFetchFailure(code);
    const persisted = await recordResult(job, {
      status: permanent ? "blocked" : "failed",
      error_code: code,
      http_status: /^http_(\d{3})$/.test(code) ? Number(code.slice(5)) : null,
      duration_ms: Math.max(0, Math.min(60_000, Date.now() - startedAt)),
    });
    return {
      id: job.id,
      domain: String(job.reference_domain || ""),
      status: persisted?.status || (permanent ? "blocked" : "failed"),
      error_code: code,
      duration_ms: Math.max(0, Math.min(60_000, Date.now() - startedAt)),
    };
  }
}

async function prepareCampaign(): Promise<Dict> {
  return await rpc("prepare_ean_reference_shadow_collection", { p_limit: 300 });
}

async function campaignStatus(): Promise<Dict> {
  return await rpc("get_ean_reference_shadow_collection_status");
}

async function collectBatch(batchSize: number): Promise<Dict> {
  // Preparation scans the independent reference/view join and should happen
  // only once. Re-running it before every batch repeats an expensive query.
  const existingStatus = await campaignStatus();
  const prepared = Number(existingStatus?.total || 0) > 0
    ? {
      inserted: 0,
      total: Number(existingStatus.total || 0),
      pending: Number(existingStatus.pending || 0),
      succeeded: Number(existingStatus.succeeded || 0),
      selection: "existing_campaign",
      campaign_limit: 300,
      network_requests_performed: 0,
    }
    : await prepareCampaign();
  const jobs = await rpc("claim_ean_reference_shadow_jobs", {
    p_batch_size: batchSize,
    p_lease_seconds: 180,
  });
  if (!Array.isArray(jobs)) throw new Error("ean_shadow_claim_invalid_response");

  const results: Dict[] = [];
  for (let index = 0; index < jobs.length; index++) {
    if (index > 0) await new Promise((resolve) => setTimeout(resolve, 1_500));
    results.push(await collectOne(jobs[index]));
  }

  return {
    prepared,
    claimed: jobs.length,
    results,
    status: await campaignStatus(),
    safeguards: {
      worker_only: true,
      on_demand_only: true,
      max_batch_size: 5,
      one_url_per_domain_per_batch: true,
      successful_domain_cooldown_seconds: 300,
      robots_respected: true,
      cross_domain_redirects_blocked: true,
      gemini_used: false,
      product_extractions_written: false,
      normal_queues_touched: false,
      cron_changed: false,
      precedence_changed: false,
      html_retained: false,
      only_ean_shadow_trials_retained: true,
    },
  };
}

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS_HEADERS });
  if (req.method === "GET") {
    return json({
      service: "ean-reference-shadow-collector",
      version: "1.0.0",
      actions: ["prepare", "collect", "status"],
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
  } catch {
    return json({ error: "invalid_json" }, 400);
  }

  const action = String(body.action || "status");
  try {
    if (action === "prepare") return json(await prepareCampaign());
    if (action === "status") return json(await campaignStatus());
    if (action === "collect") {
      const batchSize = Number(body.batch_size ?? 3);
      if (!Number.isInteger(batchSize) || batchSize < 1 || batchSize > 5) {
        return json({ error: "ean_shadow_batch_size_out_of_range" }, 400);
      }
      return json(await collectBatch(batchSize));
    }
    return json({ error: "unknown_action" }, 400);
  } catch (error) {
    const code = error instanceof Error ? error.message : "unexpected_error";
    return json({ error: code }, 502);
  }
});
