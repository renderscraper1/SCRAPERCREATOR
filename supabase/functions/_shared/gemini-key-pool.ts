export interface GeminiCredentialConfig {
  id: string;
  label: string;
  projectId: string;
  apiKey: string;
  enabled: boolean;
  rpmLimit: number;
  tpmLimit: number;
  rpdLimit: number;
  dailyInputTokenBudget: number;
  dailyOutputTokenBudget: number;
}

export interface GeminiFailurePolicy {
  errorCode: string;
  cooldownSeconds: number;
  credentialCooldownSeconds: number;
  retryAt: string | null;
  outcome: string;
}

function positiveInt(value: unknown, fallback: number): number {
  const parsed = Number(value);
  return Number.isSafeInteger(parsed) && parsed >= 0 ? parsed : fallback;
}

function positiveBudget(value: unknown, fallback: number): number {
  const parsed = Number(value);
  return Number.isSafeInteger(parsed) && parsed > 0 ? parsed : fallback;
}

function normalizeProjectIdentifier(value: unknown): string {
  const raw = String(value ?? "").trim();
  if (!raw) return "";
  // AI Studio labels the project resource as "projects/123456789".
  // The numeric project number is sufficient as a stable quota bucket key;
  // the API request itself is authenticated by the matching API key.
  const resourceMatch = /^projects\/([^/]+)$/.exec(raw);
  return resourceMatch ? resourceMatch[1] : raw;
}

function getObjectValue(object: Record<string, unknown>, keys: string[]): unknown {
  for (const key of keys) {
    const value = object[key];
    if (value !== undefined && value !== null && value !== "") return value;
  }
  return undefined;
}

/**
 * Parses GEMINI_API_KEYS without ever exposing credential material to callers.
 * Quota is grouped by Google Cloud project_id, because Google's limits apply
 * per project rather than per API key.
 */
export function parseGeminiCredentials(
  rawPool: string,
  legacyApiKey = "",
  legacyProjectId = "",
  defaults: { dailyInputTokenBudget?: number; dailyOutputTokenBudget?: number } = {},
): GeminiCredentialConfig[] {
  const defaultInputBudget = positiveInt(defaults.dailyInputTokenBudget, 80_000);
  const defaultOutputBudget = positiveInt(defaults.dailyOutputTokenBudget, 10_000);
  const result: GeminiCredentialConfig[] = [];
  const seenIds = new Set<string>();
  let entries: Array<{ id: string; value: unknown }> = [];

  if (rawPool.trim()) {
    try {
      const parsed: unknown = JSON.parse(rawPool);
      if (Array.isArray(parsed)) {
        entries = parsed.map((value, index) => ({
          id: String((value && typeof value === "object" ? (value as Record<string, unknown>).id : "") || "gemini-" + (index + 1)),
          value,
        }));
      } else if (parsed && typeof parsed === "object") {
        entries = Object.entries(parsed as Record<string, unknown>).map(([id, value]) => ({ id, value }));
      }
    } catch {
      // Invalid pool JSON is ignored; the legacy single key remains available.
    }
  }

  for (const entry of entries) {
    if (!entry.value || typeof entry.value !== "object") continue;
    const item = entry.value as Record<string, unknown>;
    const apiKey = String(getObjectValue(item, ["api_key", "apiKey", "key"]) || "").trim();
    const projectId = normalizeProjectIdentifier(getObjectValue(item, ["project_number", "projectNumber", "project_id", "projectId", "quota_project_id", "quotaProjectId", "project_resource_name", "projectResourceName", "project_name", "projectName"]));
    const id = String(getObjectValue(item, ["id", "credential_id", "key_id"]) || entry.id).trim();
    if (!apiKey || !projectId || !id || seenIds.has(id) || item.enabled === false) continue;
    result.push({
      id,
      label: String(getObjectValue(item, ["label", "name"]) || id).trim().slice(0, 120),
      projectId,
      apiKey,
      enabled: true,
      rpmLimit: positiveInt(getObjectValue(item, ["rpm_limit", "rpmLimit"]), 0),
      tpmLimit: positiveInt(getObjectValue(item, ["tpm_limit", "tpmLimit"]), 0),
      rpdLimit: positiveInt(getObjectValue(item, ["rpd_limit", "rpdLimit"]), 0),
      dailyInputTokenBudget: positiveBudget(getObjectValue(item, ["daily_input_token_budget", "dailyInputTokenBudget"]), defaultInputBudget),
      dailyOutputTokenBudget: positiveBudget(getObjectValue(item, ["daily_output_token_budget", "dailyOutputTokenBudget"]), defaultOutputBudget),
    });
    seenIds.add(id);
  }

  // Preserve the existing single-key deployment during migration to a pool.
  // When a real project ID is supplied, append the legacy key unless its API
  // key is already present in the new list. Never invent a quota project ID.
  const normalizedLegacyKey = legacyApiKey.trim();
  const normalizedLegacyProject = normalizeProjectIdentifier(legacyProjectId);
  const legacyAlreadyConfigured = normalizedLegacyKey
    ? result.some((credential) => credential.apiKey === normalizedLegacyKey)
    : false;
  if (normalizedLegacyKey && normalizedLegacyProject && !legacyAlreadyConfigured &&
      !seenIds.has("gemini-legacy")) {
    result.push({
      id: "gemini-legacy",
      label: "Gemini legacy key",
      projectId: normalizedLegacyProject,
      apiKey: normalizedLegacyKey,
      enabled: true,
      rpmLimit: 0,
      tpmLimit: 0,
      rpdLimit: 0,
      dailyInputTokenBudget: defaultInputBudget,
      dailyOutputTokenBudget: defaultOutputBudget,
    });
    seenIds.add("gemini-legacy");
  }

  // Backward compatibility for deployments that have not yet provided a
  // project ID. This placeholder is only used while the pool itself is empty;
  // it must be replaced with GEMINI_PROJECT_ID for accurate project tracking.
  if (result.length === 0 && normalizedLegacyKey) {
    result.push({
      id: "gemini-legacy",
      label: "Gemini legacy key",
      projectId: normalizedLegacyProject || "legacy-default-project",
      apiKey: normalizedLegacyKey,
      enabled: true,
      rpmLimit: 0,
      tpmLimit: 0,
      rpdLimit: 0,
      dailyInputTokenBudget: defaultInputBudget,
      dailyOutputTokenBudget: defaultOutputBudget,
    });
  }

  return result;
}

