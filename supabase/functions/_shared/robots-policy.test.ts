import { hasExplicitAiInputPermission, parseRobotsPolicyText, isRobotsPathAllowed, robotsPolicyForUrl } from "./robots-policy.ts";

function assert(condition: unknown, message: string): asserts condition {
  if (!condition) throw new Error(message);
}

Deno.test("AI input requires an explicit positive Content-Signal", () => {
  assert(hasExplicitAiInputPermission(["ai-input=yes"]), "Explicit ai-input=yes should permit AI input");
  assert(hasExplicitAiInputPermission(["search=yes", " AI-INPUT=YES "]), "Signals should be normalized before matching");
  assert(!hasExplicitAiInputPermission([]), "Missing ai-input signal must not grant permission");
  assert(!hasExplicitAiInputPermission(["search=yes", "ai-train=no"]), "Unrelated signals must not grant AI input permission");
  assert(!hasExplicitAiInputPermission(["ai-input=no"]), "Explicit ai-input=no must deny AI input");
  assert(!hasExplicitAiInputPermission(["ai-input=unknown"]), "Unknown ai-input values must fail closed");
});

Deno.test("parses crawl pacing, visit-time and content-signal directives", () => {
  const parsed = parseRobotsPolicyText(`
User-agent: *
Disallow: /private
Crawl-delay: 2
Request-rate: 3/60
Visit-time: 0100-0500
Content-Signal: search=yes, ai-train=no
`, "UniversalProductExtractor");

  assert(parsed.crawlDelaySeconds === 2, "Crawl-delay was not parsed");
  assert(parsed.requestRate?.requests === 3, "Request-rate request count was not parsed");
  assert(parsed.requestRate?.seconds === 60, "Request-rate window was not parsed");
  assert(parsed.visitTimes[0] === "0100-0500", "Visit-time was not retained");
  assert(parsed.contentSignals.includes("ai-train=no"), "ai-train=no was not retained");
  assert(parsed.contentSignals.includes("search=yes"), "search=yes was not retained");
  assert(!isRobotsPathAllowed("/private/item", parsed.rules), "Disallowed path was allowed");
  assert(isRobotsPathAllowed("/products/1", parsed.rules), "Unmatched public path was denied");
});

Deno.test("the most specific matching user-agent group is selected", () => {
  const parsed = parseRobotsPolicyText(`
User-agent: *
Disallow: /all
Crawl-delay: 1

User-agent: UniversalProductExtractor
Allow: /all
Crawl-delay: 5
Request-rate: 1/30
`, "UniversalProductExtractor");

  assert(isRobotsPathAllowed("/all", parsed.rules), "Specific agent Allow did not override wildcard Disallow");
  assert(parsed.crawlDelaySeconds === 5, "Specific agent pacing did not override wildcard pacing");
  assert(parsed.requestRate?.requests === 1 && parsed.requestRate.seconds === 30,
    "Specific agent Request-rate was not selected");
});

Deno.test("longest path rule wins and Allow wins equal-specificity ties", () => {
  const parsed = parseRobotsPolicyText(`
User-agent: *
Disallow: /catalog
Allow: /catalog/public
Disallow: /catalog/public
`, "UniversalProductExtractor");
  assert(!isRobotsPathAllowed("/catalog/private", parsed.rules), "Longer Disallow did not win");
  assert(isRobotsPathAllowed("/catalog/public", parsed.rules), "Allow did not win an equal-specificity tie");
});

Deno.test("malformed Request-rate values are ignored rather than trusted", () => {
  const parsed = parseRobotsPolicyText(`
User-agent: *
Request-rate: 0/60
Request-rate: 4/0
Request-rate: many
`, "UniversalProductExtractor");
  assert(parsed.requestRate === null, "Malformed Request-rate must not create a pacing value");
});

Deno.test("robots.txt redirects to a homepage fail closed", async () => {
  const originalFetch = globalThis.fetch;
  globalThis.fetch = async () => new Response(null, {
    status: 302,
    headers: { location: "/" },
  });
  try {
    let rejected = false;
    try {
      await robotsPolicyForUrl(new URL("https://redirect-test.example/products/1"), "UniversalProductExtractor");
    } catch (error) {
      rejected = error instanceof Error && error.message === "robots_unavailable";
    }
    assert(rejected, "A redirect from robots.txt to the homepage must not be treated as an empty allow policy");
  } finally {
    globalThis.fetch = originalFetch;
  }
});
Deno.test("robots.txt HTML and anti-bot challenge responses fail closed", async () => {
  const originalFetch = globalThis.fetch;
  globalThis.fetch = async () => new Response(
    "<!doctype html><html><body>Verify you are human</body></html>",
    { status: 200, headers: { "content-type": "text/html; charset=utf-8" } },
  );
  try {
    let rejected = false;
    try {
      await robotsPolicyForUrl(new URL("https://html-challenge-test.example/products/1"), "UniversalProductExtractor");
    } catch (error) {
      rejected = error instanceof Error && error.message === "robots_unavailable";
    }
    assert(rejected, "HTML challenge pages must not be interpreted as empty robots policies");
  } finally {
    globalThis.fetch = originalFetch;
  }
});


