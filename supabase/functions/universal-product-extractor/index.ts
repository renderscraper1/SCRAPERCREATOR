import { robotsAllowed as sharedRobotsAllowed } from "../_shared/robots-policy.ts";
import { emptyResponseErrorCode, isEmptyResponseErrorCode, readLimitedResponseBody } from "../_shared/fetch-diagnostics.ts";
import { buildEvidenceAwareEnrichmentContext, estimateGeminiInputTokenReservation, missingProductFields } from "../_shared/enrichment-planning.ts";
import { shouldWriteExtractionRun, type ExtractionRunOrigin } from "../_shared/extraction-run-policy.ts";
import {
  validateUrl, decodeEntities, cleanText, parsePriceValue, validGtin,
  deriveUrlFallbackData, firstValue, firstStructuredValue, walk, productType,
  parseScripts, fromProductObject, extractMeta, extractItemprops, breadcrumbPath,
  splitCategory, detectPlatform, extractData, visibleText, confidenceScore,
  isUsableProductBrand, isUsableProductCategory,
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

async function fetchHtml(start: URL): Promise<{ html: string; finalUrl: URL; status: number; contentType: string }> {
  let current = start;
  for (let hop = 0; hop <= 4; hop++) {
    if (!(await sharedRobotsAllowed(current, ROBOTS_USER_AGENT))) throw new Error("robots_disallow");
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
    return { html, finalUrl: current, status: response.status, contentType };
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

async function loadSiteProfile(domain: string): Promise<Dict | null> {
  try {
    const response = await dbFetch("site_profiles?domain=eq." + encodeURIComponent(domain) + "&select=platform,hints,ean_locations&limit=1");
    if (!response.ok) return null;
    const rows = await response.json();
    return Array.isArray(rows) && rows.length ? rows[0] : null;
  } catch { return null; }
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


async function reserveGeminiBudget(inputTokens: number, outputTokens = 180): Promise<boolean> {
  const inputBudget = Math.max(2_400, Number(env("GEMINI_DAILY_INPUT_TOKEN_BUDGET") || 80_000));
  const outputBudget = Math.max(180, Number(env("GEMINI_DAILY_OUTPUT_TOKEN_BUDGET") || 10_000));
  const reservedInput = Math.max(512, Math.min(4_000, Math.ceil(Number(inputTokens) || 0)));
  const reservedOutput = Math.max(1, Math.min(180, Math.ceil(Number(outputTokens) || 0)));
  try {
    const response = await dbFetch("rpc/reserve_gemini_daily_budget", {
      method: "POST",
      body: JSON.stringify({
        p_input_tokens: reservedInput,
        p_output_tokens: reservedOutput,
        p_daily_input_budget: inputBudget,
        p_daily_output_budget: outputBudget,
      }),
    });
    if (!response.ok) return false;
    return (await response.json()) === true;
  } catch { return false; }
}

async function geminiFallback(url: string, fields: Dict, pageExcerpt: string): Promise<Dict> {
  const apiKey = env("GEMINI_API_KEY");
  if (!apiKey) return { used: false, error: "gemini_api_key_not_configured", input_tokens: 0, output_tokens: 0 };
  const missing = ["ean","name","brand","category","subcategory"].filter((key) => !fields[key]);
  if (!missing.length) return { used: false, error: null, input_tokens: 0, output_tokens: 0 };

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

  if (!(await reserveGeminiBudget(estimateGeminiInputTokenReservation(prompt), 180))) {
    return { used: false, error: "gemini_daily_budget_exhausted_or_unavailable", input_tokens: 0, output_tokens: 0 };
  }

  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), 10_000);
  try {
    const response = await fetch("https://generativelanguage.googleapis.com/v1beta/models/" + encodeURIComponent(model) + ":generateContent", {
      method: "POST",
      signal: controller.signal,
      headers: { "Content-Type": "application/json", "x-goog-api-key": apiKey },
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
      const code = response.status === 429 ? "gemini_rate_limited" :
        response.status === 403 ? "gemini_permission_denied" :
        response.status === 404 ? "gemini_model_not_found" : "gemini_http_" + response.status;
      return { used: true, error: code, model, input_tokens: 0, output_tokens: 0 };
    }
    const body = await response.json();
    const text = body?.candidates?.[0]?.content?.parts?.map((p: Dict) => p.text || "").join("") || "";
    let parsed: Dict = {};
    try { parsed = JSON.parse(text); } catch {
      const candidate = text.match(/\{[\s\S]*\}/);
      if (candidate) { try { parsed = JSON.parse(candidate[0]); } catch { parsed = {}; } }
    }
    const usage = body?.usageMetadata || {};
    const inputTokens = Number(usage.promptTokenCount || 0);
    const outputTokens = Number(usage.candidatesTokenCount || 0);
    const enriched: Dict = {};
    for (const key of ["ean","name","brand","category","subcategory"]) {
      const value = cleanText(parsed[key]);
      if (fields[key]) continue;
      if (key === "ean") {
        const valid = validGtin(value);
        if (valid && pageExcerpt.includes(valid)) enriched.ean = valid;
      } else if (key === "brand") {
        if (value && isUsableProductBrand(value, new URL(url))) enriched.brand = value;
      } else if (key === "category" || key === "subcategory") {
        if (value && isUsableProductCategory(value)) enriched[key] = value;
      } else if (value) enriched[key] = value;
    }
    return { used: true, error: null, model, input_tokens: inputTokens, output_tokens: outputTokens, fields: enriched };
  } catch (error) {
    return { used: true, error: error instanceof Error && error.name === "AbortError" ? "gemini_timeout" : "gemini_request_failed",
      model, input_tokens: 0, output_tokens: 0 };
  } finally {
    clearTimeout(timer);
  }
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

async function extractOne(inputUrl: string, useAi = true, includeEnrichmentExcerpt = false, catalogContext: Dict | null = null): Promise<Dict> {
  const started = Date.now();
  const startUrl = validateUrl(inputUrl);
  const fetched = await fetchHtml(startUrl);
  const finalUrl = fetched.finalUrl;
  const host = finalUrl.hostname.toLowerCase().replace(/^www\./, "");
  const profile = await loadSiteProfile(host);
  const extracted = extractData(fetched.html, finalUrl);
  const fields = extracted.fields;
  const platform = detectPlatform(fetched.html, new Headers(), profile?.platform);
  const evidence = extracted.evidence;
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

  const excerpt = visibleText(fetched.html);
  const needsAi = ["ean","name","brand","category","subcategory"].some((key) => !fields[key]);
  const ai = useAi && needsAi
    ? await geminiFallback(finalUrl.toString(), fields, excerpt)
    : { used: false, error: null, input_tokens: 0, output_tokens: 0 };

  if (ai.fields) {
    for (const [key, value] of Object.entries(ai.fields)) {
      if (!fields[key] && value) {
        fields[key] = value;
        evidence[key] = { method: "gemini_evidence_limited_fallback", confidence: 0.62 };
      }
    }
  }

  const required = ["ean","name","brand","category","subcategory"];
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
    ...(includeEnrichmentExcerpt ? { enrichment_excerpt: excerpt } : {}),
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

function nextGeminiBudgetReset(): string {
  const retryAt=new Date();
  retryAt.setUTCDate(retryAt.getUTCDate()+1);
  retryAt.setUTCHours(0,5,0,0);
  return retryAt.toISOString();
}
async function enqueueProductEnrichment(url:string,domain:string,pageExcerpt:string,missingFields:string[]):Promise<boolean>{
  const missing=[...new Set(missingFields)].filter((key)=>["ean","name","brand","category","subcategory"].includes(key));
  const excerpt=String(pageExcerpt||"").slice(0,MAX_AI_CHARS);
  if(!url||!domain||!missing.length||!excerpt)return false;
  const now=new Date().toISOString();
  const response=await dbFetch("product_enrichment_queue?on_conflict=url",{
    method:"POST",headers:{"Prefer":"resolution=merge-duplicates,return=minimal"},
    body:JSON.stringify([{url,domain,page_excerpt:excerpt,missing_fields:missing,status:"pending",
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
      // The service-only enriched view supplies conservative, GTIN-verified
      // peer resolutions. They guide enrichment but never overwrite source data.
      const productResponse=await dbFetch("product_extractions_enriched?url=eq."+encodeURIComponent(job.url)+"&select=*&limit=1");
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
      const missingBefore=missingProductFields(fieldsForAi);
      if(!missingBefore.length){
        const queueResponse=await dbFetch("product_enrichment_queue?id=eq."+encodeURIComponent(job.id),{
          method:"PATCH",body:JSON.stringify({status:"completed",locked_at:null,last_error:null,page_excerpt:"",
            missing_fields:[],updated_at:new Date().toISOString()}),
        });
        if(!queueResponse.ok)throw new Error("enrichment_queue_update_"+queueResponse.status);
        results.push({id:job.id,url:job.url,status:"resolved_by_existing_evidence",
          peer_resolved_fields:peerResolvedFields,raw_fields_missing:missingProductFields(rawFields)});
        continue;
      }

      const ai=await geminiFallback(String(job.url),fieldsForAi,String(job.page_excerpt||""));
      const aiError=String(ai.error||"");
      if(aiError==="gemini_daily_budget_exhausted_or_unavailable"||aiError==="gemini_api_key_not_configured"){
        const retryAt=nextGeminiBudgetReset();
        await dbFetch("product_enrichment_queue?id=eq."+encodeURIComponent(job.id),{
          method:"PATCH",body:JSON.stringify({status:"pending",attempts:Math.max(0,Number(job.attempts||1)-1),
            locked_at:null,last_error:aiError,next_attempt_at:retryAt,updated_at:new Date().toISOString()}),
        });
        results.push({id:job.id,url:job.url,status:"deferred_until_budget_reset",retry_at:retryAt,error:aiError,
          peer_resolved_fields:peerResolvedFields});
        continue;
      }
      const retryable=/^(gemini_rate_limited|gemini_timeout|gemini_request_failed|gemini_http_(408|429|500|502|503|504))$/.test(aiError);
      if(retryable){
        const attempts=Number(job.attempts||1),maxAttempts=Number(job.max_attempts||8);
        const nextStatus=attempts>=maxAttempts?"failed":"pending";
        const delayMinutes=Math.min(360,Math.pow(2,Math.max(0,attempts-1)));
        await dbFetch("product_enrichment_queue?id=eq."+encodeURIComponent(job.id),{
          method:"PATCH",body:JSON.stringify({status:nextStatus,locked_at:null,last_error:aiError,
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

      const evidence=record.evidence&&typeof record.evidence==="object"?{...record.evidence}:{};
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
        last_error:effectiveMissing.length?"ai_returned_no_new_evidence":null,updated_at:now,fetched_at:now,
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
        method:"PATCH",body:JSON.stringify({status:"completed",locked_at:null,last_error:null,page_excerpt:"",
          missing_fields:effectiveMissing,updated_at:now}),
      });
      if(!queueResponse.ok)throw new Error("enrichment_queue_update_"+queueResponse.status);
      results.push({id:job.id,url:job.url,status:"completed",product_status:rawStatus,
        fields_missing:effectiveMissing,raw_fields_missing:rawMissing,peer_resolved_fields:peerResolvedFields,
        ai_used:Boolean(ai.used),duration_ms:Date.now()-startedAt});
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
async function processQueue(batchSize: number, enrichmentBatchSize = 1): Promise<Dict> {
  const size = Math.max(1, Math.min(5, Math.trunc(batchSize || 2)));
  const admissionResponse = await dbFetch("rpc/admit_site_product_candidates", {
    method: "POST",
    body: JSON.stringify({ p_limit: size, p_backlog_limit: 10_000 }),
  });
  if (!admissionResponse.ok) throw new Error("product_candidate_admission_failed_" + admissionResponse.status);
  const admitted = Number(await admissionResponse.json()) || 0;
  const claimedResponse = await dbFetch("rpc/claim_product_extraction_jobs", {
    method: "POST",
    body: JSON.stringify({ p_limit: size }),
  });
  if (!claimedResponse.ok) throw new Error("queue_claim_failed_" + claimedResponse.status);
  const claimed = await claimedResponse.json();
  const jobs = Array.isArray(claimed) ? claimed : [];
  const results: Dict[] = [];
  for (const job of jobs) {
    const startedAt = Date.now();
    try {
      // Catalog labels come from a previously validated listing page.
      // Deterministic extraction never waits on the AI budget.
      const catalogContext = await loadCatalogCategoryContext(job.category_id ? String(job.category_id) : null);
      const data = await extractOne(job.url, false, true, catalogContext);
      let enrichmentQueued = false;
      const missingFields = Array.isArray(data.missing_fields) ? data.missing_fields.map(String) : [];
      if (data.persisted && missingFields.length) {
        enrichmentQueued = await enqueueProductEnrichment(
          String(data.url || job.url), String(data.domain || new URL(job.url).hostname),
          String(data.enrichment_excerpt || ""), missingFields,
        );
      }
      const queueResponse = await dbFetch("product_extraction_queue?id=eq." + encodeURIComponent(job.id), {
        method: "PATCH",
        body: JSON.stringify({ status:"completed",locked_at:null,last_error:null,updated_at:new Date().toISOString() }),
      });
      if (!queueResponse.ok) throw new Error("product_queue_complete_" + queueResponse.status);
      results.push({id:job.id,status:"completed",url:job.url,product_status:data.status,
        fields_missing:missingFields,enrichment_queued:enrichmentQueued,
        diagnostics:data.diagnostics||{}});
    } catch (error) {
      const code = error instanceof Error ? error.message.slice(0,120) : "unknown_error";
      // Persist only product identifiers/name explicitly encoded in the URL when fetching fails.
      try { await persistUrlFallback(job.url, code); } catch { /* preserve the worker retry path */ }
      let failedDomain = "";
      try { failedDomain = new URL(job.url).hostname.toLowerCase().replace(/^www\\./, ""); } catch { /* invalid URL already logged below */ }
      try {
        await dbFetch("product_extraction_runs", {
          method:"POST",headers:{"Prefer":"return=minimal"},
          body:JSON.stringify({url:job.url,domain:failedDomain||"unknown",status:"failed",
            platform:null,ai_used:false,ai_input_tokens:0,ai_output_tokens:0,
            duration_ms:Date.now()-startedAt,error_code:code}),
        });
      } catch { /* queue state remains the source of truth */ }
      const attempts=Number(job.attempts||1);
      // Access-denied and not-found responses are terminal; do not repeatedly
      // hit stores that block scraping or product URLs that no longer exist.
      const permanentHttpFailure=/^http_(401|403|404)(?:$|_)/i.test(code) || code==="robots_disallow";
      // Empty HTTP 200 bodies are retried once, then stopped to avoid
      // repeatedly requesting a store that consistently returns no content.
      const repeatedEmptyResponse=isEmptyResponseErrorCode(code) && attempts>=2;
      const nextStatus=(permanentHttpFailure||repeatedEmptyResponse||attempts>=Number(job.max_attempts||5))?"failed":"pending";
      const delayMinutes=Math.min(60,Math.pow(2,Math.max(0,attempts-1)));
      await dbFetch("product_extraction_queue?id=eq."+encodeURIComponent(job.id),{
        method:"PATCH",body:JSON.stringify({status:nextStatus,locked_at:null,last_error:code,
          next_attempt_at:new Date(Date.now()+delayMinutes*60_000).toISOString(),updated_at:new Date().toISOString()}),
      });
      results.push({id:job.id,status:nextStatus,url:job.url,error:code});
    }
  }
  const enrichmentLimit=Math.max(0,Math.min(2,Math.trunc(enrichmentBatchSize)));
  const enrichment=enrichmentLimit?await processEnrichmentQueue(enrichmentLimit):{claimed:0,results:[]};
  return {admitted,claimed:jobs.length,results,enrichment};
}
Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS_HEADERS });
  if (req.method === "GET") {
    return json({ service: "universal-product-extractor", version: "1.0.0", actions: ["extract","enqueue"], worker: "scheduled" });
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
    if (action === "process") {
      if (actor !== "worker") return json({ error: "worker_only" }, 403);
      return json(await processQueue(Number(body.batch_size || 2), Number(body.enrichment_batch_size ?? 1)));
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
