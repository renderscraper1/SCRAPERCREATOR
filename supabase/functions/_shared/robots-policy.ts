export type RobotsRule = {
  path: string;
  allow: boolean;
};

export type RobotsRequestRate = {
  requests: number;
  seconds: number;
};

export type RobotsContentSignalRule = {
  path: string;
  signals: string[];
};

export type RobotsPolicyDecision = {
  allowed: boolean;
  crawlDelaySeconds: number | null;
  requestRate: RobotsRequestRate | null;
  visitTimes: string[];
  contentSignals: string[];
};

type RobotsPolicy = {
  rules: RobotsRule[];
  denyAll: boolean;
  temporaryFailure: boolean;
  crawlDelaySeconds: number | null;
  requestRate: RobotsRequestRate | null;
  visitTimes: string[];
  contentSignals: string[];
  contentSignalRules: RobotsContentSignalRule[];
};

type RobotsGroup = {
  agents: string[];
  rules: RobotsRule[];
  crawlDelays: number[];
  requestRates: RobotsRequestRate[];
  visitTimes: string[];
  contentSignals: string[];
  contentSignalRules: RobotsContentSignalRule[];
};

type CachedPolicy = {
  expiresAt: number;
  policy: RobotsPolicy;
};

const ROBOTS_CACHE_TTL_MS = 15 * 60_000;
const ROBOTS_FAILURE_CACHE_TTL_MS = 30_000;
const ROBOTS_FETCH_TIMEOUT_MS = 4_000;
const MAX_ROBOTS_BYTES = 512 * 1024;
const MAX_CACHE_ENTRIES = 2_000;
const robotsCache = new Map<string, CachedPolicy>();
const robotsInFlight = new Map<string, Promise<RobotsPolicy>>();

function emptyPolicy(temporaryFailure = false, denyAll = false): RobotsPolicy {
  return {
    rules: [],
    denyAll,
    temporaryFailure,
    crawlDelaySeconds: null,
    requestRate: null,
    visitTimes: [],
    contentSignals: [],
    contentSignalRules: [],
  };
}

function escapeRegex(value: string): string {
  return [...value].map((character) =>
    "\\^$.*+?()[]{}|".includes(character) ? "\\" + character : character
  ).join("");
}

function ruleSpecificity(rule: RobotsRule): number {
  return new TextEncoder().encode(rule.path.replace(/[\*$]/g, "")).length;
}

function robotsPatternMatches(path: string, pattern: string): boolean {
  if (!pattern) return false;
  const endAnchored = pattern.endsWith("$");
  const body = endAnchored ? pattern.slice(0, -1) : pattern;
  const expression = "^" + body.split("*").map(escapeRegex).join(".*") +
    (endAnchored ? "$" : "");
  try {
    return new RegExp(expression).test(path);
  } catch {
    return false;
  }
}

function parseRequestRate(value: string): RobotsRequestRate | null {
  const match = /^(\d+)\s*\/\s*(\d+(?:\.\d+)?)\s*(ms|s|m|h)?$/i.exec(value.trim());
  if (!match) return null;
  const requests = Number(match[1]);
  const amount = Number(match[2]);
  const unit = (match[3] || "s").toLowerCase();
  const multiplier = unit === "ms" ? 0.001
    : unit === "m" ? 60
    : unit === "h" ? 3_600
    : 1;
  const seconds = amount * multiplier;
  if (!Number.isFinite(requests) || !Number.isFinite(seconds) ||
      requests < 1 || requests > 100_000 || seconds <= 0 || seconds > 86_400) {
    return null;
  }
  return { requests, seconds };
}

function parseContentSignalDirective(value: string): {
  path: string | null;
  signals: string[];
} {
  const trimmed = value.trim();
  const pathScoped = /^(\S+)\s+(.+)$/.exec(trimmed);
  if (pathScoped && pathScoped[1].startsWith("/")) {
    return {
      path: pathScoped[1],
      signals: pathScoped[2].split(/[,;]/).map((signal) => signal.trim().toLowerCase()).filter(Boolean),
    };
  }
  return {
    path: null,
    signals: trimmed.split(/[,;]/).map((signal) => signal.trim().toLowerCase()).filter(Boolean),
  };
}

