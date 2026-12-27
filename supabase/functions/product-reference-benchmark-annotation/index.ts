import {
  canAnnotate,
  canAnnotateRound,
  canFinalize,
  canViewAdjudicationContext,
  hasSpoofedReviewerIdentity,
} from "./policy.ts";

type JsonObject = Record<string, unknown>;
type Reviewer = { annotator_id: string; reviewer_role: string };

const ALLOWED_FIELDS = new Set([
  "name", "brand", "category", "subcategory", "price", "currency",
  "image", "ean_visible_on_page", "product_gtin_identity",
]);
const ALLOWED_AVAILABILITY = new Set([
  "present", "absent_not_published", "not_applicable", "indeterminate",
]);
const UUID_PATTERN = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;
const REVIEW_GUIDELINE_VERSION = "human-review-guideline-v1";
const CORS_HEADERS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, apikey, content-type, x-client-info",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

function json(data: unknown, status = 200): Response {
  return new Response(JSON.stringify(data), {
    status,
    headers: { ...CORS_HEADERS, "Content-Type": "application/json; charset=utf-8" },
  });
}

function env(name: string): string {
  return (Deno.env.get(name) || "").trim();
}

function serviceKey(): string {
  const direct = env("SUPABASE_SECRET_KEY") || env("SUPABASE_SERVICE_ROLE_KEY");
  if (direct) return direct;
  try {
    const bag = JSON.parse(env("SUPABASE_SECRET_KEYS"));
    if (typeof bag === "string") return bag;
    if (bag && typeof bag === "object") {
      const value = bag.default || Object.values(bag)[0];
      if (typeof value === "string") return value;
    }
  } catch { /* no service key bag configured */ }
  return "";
}

function publicKey(): string {
  return env("SUPABASE_ANON_KEY") || env("SUPABASE_PUBLISHABLE_KEY");
}

