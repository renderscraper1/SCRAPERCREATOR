/**
 * Evaluates the proposed robots.txt Visit-time extension in UTC.
 *
 * The original Extended Robots Exclusion v2.0 proposal defines <time> as
 * UT/GMT. RFC 9309 does not include this extension, but sites that publish
 * Visit-time are interpreted according to that proposal.
 *
 * Accepted examples: 0300-1200, 03:00-12:00. Multiple directives are treated
 * as alternative daily windows. Invalid windows fail closed.
 */
export type VisitTimeWindow = {
  startMinute: number;
  endMinute: number;
};

const MINUTES_PER_DAY = 24 * 60;
const MS_PER_MINUTE = 60 * 1000;
const MS_PER_DAY = MINUTES_PER_DAY * MS_PER_MINUTE;

function parseClock(value: string): number | null {
  const match = /^(\d{2}):?(\d{2})$/.exec(value.trim());
  if (!match) return null;

  const hour = Number(match[1]);
  const minute = Number(match[2]);
  if (!Number.isInteger(hour) || hour < 0 || hour > 23 ||
      !Number.isInteger(minute) || minute < 0 || minute > 59) {
    return null;
  }
  return hour * 60 + minute;
}

export function parseVisitTimeWindow(value: string): VisitTimeWindow | null {
  const match = /^\s*(\d{2}:?\d{2})\s*-\s*(\d{2}:?\d{2})\s*$/.exec(value);
  if (!match) return null;

  const startMinute = parseClock(match[1]);
  const endMinute = parseClock(match[2]);
  if (startMinute === null || endMinute === null || startMinute === endMinute) {
    return null;
  }
  return { startMinute, endMinute };
}

/**
 * Returns zero when the current instant is inside any permitted window.
 * Otherwise returns the number of seconds until the next window opens.
 *
 * Overnight ranges such as 2300-0200 are supported. Windows use UTC and
 * are evaluated against the supplied instant for deterministic tests.
 */
export function visitTimeRetryAfterSeconds(
  visitTimes: readonly string[],
  now: Date = new Date(),
): number {
  if (visitTimes.length === 0) return 0;
  const nowMs = now.getTime();
  if (!Number.isFinite(nowMs)) throw new Error("robots_visit_time_invalid");

  const windows = visitTimes.map(parseVisitTimeWindow);
  if (windows.some((window) => window === null)) {
    throw new Error("robots_visit_time_invalid");
  }

  const todayUtc = Date.UTC(
    now.getUTCFullYear(),
    now.getUTCMonth(),
    now.getUTCDate(),
  );

  let nextStartMs = Number.POSITIVE_INFINITY;
  for (const window of windows as VisitTimeWindow[]) {
    // Include yesterday so an overnight window can still be active after
    // UTC midnight, and tomorrow so the next permitted start is found.
    for (const dayOffset of [-1, 0, 1, 2]) {
      const startMs = todayUtc + dayOffset * MS_PER_DAY +
        window.startMinute * MS_PER_MINUTE;
      let endMs = todayUtc + dayOffset * MS_PER_DAY +
        window.endMinute * MS_PER_MINUTE;
      if (endMs <= startMs) endMs += MS_PER_DAY;

      if (nowMs >= startMs && nowMs < endMs) return 0;
      if (startMs > nowMs && startMs < nextStartMs) {
        nextStartMs = startMs;
      }
    }
  }

  if (!Number.isFinite(nextStartMs)) {
    throw new Error("robots_visit_time_invalid");
  }

  return Math.max(
    1,
    Math.min(86_400, Math.ceil((nextStartMs - nowMs) / 1_000)),
  );
}