function selectRobotsGroups(
  raw: string,
  userAgent: string,
): {
  groups: RobotsGroup[];
  globalContentSignals: string[];
  globalContentSignalRules: RobotsContentSignalRule[];
} {
  const groups: RobotsGroup[] = [];
  const globalContentSignals: string[] = [];
  const globalContentSignalRules: RobotsContentSignalRule[] = [];
  let agents: string[] = [];
  let rules: RobotsRule[] = [];
  let crawlDelays: number[] = [];
  let requestRates: RobotsRequestRate[] = [];
  let visitTimes: string[] = [];
  let contentSignals: string[] = [];
  let contentSignalRules: RobotsContentSignalRule[] = [];
  let hasDirectives = false;

  const flush = () => {
    if (agents.length) {
      groups.push({ agents, rules, crawlDelays, requestRates, visitTimes, contentSignals, contentSignalRules });
    }
    agents = [];
    rules = [];
    crawlDelays = [];
    requestRates = [];
    visitTimes = [];
    contentSignals = [];
    contentSignalRules = [];
    hasDirectives = false;
  };

  for (const sourceLine of raw.split(/\r?\n/)) {
    const commentAt = sourceLine.indexOf("#");
    const line = (commentAt >= 0 ? sourceLine.slice(0, commentAt) : sourceLine).trim();
    if (!line) {
      // RFC 9309 allows empty lines between user-agent lines and their rules.
      // Only a subsequent User-agent record or EOF terminates the group.
      continue;
    }

    const separator = line.indexOf(":");
    if (separator < 0) continue;
    const directive = line.slice(0, separator).trim().toLowerCase();
    const value = line.slice(separator + 1).trim();

    if (directive === "user-agent") {
      if (hasDirectives) flush();
      if (value) agents.push(value.toLowerCase());
      continue;
    }

    if (!agents.length) {
      if (directive === "content-signal" && value) {
        const parsed = parseContentSignalDirective(value);
        if (parsed.path) {
          globalContentSignalRules.push({ path: parsed.path, signals: parsed.signals });
        } else {
          globalContentSignals.push(...parsed.signals);
        }
      }
      continue;
    }
    hasDirectives = true;

    if ((directive === "allow" || directive === "disallow") && value) {
      rules.push({ path: value, allow: directive === "allow" });
    } else if (directive === "crawl-delay") {
      const seconds = Number(value);
      if (Number.isFinite(seconds) && seconds >= 0 && seconds <= 86_400) {
        crawlDelays.push(seconds);
      }
    } else if (directive === "request-rate") {
      const rate = parseRequestRate(value);
      if (rate) requestRates.push(rate);
    } else if (directive === "visit-time" && value) {
      visitTimes.push(value);
    } else if (directive === "content-signal" && value) {
      const parsed = parseContentSignalDirective(value);
      if (parsed.path) {
        contentSignalRules.push({ path: parsed.path, signals: parsed.signals });
      } else {
        contentSignals.push(...parsed.signals);
      }
    }
  }
  flush();

  const token = userAgent.trim().toLowerCase();
  const specificMatches = groups.flatMap((group) =>
    group.agents
      .filter((agent) => agent !== "*" && token.includes(agent))
      .map((agent) => ({ specificity: agent.length, group }))
  );

  if (specificMatches.length) {
    const bestAgentSpecificity = Math.max(...specificMatches.map((match) => match.specificity));
    return {
      groups: specificMatches
        .filter((match) => match.specificity === bestAgentSpecificity)
        .map((match) => match.group),
      globalContentSignals,
      globalContentSignalRules,
    };
  }

  return {
    groups: groups.filter((group) => group.agents.includes("*")),
    globalContentSignals,
    globalContentSignalRules,
  };
}
/**
 * Parses path and request-pacing directives for the most specific matching
 * user-agent groups. Request-rate is converted to a conservative minimum
 * inter-request interval by the caller; Visit-time and Content-Signal are
 * returned as metadata rather than silently discarded.
 */
export function parseRobotsPolicyText(
  raw: string,
  userAgent: string,
): Omit<RobotsPolicy, "denyAll" | "temporaryFailure"> {
  const selected = selectRobotsGroups(raw, userAgent);
  const groups = selected.groups;
  const rules = groups.flatMap((group) => group.rules);
  const delays = groups.flatMap((group) => group.crawlDelays);
  const rates = groups.flatMap((group) => group.requestRates);
  const visitTimes = [...new Set(groups.flatMap((group) => group.visitTimes))];
  const contentSignals = [...new Set([
    ...selected.globalContentSignals,
    ...groups.flatMap((group) => group.contentSignals),
  ])];
  const contentSignalRules = [
    ...selected.globalContentSignalRules,
    ...groups.flatMap((group) => group.contentSignalRules),
  ];

  const requestRate = rates.sort((left, right) =>
    (right.seconds / right.requests) - (left.seconds / left.requests)
  )[0] ?? null;

  return {
    rules,
    crawlDelaySeconds: delays.length ? Math.max(...delays) : null,
    requestRate,
    visitTimes,
    contentSignals,
    contentSignalRules,
  };
}

