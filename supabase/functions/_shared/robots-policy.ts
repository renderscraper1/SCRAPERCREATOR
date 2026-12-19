export type RobotsRule = {
  path: string;
  allow: boolean;
};

type RobotsPolicy = {
  rules: RobotsRule[];
  denyAll: boolean;
  temporaryFailure: boolean;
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

/** Parses robots.txt and selects the most specific matching user-agent groups. */
export function parseRobotsText(raw: string, userAgent: string): RobotsRule[] {
  const groups: Array<{ agents: string[]; rules: RobotsRule[] }> = [];
  let agents: string[] = [];
  let rules: RobotsRule[] = [];
  let hasDirectives = false;

  const flush = () => {
    if (agents.length) groups.push({ agents, rules });
    agents = [];
    rules = [];
    hasDirectives = false;
  };

  for (const sourceLine of raw.split(/\r?\n/)) {
    const commentAt = sourceLine.indexOf("#");
    const line = (commentAt >= 0 ? sourceLine.slice(0, commentAt) : sourceLine).trim();
    if (!line) {
      if (agents.length && !hasDirectives) flush();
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

    if ((directive === "allow" || directive === "disallow") && agents.length) {
      hasDirectives = true;
      if (value) rules.push({ path: value, allow: directive === "allow" });
    }
  }
  flush();

  const token = userAgent.trim().toLowerCase();
  const specificMatches = groups.flatMap((group) =>
    group.agents
      .filter((agent) => agent !== "*" && token.includes(agent))
      .map((agent) => ({ specificity: agent.length, rules: group.rules }))
  );

  if (specificMatches.length) {
    const bestAgentSpecificity = Math.max(...specificMatches.map((match) => match.specificity));
    return specificMatches
      .filter((match) => match.specificity === bestAgentSpecificity)
      .flatMap((match) => match.rules);
  }

  return groups
    .filter((group) => group.agents.includes("*"))
    .flatMap((group) => group.rules);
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

async function fetchRobotsPolicy(origin: string, userAgent: string): Promise<RobotsPolicy> {
  const robotsUrl = new URL("/robots.txt", origin);
  let current = robotsUrl;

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
      return { rules: [], denyAll: false, temporaryFailure: true };
    }

    if ([301, 302, 303, 307, 308].includes(response.status)) {
      clearTimeout(timer);
      const location = response.headers.get("location");
      if (!location || hop === 5) {
        return { rules: [], denyAll: false, temporaryFailure: true };
      }
      try {
        const next = new URL(location, current);
        if (!["http:", "https:"].includes(next.protocol) || next.origin !== origin ||
            next.username || next.password) {
          return { rules: [], denyAll: false, temporaryFailure: true };
        }
        current = next;
        continue;
      } catch {
        return { rules: [], denyAll: false, temporaryFailure: true };
      }
    }

    if (response.status === 401 || response.status === 403) {
      clearTimeout(timer);
      return { rules: [], denyAll: true, temporaryFailure: false };
    }
    if (response.status === 429 || response.status === 408 || response.status >= 500) {
      clearTimeout(timer);
      return { rules: [], denyAll: false, temporaryFailure: true };
    }
    if (response.status >= 400 && response.status < 500) {
      clearTimeout(timer);
      return { rules: [], denyAll: false, temporaryFailure: false };
    }
    if (!response.ok) {
      clearTimeout(timer);
      return { rules: [], denyAll: false, temporaryFailure: true };
    }

    try {
      const raw = await readRobotsBody(response);
      clearTimeout(timer);
      if (raw === null) return { rules: [], denyAll: false, temporaryFailure: true };
      return { rules: parseRobotsText(raw, userAgent), denyAll: false, temporaryFailure: false };
    } catch {
      clearTimeout(timer);
      return { rules: [], denyAll: false, temporaryFailure: true };
    }
  }
  return { rules: [], denyAll: false, temporaryFailure: true };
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
 * False means an explicit denial. Temporary robots fetch failures throw
 * "robots_unavailable", allowing the queue to retry without fetching the page.
 */
export async function robotsAllowed(url: URL, userAgent: string): Promise<boolean> {
  const policy = await getRobotsPolicy(url.origin, userAgent);
  if (policy.temporaryFailure) throw new Error("robots_unavailable");
  if (policy.denyAll) return false;
  return isRobotsPathAllowed(url.pathname + url.search, policy.rules);
}
