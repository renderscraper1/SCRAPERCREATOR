export type ReviewerRole = "annotator" | "adjudicator" | "admin";

const SPOOFABLE_IDENTITY_FIELDS = [
  "annotator_id",
  "annotator_type",
  "annotator_version",
  "adjudicator_id",
] as const;

export function hasSpoofedReviewerIdentity(body: Record<string, unknown>): boolean {
  return SPOOFABLE_IDENTITY_FIELDS.some((field) =>
    Object.prototype.hasOwnProperty.call(body, field)
  );
}

export function canAnnotate(role: unknown): role is ReviewerRole {
  return role === "annotator" || role === "adjudicator" || role === "admin";
}

export function canFinalize(role: unknown): role is "adjudicator" | "admin" {
  return role === "adjudicator" || role === "admin";
}

export function canViewAdjudicationContext(role: unknown): role is "adjudicator" | "admin" {
  return canFinalize(role);
}

export function canAnnotateRound(role: unknown, round: number): boolean {
  if (!canAnnotate(role)) return false;
  return Number.isInteger(round) && round >= 1 && round <= 5 &&
    (round === 1 || canFinalize(role));
}