function isObject(value: unknown): value is JsonObject {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

async function parseJson(response: Response): Promise<unknown> {
  try { return await response.json(); } catch { return null; }
}

async function resolveReviewer(
  baseUrl: string,
  anonKey: string,
  bearer: string,
): Promise<{ reviewer: Reviewer | null; status: number }> {
  const response = await fetch(
    baseUrl + "/rest/v1/rpc/get_current_product_reference_benchmark_reviewer",
    {
      method: "POST",
      headers: {
        apikey: anonKey,
        Authorization: bearer,
        "Content-Type": "application/json",
      },
      body: "{}",
    },
  );
  if (!response.ok) {
    return { reviewer: null, status: response.status === 401 ? 401 : 403 };
  }
  const result = await parseJson(response);
  if (!Array.isArray(result) || result.length !== 1 || !isObject(result[0])) {
    return { reviewer: null, status: 403 };
  }
  const row = result[0] as Record<string, unknown>;
  if (typeof row.annotator_id !== "string" ||
      !row.annotator_id.startsWith("auth:") ||
      typeof row.reviewer_role !== "string") {
    return { reviewer: null, status: 403 };
  }
  return {
    reviewer: { annotator_id: row.annotator_id, reviewer_role: row.reviewer_role },
    status: 200,
  };
}

async function serviceRpc(
  baseUrl: string,
  key: string,
  name: string,
  args: JsonObject,
): Promise<Response> {
  return await fetch(baseUrl + "/rest/v1/rpc/" + name, {
    method: "POST",
    headers: {
      apikey: key,
      Authorization: "Bearer " + key,
      "Content-Type": "application/json",
    },
    body: JSON.stringify(args),
  });
}

function validCommonFields(body: JsonObject): boolean {
  return typeof body.page_id === "string" &&
    UUID_PATTERN.test(body.page_id) &&
    typeof body.field_name === "string" &&
    ALLOWED_FIELDS.has(body.field_name) &&
    Number.isInteger(body.annotation_round ?? 1) &&
    Number(body.annotation_round ?? 1) >= 1 &&
    Number(body.annotation_round ?? 1) <= 5;
}

async function handler(request: Request): Promise<Response> {
  if (request.method === "OPTIONS") {
    return new Response(null, { status: 204, headers: CORS_HEADERS });
  }
  if (request.method !== "POST") return json({ error: "method_not_allowed" }, 405);

  const authorization = request.headers.get("authorization") || "";
  if (!/^Bearer\s+\S+$/i.test(authorization)) return json({ error: "authentication_required" }, 401);

  const contentLength = Number(request.headers.get("content-length") || 0);
  if (Number.isFinite(contentLength) && contentLength > 32_768) {
    return json({ error: "request_too_large" }, 413);
  }

  const baseUrl = env("SUPABASE_URL").replace(/\/$/, "");
  const anonKey = publicKey();
  const service = serviceKey();
  if (!baseUrl || !anonKey || !service) {
    return json({ error: "reviewer_service_not_configured" }, 503);
  }

  let rawBody = "";
  try { rawBody = await request.text(); } catch {
    return json({ error: "invalid_request_body" }, 400);
  }
  if (rawBody.length > 32_768) return json({ error: "request_too_large" }, 413);

  let bodyValue: unknown;
  try { bodyValue = JSON.parse(rawBody); } catch {
    return json({ error: "invalid_json" }, 400);
  }
  if (!isObject(bodyValue)) return json({ error: "invalid_request" }, 400);
  const body = bodyValue;

  if (hasSpoofedReviewerIdentity(body)) {
    return json({ error: "reviewer_identity_is_server_assigned" }, 400);
  }

  const resolved = await resolveReviewer(baseUrl, anonKey, authorization);
  if (!resolved.reviewer) {
    return json({ error: resolved.status === 401 ? "invalid_authentication" : "reviewer_not_authorized" }, resolved.status);
  }
  const reviewer = resolved.reviewer;

  if (body.action === "annotate") {
    if (!validCommonFields(body)) return json({ error: "invalid_annotation_payload" }, 400);
    if (!canAnnotateRound(reviewer.reviewer_role, Number(body.annotation_round ?? 1))) {
      return json({ error: "adjudication_round_requires_adjudicator" }, 403);
    }
    if (!canAnnotate(reviewer.reviewer_role)) return json({ error: "annotation_permission_denied" }, 403);
    if (
        typeof body.availability_status !== "string" ||
        !ALLOWED_AVAILABILITY.has(body.availability_status) ||
        typeof body.source_scope !== "string" ||
        typeof body.source_url !== "string" ||
        typeof body.evidence_excerpt !== "string" ||
        typeof body.evidence_locator !== "string" ||
        !(body.evidence_page_sha256 === null || typeof body.evidence_page_sha256 === "string")) {
      return json({ error: "invalid_annotation_payload" }, 400);
    }

    const rpc = await serviceRpc(baseUrl, service,
      "record_product_reference_field_annotation", {
        p_page_id: body.page_id,
        p_field_name: body.field_name,
        p_annotator_id: reviewer.annotator_id,
        p_annotation_round: Number(body.annotation_round ?? 1),
        p_availability_status: body.availability_status,
        p_observed_value: body.observed_value ?? null,
        p_normalized_value: body.normalized_value ?? null,
        p_source_scope: body.source_scope,
        p_source_url: body.source_url,
        p_evidence_excerpt: body.evidence_excerpt,
        p_evidence_locator: body.evidence_locator,
        p_evidence_page_sha256: body.evidence_page_sha256,
        p_annotator_type: "human",
        p_annotator_version: REVIEW_GUIDELINE_VERSION,
      });
    if (!rpc.ok) return json({ error: "annotation_rejected" }, 422);
    return json({ ok: true, annotation_id: await parseJson(rpc) });
  }

  if (body.action === "get_adjudication_context") {
    if (!canViewAdjudicationContext(reviewer.reviewer_role)) {
      return json({ error: "adjudication_context_permission_denied" }, 403);
    }
    if (!validCommonFields(body)) return json({ error: "invalid_adjudication_context_request" }, 400);
    const rpc = await serviceRpc(baseUrl, service,
      "list_product_reference_field_annotations_for_adjudication", {
        p_page_id: body.page_id,
        p_field_name: body.field_name,
        p_annotation_round: Number(body.annotation_round ?? 1),
      });
    if (!rpc.ok) return json({ error: "adjudication_context_unavailable" }, 422);
    const annotations = await parseJson(rpc);
    if (!Array.isArray(annotations)) return json({ error: "adjudication_context_unavailable" }, 502);
    return json({ ok: true, annotations });
  }

  if (body.action === "finalize") {
    if (!canFinalize(reviewer.reviewer_role)) return json({ error: "finalization_permission_denied" }, 403);
    if (!validCommonFields(body)) return json({ error: "invalid_finalization_payload" }, 400);
    const selected = body.selected_annotation_id;
    if (selected !== undefined && selected !== null &&
        (typeof selected !== "string" || !UUID_PATTERN.test(selected))) {
      return json({ error: "invalid_selected_annotation_id" }, 400);
    }
    const hasAdjudication = typeof selected === "string";
    const rpc = await serviceRpc(baseUrl, service,
      "finalize_product_reference_field_label", {
        p_page_id: body.page_id,
        p_field_name: body.field_name,
        p_annotation_round: Number(body.annotation_round ?? 1),
        p_adjudicator_id: hasAdjudication ? reviewer.annotator_id : null,
        p_selected_annotation_id: hasAdjudication ? selected : null,
      });
    if (!rpc.ok) return json({ error: "finalization_rejected" }, 422);
    return json({ ok: true, result: await parseJson(rpc) });
  }

  return json({ error: "unsupported_action" }, 400);
}

if (import.meta.main) Deno.serve(handler);