export interface GeminiProjectQuotaLimits {
  rpmLimit: number;
  tpmLimit: number;
  rpdLimit: number;
  dailyInputTokenBudget: number;
  dailyOutputTokenBudget: number;
}

/** Use one conservative quota configuration for every key sharing a project. */
export function projectGeminiQuotaLimits(
  credentials: GeminiCredentialConfig[],
  projectId: string,
): GeminiProjectQuotaLimits {
  const shared = credentials.filter((credential) => credential.projectId === projectId);
  if (!shared.length) {
    throw new Error("gemini_project_credentials_missing");
  }
  const conservativeLimit = (values: number[]): number => {
    const positive = values.filter((value) => Number.isSafeInteger(value) && value > 0);
    return positive.length ? Math.min(...positive) : 0;
  };
  return {
    rpmLimit: conservativeLimit(shared.map((item) => item.rpmLimit)),
    tpmLimit: conservativeLimit(shared.map((item) => item.tpmLimit)),
    rpdLimit: conservativeLimit(shared.map((item) => item.rpdLimit)),
    dailyInputTokenBudget: conservativeLimit(shared.map((item) => item.dailyInputTokenBudget)),
    dailyOutputTokenBudget: conservativeLimit(shared.map((item) => item.dailyOutputTokenBudget)),
  };
}

/** Rotate first-choice credentials across invocations; the DB reservation remains authoritative. */
export function rotateGeminiCredentials(
  credentials: GeminiCredentialConfig[],
  nowMs = Date.now(),
): GeminiCredentialConfig[] {
  if (credentials.length < 2) return [...credentials];
  // The enrichment scheduler runs on minute boundaries. A seconds-based
  // offset would repeat the same credential every run when 60 is divisible
  // by the pool size (e.g. five configured projects).
  const offset = Math.abs(Math.floor(nowMs / 60_000)) % credentials.length;
  return [...credentials.slice(offset), ...credentials.slice(0, offset)];
}

export function nextGeminiDailyReset(now = new Date()): Date {
  const currentDay = new Intl.DateTimeFormat("en-CA", {
    timeZone: "America/Los_Angeles",
    year: "numeric",
    month: "2-digit",
    day: "2-digit",
  }).format(now);
  // Find the first instant whose Pacific calendar date differs. This handles
  // daylight-saving transitions without assuming every day has 24 hours.
  let previous = now;
  let candidate = new Date(now.getTime() + 60 * 60_000);
  for (let hour = 0; hour < 48; hour++, candidate = new Date(candidate.getTime() + 60 * 60_000)) {
    const day = new Intl.DateTimeFormat("en-CA", {
      timeZone: "America/Los_Angeles",
      year: "numeric",
      month: "2-digit",
      day: "2-digit",
    }).format(candidate);
    if (day !== currentDay) {
      let low = previous.getTime();
      let high = candidate.getTime();
      while (high - low > 60_000) {
        const middle = Math.floor((low + high) / 120_000) * 60_000;
        const middleDay = new Intl.DateTimeFormat("en-CA", {
          timeZone: "America/Los_Angeles",
          year: "numeric",
          month: "2-digit",
          day: "2-digit",
        }).format(new Date(middle));
        if (middleDay === currentDay) low = middle;
        else high = middle;
      }
      return new Date(high);
    }
    previous = candidate;
  }
  return new Date(now.getTime() + 24 * 60 * 60_000);
}

