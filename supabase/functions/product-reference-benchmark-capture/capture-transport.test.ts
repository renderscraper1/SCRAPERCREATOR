import {
  CaptureError,
  fetchReferencePage,
  makeResultMetadata,
  type CaptureOutcome,
  type CaptureFetchDependencies,
  type CaptureJob,
} from "./index.ts";

function assert(condition: unknown, message: string): asserts condition {
  if (!condition) throw new Error(message);
}

function makeJob(
  referenceUrl = "https://shop.example.com/products/one",
  metadata: Record<string, unknown> = {},
): CaptureJob {
  return {
    page_id: "00000000-0000-4000-8000-000000000111",
    manifest_id: "00000000-0000-4000-8000-000000000222",
    reference_url: referenceUrl,
    root_domain: "shop.example.com",
    partition_name: "holdout",
    reference_gtin: "7790000000001",
    product_family_key: null,
    variant_key: null,
    variant_review_status: "confirmed",
    lease_token: "00000000-0000-4000-8000-000000000333",
    lease_expires_at: "2026-12-27T04:00:00.000Z",
    capture_attempts: 1,
    page_capture_metadata: metadata,
  };
}

function dependencies(
  overrides: Partial<CaptureFetchDependencies> = {},
): CaptureFetchDependencies {
  return {
    robotsPolicy: async () => ({
      allowed: true,
      crawlDelaySeconds: null,
      requestRate: null,
      visitTimes: [],
      contentSignals: [],
    }),
    visitTimeRetryAfterSeconds: () => 0,
    reserveOriginRequest: async () => ({ granted: true }),
    fetchPage: async () => new Response("<html>ok</html>", {
      status: 200,
      headers: { "content-type": "text/html; charset=utf-8" },
    }),
    maxPageBytes: 1_000,
    fetchTimeoutMs: 100,
    ...overrides,
  };
}

async function expectCaptureError(
  operation: Promise<unknown>,
  status: "blocked" | "failed" | "indeterminate",
  code: string,
): Promise<CaptureError> {
  try {
    await operation;
  } catch (error) {
    assert(error instanceof CaptureError, "Expected a typed CaptureError");
    assert(error.captureStatus === status, "Expected status " + status + ", got " + error.captureStatus);
    assert(error.message === code, "Expected error " + code + ", got " + error.message);
    return error;
  }
  throw new Error("Expected capture failure " + code);
}

Deno.test("robots disallow stops before origin reservation or product fetch", async () => {
  let originCalls = 0;
  let fetchCalls = 0;
  const error = await expectCaptureError(
    fetchReferencePage(makeJob(), Date.now(), dependencies({
      robotsPolicy: async () => ({
        allowed: false,
        crawlDelaySeconds: null,
        requestRate: null,
        visitTimes: [],
        contentSignals: ["ai-train=no"],
      }),
      reserveOriginRequest: async () => {
        originCalls++;
        return { granted: true };
      },
      fetchPage: async () => {
        fetchCalls++;
        return new Response("<html/>");
      },
    })),
    "blocked",
    "robots_disallowed",
  );
  assert(error.robotsStatus === "disallowed", "Robots denial must be explicit");
  assert(error.policyObservations[0]?.robots_allowed === false, "The denial observation must be persisted");
  assert(originCalls === 0 && fetchCalls === 0, "No origin or product fetch may happen after robots denial");
});

Deno.test("robots unknown fails closed and preserves no speculative allowance", async () => {
  let fetchCalls = 0;
  const error = await expectCaptureError(
    fetchReferencePage(makeJob(), Date.now(), dependencies({
      robotsPolicy: async () => {
        throw new Error("robots_fetch_unavailable");
      },
      fetchPage: async () => {
        fetchCalls++;
        return new Response("<html/>");
      },
    })),
    "failed",
    "robots_unavailable",
  );
  assert(error.robotsStatus === "unknown", "Unavailable robots policy must remain unknown");
  assert(error.retryAfterSeconds === 1_800, "Robots failure retry must be conservative");
  assert(fetchCalls === 0, "Unknown robots must never fetch the product");
});