Deno.test("global content signals apply outside user-agent groups", () => {
  const parsed = parseRobotsPolicyText(`
Content-Signal: ai-train=no, ai-input=no

User-agent: *
Allow: /
`, "UniversalProductExtractor");
  assert(parsed.contentSignals.includes("ai-train=no"), "Global ai-train=no was ignored");
  assert(parsed.contentSignals.includes("ai-input=no"), "Global ai-input=no was ignored");
});

Deno.test("path-scoped Content-Signal overrides the global signal only on matching pages", async () => {
  const originalFetch = globalThis.fetch;
  globalThis.fetch = async () => new Response(
    `User-agent: *
Content-Signal: ai-input=no, ai-train=no
Content-Signal: /about/ ai-input=yes, use=reference
Allow: /
`,
    { status: 200, headers: { "content-type": "text/plain; charset=utf-8" } },
  );
  try {
    const about = await robotsPolicyForUrl(
      new URL("https://path-signal-test.example/about/product"),
      "UniversalProductExtractor",
    );
    const blog = await robotsPolicyForUrl(
      new URL("https://path-signal-test.example/blog/product"),
      "UniversalProductExtractor",
    );
    assert(about.contentSignals.includes("ai-input=yes"), "Path-scoped AI input permission did not override the global signal");
    assert(about.contentSignals.includes("ai-train=no"), "Global AI training restriction was lost");
    assert(about.contentSignals.includes("use=reference"), "Path-scoped content-use metadata was not retained");
    assert(blog.contentSignals.includes("ai-input=no"), "Global AI input restriction was not retained outside the path");
    assert(!blog.contentSignals.includes("ai-input=yes"), "Path-scoped permission leaked to unrelated pages");
  } finally {
    globalThis.fetch = originalFetch;
  }
});

Deno.test("blank lines do not split a robots group before a new user-agent", () => {
  const parsed = parseRobotsPolicyText(`
User-agent: *
Disallow: /private

Crawl-delay: 7
Request-rate: 1/30
`, "UniversalProductExtractor");
  assert(parsed.crawlDelaySeconds === 7, "Crawl-delay after a blank line was dropped from the current group");
  assert(parsed.requestRate?.requests === 1 && parsed.requestRate.seconds === 30,
    "Request-rate after a blank line was dropped from the current group");
});

Deno.test("Request-rate parses second, minute and hour window units", () => {
  const parsed = parseRobotsPolicyText(`
User-agent: *
Request-rate: 1/10m
Request-rate: 2/1h
`, "UniversalProductExtractor");
  assert(parsed.requestRate?.requests === 2, "The most restrictive request-rate count was not selected");
  assert(parsed.requestRate.seconds === 3600, "The hour unit was not converted to seconds");
});


Deno.test("follows a canonical www robots.txt redirect and applies its rules to the original host", async () => {
  const originalFetch = globalThis.fetch;
  const calls: string[] = [];
  globalThis.fetch = async (input) => {
    const requestedUrl = String(input);
    calls.push(requestedUrl);
    if (requestedUrl === "https://canonical-redirect-test.example/robots.txt") {
      return new Response(null, {
        status: 301,
        headers: { location: "https://www.canonical-redirect-test.example/robots.txt" },
      });
    }
    if (requestedUrl === "https://www.canonical-redirect-test.example/robots.txt") {
      return new Response(
        `User-agent: *
Disallow: /products/private
Allow: /
Content-Signal: ai-train=no
`,
        { status: 200, headers: { "content-type": "text/plain; charset=utf-8" } },
      );
    }
    return new Response("unexpected fetch target", { status: 500 });
  };
  try {
    const policy = await robotsPolicyForUrl(
      new URL("https://canonical-redirect-test.example/products/private/item"),
      "UniversalProductExtractor",
    );
    assert(calls.length === 2, "The canonical www robots target was not fetched exactly once");
    assert(calls[0] === "https://canonical-redirect-test.example/robots.txt", "The original robots URL was not requested first");
    assert(calls[1] === "https://www.canonical-redirect-test.example/robots.txt", "The canonical www robots URL was not followed");
    assert(!policy.allowed, "The redirected robots policy was not applied to the original product path");
    assert(policy.contentSignals.includes("ai-train=no"), "Content-Signal was lost after the canonical redirect");
  } finally {
    globalThis.fetch = originalFetch;
  }
});