/** Backwards-compatible path-only parser. */
export function parseRobotsText(raw: string, userAgent: string): RobotsRule[] {
  return parseRobotsPolicyText(raw, userAgent).rules;
}

/** Longest matching path wins; Allow wins when two rules have equal specificity. */
export function isRobotsPathAllowed(path: string, rules: RobotsRule[]): boolean {
  const matching = rules
    .filter((rule) => robotsPatternMatches(path, rule.path))
    .map((rule) => ({ ...rule, specificity: ruleSpecificity(rule) }));
  if (!matching.length) return true;
  const longest = Math.max(...matching.map((rule) => rule.specificity));
  return matching.some((rule) => rule.specificity === longest && rule.allow);
}

async function readRobotsBody(response: Response): Promise<string | null> {
  const reader = response.body?.getReader();
  if (!reader) return "";
  const chunks: Uint8Array[] = [];
  let total = 0;
  try {
    while (true) {
      const part = await reader.read();
      if (part.done) break;
      total += part.value.byteLength;
      if (total > MAX_ROBOTS_BYTES) {
        await reader.cancel();
        return null;
      }
      chunks.push(part.value);
    }
  } finally {
    try { reader.releaseLock(); } catch { /* reader already closed */ }
  }
  const merged = new Uint8Array(total);
  let offset = 0;
  for (const chunk of chunks) {
    merged.set(chunk, offset);
    offset += chunk.byteLength;
  }
  return new TextDecoder("utf-8", { fatal: false }).decode(merged);
}

/**
 * Keep robots redirects constrained to the original host or its canonical
 * www alias. RFC 9309 permits following redirects across authorities; this
 * bounded same-site subset handles common canonical-host redirects without
 * allowing an untrusted robots file to turn the extractor into an arbitrary
 * cross-origin fetcher.
 */
function isSafeRobotsRedirectTarget(origin: URL, current: URL, next: URL): boolean {
  if (!["http:", "https:"].includes(next.protocol)) return false;
  if (current.protocol === "https:" && next.protocol !== "https:") return false;
  if (next.username || next.password || next.pathname !== "/robots.txt" ||
      next.search || next.hash || next.port !== origin.port) {
    return false;
  }

  const originalHost = origin.hostname.toLowerCase();
  const wwwAlias = originalHost.startsWith("www.")
    ? originalHost.slice(4)
    : "www." + originalHost;
  return next.hostname.toLowerCase() === originalHost ||
    next.hostname.toLowerCase() === wwwAlias;
}

async function fetchRobotsPolicy(origin: string, userAgent: string): Promise<RobotsPolicy> {
  const robotsUrl = new URL("/robots.txt", origin);
  let current = robotsUrl;
  const visited = new Set<string>([robotsUrl.toString()]);

  // RFC 9309 recommends following at least five consecutive redirects.
  // The policy is still evaluated against paths on the original authority.
  for (let hop = 0; hop <= 5; hop++) {
    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), ROBOTS_FETCH_TIMEOUT_MS);
    let response: Response;
    try {
      response = await fetch(current.toString(), {
        method: "GET",
        redirect: "manual",
        signal: controller.signal,
        headers: { "User-Agent": userAgent, "Accept": "text/plain,*/*;q=0.1" },
      });
    } catch {
      clearTimeout(timer);
      return emptyPolicy(true);
    }

    if ([301, 302, 303, 307, 308].includes(response.status)) {
      const location = response.headers.get("location");
      if (!location || hop === 5) {
        clearTimeout(timer);
        try { await response.body?.cancel(); } catch { /* redirect body is not used */ }
        return emptyPolicy(true);
      }
      try {
        const next = new URL(location, current);
        if (!isSafeRobotsRedirectTarget(robotsUrl, current, next) ||
            visited.has(next.toString())) {
          clearTimeout(timer);
          try { await response.body?.cancel(); } catch { /* redirect body is not used */ }
          return emptyPolicy(true);
        }
        visited.add(next.toString());
        clearTimeout(timer);
        try { await response.body?.cancel(); } catch { /* redirect body is not used */ }
        current = next;
        continue;
      } catch {
        clearTimeout(timer);
        try { await response.body?.cancel(); } catch { /* redirect body is not used */ }
        return emptyPolicy(true);
      }
    }

    if (response.status === 401 || response.status === 403) {
      clearTimeout(timer);
      return emptyPolicy(false, true);
    }
    if (response.status === 429 || response.status === 408 || response.status >= 500) {
      clearTimeout(timer);
      return emptyPolicy(true);
    }
    if (response.status >= 400 && response.status < 500) {
      clearTimeout(timer);
      return emptyPolicy(false);
    }
    if (!response.ok) {
      clearTimeout(timer);
      return emptyPolicy(true);
    }

    const robotsContentType = (response.headers.get("content-type") || "").toLowerCase();
    if (robotsContentType.includes("text/html")) {
      clearTimeout(timer);
      return emptyPolicy(true);
    }

    try {
      const raw = await readRobotsBody(response);
      clearTimeout(timer);
      if (raw === null) return emptyPolicy(true);
      if (/<(?:!doctype\s+html|html[\s>])/i.test(raw.slice(0, 4096))) return emptyPolicy(true);
      if (/one moment|verify you are human|checking your browser|cloudflare ray id/i.test(raw.slice(0, 4096))) {
        return emptyPolicy(true);
      }
      const parsed = parseRobotsPolicyText(raw, userAgent);
      return { ...parsed, denyAll: false, temporaryFailure: false };
    } catch {
      clearTimeout(timer);
      return emptyPolicy(true);
    }
  }
  return emptyPolicy(true);
}