Deno.test("redirect budget deferral stores canonical hop and retry resumes only that URL", async () => {
  const originUrls: string[] = [];
  const fetchUrls: string[] = [];
  const robotsUrls: string[] = [];
  let budgetCalls = 0;

  const firstDependencies = dependencies({
    robotsPolicy: async (url) => {
      robotsUrls.push(url.toString());
      return {
        allowed: true,
        crawlDelaySeconds: null,
        requestRate: null,
        visitTimes: [],
        contentSignals: ["ai-train=no"],
      };
    },
    reserveOriginRequest: async (args) => {
      originUrls.push(String(args.p_policy_metadata.url_host));
      budgetCalls++;
      return budgetCalls === 1
        ? { granted: true }
        : { granted: false, retry_after_ms: 2_000 };
    },
    fetchPage: async (input) => {
      fetchUrls.push(String(input));
      return new Response(null, {
        status: 301,
        headers: { location: "https://www.shop.example.com/products/one" },
      });
    },
  });

  const firstError = await expectCaptureError(
    fetchReferencePage(makeJob(), Date.now(), firstDependencies),
    "failed",
    "origin_rate_limited",
  );

  assert(firstError.resumeUrl === "https://www.shop.example.com/products/one",
    "The canonical redirect target must be persisted as the resume URL");
  assert(firstError.policyObservations.length === 2,
    "Robots must be rechecked at the redirected host before deferral");
  assert(firstError.policyObservations.every((item) => item.content_signals?.includes("ai-train=no")),
    "AI-train=no must be preserved on the deferred redirect attempt");
  assert(fetchUrls.length === 1 && fetchUrls[0].includes("/products/one"),
    "The rate-limited canonical target must not be fetched yet");

  const resumedUrls: string[] = [];
  const resumed = await fetchReferencePage(
    makeJob("https://shop.example.com/products/one", {
      benchmark_capture: { resume_url: firstError.resumeUrl },
    }),
    Date.now(),
    dependencies({
      robotsPolicy: async (url) => {
        resumedUrls.push(url.toString());
        return {
          allowed: true,
          crawlDelaySeconds: null,
          requestRate: null,
          visitTimes: [],
          contentSignals: ["ai-train=no"],
        };
      },
      fetchPage: async (input) => {
        fetchUrls.push(String(input));
        return new Response("<html>canonical page</html>", {
          status: 200,
          headers: { "content-type": "text/html; charset=utf-8" },
        });
      },
    }),
  );

  assert(resumed.finalUrl === "https://www.shop.example.com/products/one",
    "A retry must begin at the previously validated canonical URL");
  assert(resumed.pageSha256 !== null && /^[0-9a-f]{64}$/.test(resumed.pageSha256),
    "A successful response must produce a SHA-256 digest");
  assert(resumedUrls.length === 1 && resumedUrls[0] === resumed.finalUrl,
    "Robots must be rechecked on the resumed hop");
  assert(fetchUrls[1] === resumed.finalUrl, "The retry must not replay the original redirect");
  assert(originUrls.length === 2, "Both redirect hops must reserve the shared origin budget");
});

Deno.test("cross-domain redirect is blocked before the foreign target is fetched", async () => {
  const fetched: string[] = [];
  const error = await expectCaptureError(
    fetchReferencePage(makeJob(), Date.now(), dependencies({
      robotsPolicy: async () => ({
        allowed: true,
        crawlDelaySeconds: null,
        requestRate: null,
        visitTimes: [],
        contentSignals: ["ai-train=no"],
      }),
      fetchPage: async (input) => {
        fetched.push(String(input));
        return new Response(null, {
          status: 302,
          headers: { location: "https://attacker.example.net/collect" },
        });
      },
    })),
    "blocked",
    "cross_domain_redirect",
  );
  assert(error.robotsStatus === "allowed", "The original origin passed its own robots check");
  assert(
    error.policyObservations[0]?.content_signals?.includes("ai-train=no"),
    "A blocked redirect must preserve the content-restriction signal observed before it",
  );
  assert(fetched.length === 1 && fetched[0].includes("shop.example.com"),
    "No request may be sent to the foreign redirect target");
});