function parseRetryAfter(value: string | null, nowMs: number): number {
  if (!value) return 0;
  const seconds = Number(value);
  if (Number.isFinite(seconds) && seconds > 0) return Math.min(90_000, Math.ceil(seconds));
  const dateMs = Date.parse(value);
  if (Number.isFinite(dateMs) && dateMs > nowMs) return Math.min(90_000, Math.ceil((dateMs - nowMs) / 1_000));
  return 0;
}

function parseRetryDelaySeconds(body: string): number {
  const match = /"retryDelay"\s*:\s*"?(\d+(?:\.\d+)?)s"?/i.exec(body);
  return match ? Math.max(1, Math.min(90_000, Math.ceil(Number(match[1])))) : 0;
}

/** Classifies Google errors and calculates a conservative project/key cooldown. */
export function nextGeminiDailyResetIso(now = new Date()): string {
  return nextGeminiDailyReset(now).toISOString();
}

export function classifyGeminiFailure(
  status: number,
  body: string,
  retryAfterHeader: string | null = null,
  now = new Date(),
): GeminiFailurePolicy {
  const lower = body.toLowerCase();
  const headerDelay = parseRetryAfter(retryAfterHeader, now.getTime());
  const bodyDelay = parseRetryDelaySeconds(body);
  const providerDelay = Math.max(headerDelay, bodyDelay);

  if (status === 429) {
    let retryAt: Date;
    let cooldownSeconds: number;
    if (/requests?[ _-]*per[ _-]*day|requestsperday|rpd|tokens?[ _-]*per[ _-]*day|tokensperday|tpd|daily quota/.test(lower)) {
      retryAt = nextGeminiDailyReset(now);
      cooldownSeconds = Math.max(1, Math.ceil((retryAt.getTime() - now.getTime()) / 1_000));
    } else if (/spend.?based|spend.*limit|limit.*spend|billing tier cap|monthly spend cap/.test(lower)) {
      cooldownSeconds = Math.max(600, providerDelay);
      retryAt = new Date(now.getTime() + cooldownSeconds * 1_000);
    } else {
      cooldownSeconds = providerDelay > 0 ? providerDelay : 60;
      retryAt = new Date(now.getTime() + cooldownSeconds * 1_000);
    }
    return {
      errorCode: "gemini_rate_limited",
      cooldownSeconds: Math.min(90_000, cooldownSeconds),
      credentialCooldownSeconds: 0,
      retryAt: retryAt.toISOString(),
      outcome: "rate_limited",
    };
  }

  if (status === 401) {
    const cooldownSeconds = 6 * 60 * 60;
    return {
      errorCode: "gemini_unauthorized",
      cooldownSeconds: 0,
      credentialCooldownSeconds: cooldownSeconds,
      retryAt: new Date(now.getTime() + cooldownSeconds * 1_000).toISOString(),
      outcome: "credential_error",
    };
  }

  if (status === 403) {
    const cooldownSeconds = 6 * 60 * 60;
    return {
      errorCode: "gemini_permission_denied",
      cooldownSeconds: 0,
      credentialCooldownSeconds: cooldownSeconds,
      retryAt: new Date(now.getTime() + cooldownSeconds * 1_000).toISOString(),
      outcome: "credential_error",
    };
  }

  if (status === 404) {
    return { errorCode: "gemini_model_not_found", cooldownSeconds: 0, credentialCooldownSeconds: 0, retryAt: null, outcome: "failed" };
  }

  if (status === 503 || status === 500 || status === 502 || status === 504) {
    const cooldownSeconds = Math.max(providerDelay, 15);
    return {
      errorCode: "gemini_http_" + status,
      cooldownSeconds,
      credentialCooldownSeconds: 0,
      retryAt: new Date(now.getTime() + cooldownSeconds * 1_000).toISOString(),
      outcome: "transient_error",
    };
  }

  return {
    errorCode: "gemini_http_" + status,
    cooldownSeconds: 0,
    credentialCooldownSeconds: 0,
    retryAt: null,
    outcome: "failed",
  };
}