async function getRobotsPolicy(origin: string, userAgent: string): Promise<RobotsPolicy> {
  const key = origin + "\n" + userAgent.toLowerCase();
  const cached = robotsCache.get(key);
  if (cached && cached.expiresAt > Date.now()) return cached.policy;
  if (cached) robotsCache.delete(key);

  const pending = robotsInFlight.get(key);
  if (pending) return await pending;

  const request = fetchRobotsPolicy(origin, userAgent);
  robotsInFlight.set(key, request);
  try {
    const policy = await request;
    const ttl = policy.temporaryFailure ? ROBOTS_FAILURE_CACHE_TTL_MS : ROBOTS_CACHE_TTL_MS;
    robotsCache.set(key, { expiresAt: Date.now() + ttl, policy });
    while (robotsCache.size > MAX_CACHE_ENTRIES) {
      const oldest = robotsCache.keys().next().value;
      if (oldest === undefined) break;
      robotsCache.delete(oldest);
    }
    return policy;
  } finally {
    robotsInFlight.delete(key);
  }
}

/**
 * AI input requires an explicit positive Content-Signal. Missing signals are
 * neutral, not permission; ai-input=no and unknown values remain denied.
 */
export function hasExplicitAiInputPermission(contentSignals: readonly string[]): boolean {
  return contentSignals.some((signal) =>
    String(signal).trim().toLowerCase() === "ai-input=yes"
  );
}

/**
 * Returns path eligibility plus the directives needed by the shared request
 * budget. Invalid robots redirects and transient errors throw so queue work is
 * retried without fetching the product page.
 */
export async function robotsPolicyForUrl(
  url: URL,
  userAgent: string,
): Promise<RobotsPolicyDecision> {
  const policy = await getRobotsPolicy(url.origin, userAgent);
  if (policy.temporaryFailure) throw new Error("robots_unavailable");
  const requestPath = url.pathname + url.search;
  const effectiveSignals = new Map<string, string>();
  const applySignals = (signals: string[]) => {
    for (const signal of signals) {
      const separator = signal.indexOf("=");
      if (separator <= 0) continue;
      const key = signal.slice(0, separator).trim().toLowerCase();
      const value = signal.slice(separator + 1).trim().toLowerCase();
      if (key && value) effectiveSignals.set(key, key + "=" + value);
    }
  };

  applySignals(policy.contentSignals);
  const matchingSignalRules = policy.contentSignalRules
    .filter((rule) => robotsPatternMatches(requestPath, rule.path))
    .sort((left, right) =>
      new TextEncoder().encode(left.path.replace(/[\*$]/g, "")).length -
      new TextEncoder().encode(right.path.replace(/[\*$]/g, "")).length
    );
  for (const rule of matchingSignalRules) applySignals(rule.signals);

  return {
    allowed: !policy.denyAll && isRobotsPathAllowed(requestPath, policy.rules),
    crawlDelaySeconds: policy.crawlDelaySeconds,
    requestRate: policy.requestRate,
    visitTimes: [...policy.visitTimes],
    contentSignals: [...effectiveSignals.values()],
  };
}

/** False means an explicit path denial; temporary failures throw. */
export async function robotsAllowed(url: URL, userAgent: string): Promise<boolean> {
  const result = await robotsPolicyForUrl(url, userAgent);
  return result.allowed;
}