Deno.test("404 is indeterminate and 429 is retryable with its server delay", async () => {
  const notFound = await expectCaptureError(
    fetchReferencePage(makeJob(), Date.now(), dependencies({
      robotsPolicy: async () => ({
        allowed: true,
        crawlDelaySeconds: null,
        requestRate: null,
        visitTimes: [],
        contentSignals: ["ai-train=no"],
      }),
      fetchPage: async () => new Response("not found", { status: 404 }),
    })),
    "indeterminate",
    "http_404",
  );
  assert(notFound.httpStatus === 404, "404 evidence must retain the status code");
  assert(
    notFound.policyObservations[0]?.content_signals?.includes("ai-train=no"),
    "A 404 result must preserve robots content signals for evaluation-only handling",
  );

  const throttled = await expectCaptureError(
    fetchReferencePage(makeJob(), Date.now(), dependencies({
      fetchPage: async () => new Response("slow down", {
        status: 429,
        headers: { "retry-after": "17" },
      }),
    })),
    "failed",
    "http_429",
  );
  assert(throttled.retryAfterSeconds === 17, "429 Retry-After must be honoured");
  assert(throttled.resumeUrl === "https://shop.example.com/products/one",
    "Transient HTTP failures must preserve the current URL for retry");
});

Deno.test("oversized responses are blocked without keeping the response body", async () => {
  await expectCaptureError(
    fetchReferencePage(makeJob(), Date.now(), dependencies({
      maxPageBytes: 5,
      fetchPage: async () => new Response(new Uint8Array([1, 2, 3, 4, 5, 6]), {
        status: 200,
        headers: { "content-type": "text/html" },
      }),
    })),
    "blocked",
    "page_too_large",
  );
});

Deno.test("fetch timeout is retryable and resumes the same URL", async () => {
  const error = await expectCaptureError(
    fetchReferencePage(makeJob(), Date.now(), dependencies({
      fetchTimeoutMs: 5,
      fetchPage: async (_input, init) => await new Promise<Response>((_resolve, reject) => {
        const signal = init?.signal;
        if (signal?.aborted) {
          reject(new DOMException("Aborted", "AbortError"));
          return;
        }
        signal?.addEventListener("abort", () => {
          reject(new DOMException("Aborted", "AbortError"));
        }, { once: true });
      }),
    })),
    "failed",
    "fetch_timeout",
  );
  assert(error.resumeUrl === "https://shop.example.com/products/one",
    "A timeout retry must restart at the same page URL");
});


Deno.test("holdout capture metadata is always evaluation-only even without content restrictions", () => {
  const outcome: Omit<CaptureOutcome, "metadata"> = {
    status: "captured",
    robotsStatus: "allowed",
    finalUrl: "https://shop.example.com/products/one",
    httpStatus: 200,
    pageSha256: "a".repeat(64),
    errorCode: null,
    retryAfterSeconds: 0,
    resumeUrl: null,
  };
  const holdoutJob = makeJob("https://shop.example.com/products/one", {
    product_page_url_review: { evaluation_only: false },
  });
  const holdoutMetadata = makeResultMetadata(holdoutJob, outcome, [], Date.now());
  assert(holdoutMetadata.evaluation_only === true,
    "Every holdout capture must be marked evaluation-only regardless of robots content signals");
  assert(holdoutMetadata.training_ingestion === "prohibited",
    "Benchmark captures must never enter training ingestion");
  assert(holdoutMetadata.product_extractions_written === false,
    "Reference capture must not write product extractions");
});

Deno.test("train captures preserve content-based evaluation restrictions without inheriting holdout status", () => {
  const outcome: Omit<CaptureOutcome, "metadata"> = {
    status: "captured",
    robotsStatus: "allowed",
    finalUrl: "https://shop.example.com/products/one",
    httpStatus: 200,
    pageSha256: "b".repeat(64),
    errorCode: null,
    retryAfterSeconds: 0,
    resumeUrl: null,
  };
  const unrestrictedTrainJob: CaptureJob = {
    ...makeJob("https://shop.example.com/products/one", {
      product_page_url_review: { evaluation_only: false },
    }),
    partition_name: "train",
  };
  const unrestricted = makeResultMetadata(unrestrictedTrainJob, outcome, [], Date.now());
  assert(unrestricted.evaluation_only === false,
    "Train partition must not be made evaluation-only solely because it uses the same capture worker");

  const restrictedTrainJob: CaptureJob = {
    ...unrestrictedTrainJob,
    page_capture_metadata: { robots_audit: { content_signals: ["ai-train=no"] } },
  };
  const restricted = makeResultMetadata(restrictedTrainJob, outcome, [], Date.now());
  assert(restricted.evaluation_only === true && restricted.ai_train_no === true,
    "AI-train=no must remain evaluation-only in train partitions");
});
