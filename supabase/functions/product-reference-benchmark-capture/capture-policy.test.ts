import {
  captureScheduleRetryAfterSeconds,
  contentSignalRestrictions,
  isEligibleBenchmarkRoute,
  isSafeProductRedirect,
  minimumOriginIntervalMs,
} from "./capture-policy.ts";

function assert(condition: unknown, message: string): asserts condition {
  if (!condition) throw new Error(message);
}

Deno.test("uses the strictest origin pacing requirement", () => {
  const interval = minimumOriginIntervalMs({
    allowed: true,
    crawlDelaySeconds: 3,
    requestRate: { requests: 2, seconds: 20 },
    visitTimes: [],
    contentSignals: [],
  });
  assert(interval === 10_000, "Request-rate must dominate the smaller crawl delay");
});

Deno.test("defaults to at least one request per second", () => {
  assert(minimumOriginIntervalMs({
    allowed: true,
    crawlDelaySeconds: null,
    requestRate: null,
    visitTimes: [],
    contentSignals: [],
  }) === 1_000, "The shared origin budget must never allow a sub-second interval");
});

Deno.test("fails closed on invalid or excessive robots pacing", () => {
  for (const policy of [
    { allowed: true, crawlDelaySeconds: -1, requestRate: null, visitTimes: [], contentSignals: [] },
    { allowed: true, crawlDelaySeconds: null, requestRate: { requests: 0, seconds: 60 }, visitTimes: [], contentSignals: [] },
    { allowed: true, crawlDelaySeconds: 86_401, requestRate: null, visitTimes: [], contentSignals: [] },
  ]) {
    let rejected = false;
    try {
      minimumOriginIntervalMs(policy);
    } catch {
      rejected = true;
    }
    assert(rejected, "Invalid robots pacing must fail closed");
  }
});

Deno.test("applies Visit-time UTC windows before an origin request", () => {
  const now = new Date("2026-12-27T02:59:00.000Z");
  const delay = captureScheduleRetryAfterSeconds({ visitTimes: ["0300-1200"] }, now);
  assert(delay === 60, "The request must wait until the published UTC window opens");
});

Deno.test("permits only same-host or canonical www redirects", () => {
  const original = new URL("https://shop.example.test/item/1");
  assert(isSafeProductRedirect(original, new URL("https://www.shop.example.test/item/1"), "example.test"),
    "A canonical www alias should be accepted");
  assert(!isSafeProductRedirect(original, new URL("https://other.example.test/item/1"), "example.test"),
    "A different subdomain must not be accepted as a product redirect");
  assert(!isSafeProductRedirect(original, new URL("https://attacker.test/item/1"), "example.test"),
    "A cross-domain redirect must be blocked");
  assert(!isSafeProductRedirect(original, new URL("http://shop.example.test/item/1"), "example.test"),
    "An HTTPS downgrade must be blocked");
});

Deno.test("AI-train=no is retained as evaluation-only and never training input", () => {
  const restrictions = contentSignalRestrictions(["search=yes", "ai-train=no"]);
  assert(restrictions.aiTrainNo && restrictions.evaluationOnly,
    "AI-train=no must make the capture evaluation-only");
  assert(restrictions.trainingIngestion === "prohibited",
    "Benchmark captures must never enter training ingestion");
});

Deno.test("claim eligibility requires both manual product-route reviews", () => {
  const candidate = {
    robots_status: "allowed",
    capture_status: "pending",
    variant_review_status: "not_reviewed",
    capture_metadata: {
      product_page_url_review: { classification: "confirmed_product_detail" },
      url_type_review: { classification: "confirmed_product_detail" },
    },
  };
  assert(isEligibleBenchmarkRoute(candidate), "A manually verified product detail should be eligible");
  assert(!isEligibleBenchmarkRoute({ ...candidate, robots_status: "unknown" }),
    "Unknown robots status must block a claim");
  assert(!isEligibleBenchmarkRoute({
    ...candidate,
    capture_metadata: {
      product_page_url_review: { classification: "confirmed_product_detail" },
      url_type_review: { classification: "confirmed_category_listing" },
    },
  }), "A listing must never be captured as a product detail");
  assert(!isEligibleBenchmarkRoute({ ...candidate, variant_review_status: "ambiguous" }),
    "An ambiguous family/variant must not be captured");
});