Deno.test("robots.txt redirects to an unrelated authority remain fail closed", async () => {
  const originalFetch = globalThis.fetch;
  const calls: string[] = [];
  globalThis.fetch = async (input) => {
    calls.push(String(input));
    return new Response(null, {
      status: 302,
      headers: { location: "https://unrelated-robots-host.example/robots.txt" },
    });
  };
  try {
    let rejected = false;
    try {
      await robotsPolicyForUrl(
        new URL("https://cross-authority-redirect-test.example/products/1"),
        "UniversalProductExtractor",
      );
    } catch (error) {
      rejected = error instanceof Error && error.message === "robots_unavailable";
    }
    assert(rejected, "An unrelated authority must fail closed");
    assert(calls.length === 1, "The extractor attempted to fetch an unrelated redirect authority");
  } finally {
    globalThis.fetch = originalFetch;
  }
});

Deno.test("robots.txt canonical redirects may upgrade HTTP to HTTPS", async () => {
  const originalFetch = globalThis.fetch;
  const calls: string[] = [];
  globalThis.fetch = async (input) => {
    const requestedUrl = String(input);
    calls.push(requestedUrl);
    if (requestedUrl === "http://http-upgrade-test.example/robots.txt") {
      return new Response(null, {
        status: 301,
        headers: { location: "https://www.http-upgrade-test.example/robots.txt" },
      });
    }
    return new Response(`User-agent: *
Disallow: /private
`, {
      status: 200,
      headers: { "content-type": "text/plain; charset=utf-8" },
    });
  };
  try {
    const policy = await robotsPolicyForUrl(
      new URL("http://http-upgrade-test.example/private/item"),
      "UniversalProductExtractor",
    );
    assert(calls.length === 2, "The HTTPS canonical robots target was not followed");
    assert(calls[1] === "https://www.http-upgrade-test.example/robots.txt", "The HTTP-to-HTTPS redirect target was not used");
    assert(!policy.allowed, "The upgraded robots policy was not applied to the original HTTP URL path");
  } finally {
    globalThis.fetch = originalFetch;
  }
});

Deno.test("robots.txt HTTPS-to-HTTP redirects fail closed", async () => {
  const originalFetch = globalThis.fetch;
  globalThis.fetch = async () => new Response(null, {
    status: 301,
    headers: { location: "http://www.downgrade-test.example/robots.txt" },
  });
  try {
    let rejected = false;
    try {
      await robotsPolicyForUrl(
        new URL("https://downgrade-test.example/products/1"),
        "UniversalProductExtractor",
      );
    } catch (error) {
      rejected = error instanceof Error && error.message === "robots_unavailable";
    }
    assert(rejected, "An HTTPS-to-HTTP robots redirect must fail closed");
  } finally {
    globalThis.fetch = originalFetch;
  }
});

Deno.test("robots.txt canonical www redirect loops fail closed", async () => {
  const originalFetch = globalThis.fetch;
  globalThis.fetch = async (input) => {
    const requestedUrl = String(input);
    return new Response(null, {
      status: 302,
      headers: {
        location: requestedUrl.startsWith("https://loop-test.example/")
          ? "https://www.loop-test.example/robots.txt"
          : "https://loop-test.example/robots.txt",
      },
    });
  };
  try {
    let rejected = false;
    try {
      await robotsPolicyForUrl(
        new URL("https://loop-test.example/products/1"),
        "UniversalProductExtractor",
      );
    } catch (error) {
      rejected = error instanceof Error && error.message === "robots_unavailable";
    }
    assert(rejected, "A redirect loop must fail closed");
  } finally {
    globalThis.fetch = originalFetch;
  }
});

Deno.test("robots HTML bodies fail closed even when the content-type is mislabeled", async () => {
  const originalFetch = globalThis.fetch;
  globalThis.fetch = async () => new Response(
    "<!doctype html><html><body>Welcome to the store</body></html>",
    { status: 200, headers: { "content-type": "text/plain; charset=utf-8" } },
  );
  try {
    let rejected = false;
    try {
      await robotsPolicyForUrl(
        new URL("https://mislabelled-html-robots-test.example/products/1"),
        "UniversalProductExtractor",
      );
    } catch (error) {
      rejected = error instanceof Error && error.message === "robots_unavailable";
    }
    assert(rejected, "An HTML body must not be accepted as a robots policy because its header says text/plain");
  } finally {
    globalThis.fetch = originalFetch;
  }
});


Deno.test("blank lines between user-agent and rules do not discard the group", () => {
  const parsed = parseRobotsPolicyText(`
User-agent: *

Disallow: /basket/
Disallow: /checkout/
Disallow: /search/
 
User-agent: Pinterestbot
Crawl-delay: 1
`, "UniversalProductExtractor");

  assert(!isRobotsPathAllowed("/basket/cart", parsed.rules),
    "A site-wide Disallow after a blank line was ignored");
  assert(!isRobotsPathAllowed("/checkout/start", parsed.rules),
    "A second site-wide Disallow after a blank line was ignored");
  assert(isRobotsPathAllowed("/departments/item/123.prd", parsed.rules),
    "An unmatched product detail path should remain allowed");
  assert(parsed.crawlDelaySeconds === null,
    "A Pinterestbot-only Crawl-delay leaked into the UniversalProductExtractor group");
});
