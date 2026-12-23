import { expect, test } from "@playwright/test";
import {
  classifyGeminiFailure,
  parseGeminiCredentials,
  projectGeminiQuotaLimits,
  rotateGeminiCredentials,
} from "../supabase/functions/_shared/gemini-key-pool.ts";

test("accepts the exact AI Studio fields: API key and project number, with no manual quotas", () => {
  const credentials = parseGeminiCredentials(JSON.stringify([
    { api_key: "sample-key-1", project_number: "100000000001" },
    { api_key: "sample-key-2", project_number: "100000000002" },
    { api_key: "sample-key-3", project_number: "100000000003" },
    { api_key: "sample-key-4", project_number: "100000000004" },
    { api_key: "sample-key-5", project_number: "100000000005" },
  ]));

  expect(credentials).toHaveLength(5);
  expect(credentials.map((credential) => credential.projectId)).toEqual([
    "100000000001", "100000000002", "100000000003", "100000000004", "100000000005",
  ]);
  expect(credentials.map((credential) => credential.id)).toEqual([
    "gemini-1", "gemini-2", "gemini-3", "gemini-4", "gemini-5",
  ]);
  expect(credentials.every((credential) => credential.rpmLimit === 0 &&
    credential.tpmLimit === 0 && credential.rpdLimit === 0)).toBe(true);
});

test("normalizes the AI Studio project resource path projects/NUMBER", () => {
  const credentials = parseGeminiCredentials(JSON.stringify([
    { key: "sample-key", project_name: "projects/100000000099" },
  ]));
  expect(credentials).toHaveLength(1);
  expect(credentials[0].projectId).toBe("100000000099");
});



test("parses multiple credentials and keeps project quota scope distinct from key identity", () => {
  const credentials = parseGeminiCredentials(JSON.stringify([
    { id: "key-a", label: "Account A", project_id: "project-a", api_key: "secret-a", rpm_limit: 10 },
    { id: "key-b", label: "Account A secondary key", project_id: "project-a", api_key: "secret-b", rpm_limit: 10 },
    { id: "key-c", label: "Account B", project_id: "project-b", api_key: "secret-c", rpd_limit: 100 },
  ]));

  expect(credentials).toHaveLength(3);
  expect(credentials[0].projectId).toBe(credentials[1].projectId);
  expect(credentials[0].id).not.toBe(credentials[1].id);
  expect(credentials[2].projectId).not.toBe(credentials[0].projectId);
  expect(credentials[0].rpmLimit).toBe(10);
});

test("accepts a named object pool and ignores credentials without a project id", () => {
  const credentials = parseGeminiCredentials(JSON.stringify({
    primary: { api_key: "secret-1", project_id: "project-1", label: "Primary" },
    missingProject: { api_key: "secret-2", label: "Must not bypass project quotas" },
    disabled: { api_key: "secret-3", project_id: "project-3", enabled: false },
  }));

  expect(credentials.map((credential) => credential.id)).toEqual(["primary"]);
  expect(credentials[0].label).toBe("Primary");
});

test("keeps the legacy single-key secret compatible and applies daily defaults", () => {
  const credentials = parseGeminiCredentials("", "legacy-secret", "legacy-project", {
    dailyInputTokenBudget: 12_000,
    dailyOutputTokenBudget: 900,
  });

  expect(credentials).toHaveLength(1);
  expect(credentials[0].id).toBe("gemini-legacy");
  expect(credentials[0].projectId).toBe("legacy-project");
  expect(credentials[0].dailyInputTokenBudget).toBe(12_000);
  expect(credentials[0].dailyOutputTokenBudget).toBe(900);
  expect(credentials[0].apiKey).toBe("legacy-secret");
});

