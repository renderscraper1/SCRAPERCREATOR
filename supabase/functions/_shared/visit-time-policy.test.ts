import {
  parseVisitTimeWindow,
  visitTimeRetryAfterSeconds,
} from "./visit-time-policy.ts";

function assert(condition: unknown, message: string): asserts condition {
  if (!condition) throw new Error(message);
}

Deno.test("parses compact and colon-separated UTC Visit-time windows", () => {
  const compact = parseVisitTimeWindow("0300-1200");
  const colon = parseVisitTimeWindow("03:00-12:00");
  assert(compact?.startMinute === 180 && compact.endMinute === 720,
    "Compact HHMM format was not parsed");
  assert(colon?.startMinute === 180 && colon.endMinute === 720,
    "Colon-separated HH:MM format was not parsed");
});

Deno.test("allows extraction inside the configured UTC window", () => {
  const now = new Date("2026-12-27T08:30:00.000Z");
  assert(visitTimeRetryAfterSeconds(["0300-1200"], now) === 0,
    "A UTC instant inside 03:00-12:00 should be allowed");
});

Deno.test("defers until the next UTC window opens", () => {
  const now = new Date("2026-12-27T02:59:00.000Z");
  assert(visitTimeRetryAfterSeconds(["0300-1200"], now) === 60,
    "The crawler should wait exactly 60 seconds until 03:00 UTC");
});

Deno.test("defers to the following day when the UTC window has closed", () => {
  const now = new Date("2026-12-27T12:00:00.000Z");
  const expected = 15 * 60 * 60;
  assert(visitTimeRetryAfterSeconds(["0300-1200"], now) === expected,
    "After 12:00 UTC, the next opening should be 03:00 UTC tomorrow");
});

Deno.test("supports overnight windows across UTC midnight", () => {
  const within = new Date("2026-12-27T01:00:00.000Z");
  const closed = new Date("2026-12-27T02:00:00.000Z");
  assert(visitTimeRetryAfterSeconds(["2300-0200"], within) === 0,
    "The overnight window should remain open after midnight");
  assert(visitTimeRetryAfterSeconds(["2300-0200"], closed) === 21 * 60 * 60,
    "At the closing boundary, the next opening should be 23:00 UTC");
});

Deno.test("multiple Visit-time directives are alternative windows", () => {
  const now = new Date("2026-12-27T02:30:00.000Z");
  assert(visitTimeRetryAfterSeconds(["0100-0200", "0300-0400"], now) === 30 * 60,
    "The next of multiple windows should be selected");
});

Deno.test("an active overnight window wins over a later window", () => {
  const now = new Date("2026-12-27T01:00:00.000Z");
  assert(visitTimeRetryAfterSeconds(["2300-0200", "0300-0400"], now) === 0,
    "An active overnight window should allow the fetch");
});

Deno.test("invalid and zero-length windows fail closed", () => {
  for (const value of ["2500-2600", "0300-0300", "03:00-12", "noon-1300"]) {
    let rejected = false;
    try {
      visitTimeRetryAfterSeconds([value], new Date("2026-12-27T08:00:00.000Z"));
    } catch (error) {
      rejected = error instanceof Error && error.message === "robots_visit_time_invalid";
    }
    assert(rejected, "Invalid Visit-time window was not rejected: " + value);
  }
});

Deno.test("no Visit-time directives do not add a schedule delay", () => {
  assert(visitTimeRetryAfterSeconds([], new Date("2026-12-27T00:00:00.000Z")) === 0,
    "An empty Visit-time list should not delay extraction");
});