test("appends the legacy key to the pool only with its real project ID and avoids duplicates", () => {
  const pool = JSON.stringify([
    { id: "new-key", project_id: "new-project", api_key: "new-secret" },
  ]);
  const withLegacy = parseGeminiCredentials(pool, "old-secret", "old-project");
  expect(withLegacy.map((item) => item.id)).toEqual(["new-key", "gemini-legacy"]);
  expect(withLegacy[1].projectId).toBe("old-project");

  const duplicate = parseGeminiCredentials(JSON.stringify([
    { id: "legacy-in-pool", project_id: "old-project", api_key: "old-secret" },
  ]), "old-secret", "old-project");
  expect(duplicate).toHaveLength(1);

  const withoutKnownProject = parseGeminiCredentials(pool, "old-secret", "");
  expect(withoutKnownProject).toHaveLength(1);
});

test("uses one conservative quota profile for all keys in a shared Google project", () => {
  const credentials = parseGeminiCredentials(JSON.stringify([
    { id: "key-a", project_id: "project-a", api_key: "a", rpm_limit: 20, rpd_limit: 500 },
    { id: "key-b", project_id: "project-a", api_key: "b", rpm_limit: 10, rpd_limit: 0, daily_input_token_budget: 30_000 },
    { id: "key-c", project_id: "project-c", api_key: "c", rpm_limit: 5, daily_input_token_budget: 10_000 },
  ]));
  expect(projectGeminiQuotaLimits(credentials, "project-a")).toEqual({
    rpmLimit: 10,
    tpmLimit: 0,
    rpdLimit: 500,
    dailyInputTokenBudget: 30_000,
    dailyOutputTokenBudget: 10_000,
  });
});

test("rotates credential preference without changing the configured pool", () => {
  const credentials = parseGeminiCredentials(JSON.stringify([
    { id: "a", project_id: "p-a", api_key: "a" },
    { id: "b", project_id: "p-b", api_key: "b" },
    { id: "c", project_id: "p-c", api_key: "c" },
  ]));

  expect(rotateGeminiCredentials(credentials, 60_000).map((item) => item.id)).toEqual(["b", "c", "a"]);
  expect(rotateGeminiCredentials(credentials, 120_000).map((item) => item.id)).toEqual(["c", "a", "b"]);
  expect(rotateGeminiCredentials(credentials, 180_000).map((item) => item.id)).toEqual(["a", "b", "c"]);
  // The actual one-item/minute cron cadence must not repeatedly select the
  // same first credential because 60 seconds is divisible by the pool size.
  expect(rotateGeminiCredentials(credentials, 60_000 * 5).map((item) => item.id)).toEqual(["c", "a", "b"]);
});

test("applies provider Retry-After to short rate-limit cooldowns", () => {
  const now = new Date("2026-12-23T12:00:00.000Z");
  const policy = classifyGeminiFailure(429, "Resource exhausted", "45", now);

  expect(policy.errorCode).toBe("gemini_rate_limited");
  expect(policy.cooldownSeconds).toBe(45);
  expect(policy.retryAt).toBe("2026-12-23T12:00:45.000Z");
});

test("defers requests-per-day exhaustion until Pacific midnight", () => {
  const now = new Date("2026-12-23T07:30:00.000Z"); // 23:30 on Dec 22 in Los Angeles.
  const policy = classifyGeminiFailure(429, "Requests per day quota exceeded", null, now);

  expect(policy.cooldownSeconds).toBe(1_800);
  expect(policy.retryAt).toBe("2026-12-23T08:00:00.000Z");
});

test("cools down a single invalid credential without imposing a project cooldown", () => {
  const now = new Date("2026-12-23T12:00:00.000Z");
  const policy = classifyGeminiFailure(403, "API key permission denied", null, now);

  expect(policy.errorCode).toBe("gemini_permission_denied");
  expect(policy.cooldownSeconds).toBe(0);
  expect(policy.credentialCooldownSeconds).toBe(21_600);
  expect(policy.retryAt).toBe("2026-12-23T18:00:00.000Z");
});

test("treats service overload as transient instead of a quota exhaustion", () => {
  const now = new Date("2026-12-23T12:00:00.000Z");
  const policy = classifyGeminiFailure(503, "Service unavailable", null, now);

  expect(policy.outcome).toBe("transient_error");
  expect(policy.cooldownSeconds).toBe(15);
  expect(policy.credentialCooldownSeconds).toBe(0);
});
