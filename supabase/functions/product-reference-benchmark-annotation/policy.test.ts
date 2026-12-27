import {
  canAnnotate,
  canAnnotateRound,
  canFinalize,
  canViewAdjudicationContext,
  hasSpoofedReviewerIdentity,
} from "./policy.ts";

function assert(condition: unknown, message: string): asserts condition {
  if (!condition) throw new Error(message);
}

Deno.test("client-supplied reviewer identifiers are rejected", () => {
  for (const field of ["annotator_id", "annotator_type", "annotator_version", "adjudicator_id"]) {
    assert(hasSpoofedReviewerIdentity({ action: "annotate", [field]: "forged" }),
      "Expected identity override rejection for " + field);
  }
  assert(!hasSpoofedReviewerIdentity({
    action: "annotate",
    page_id: "10000000-0000-4000-8000-000000000001",
    field_name: "name",
  }), "Ordinary annotation fields must not be treated as identity overrides");
});

Deno.test("only active allowlisted reviewer roles can annotate", () => {
  assert(canAnnotate("annotator"), "Annotators must be able to record evidence");
  assert(canAnnotate("adjudicator"), "Adjudicators must be able to record evidence");
  assert(canAnnotate("admin"), "Admins must be able to record evidence");
  assert(!canAnnotate("viewer") && !canAnnotate(null) && !canAnnotate(undefined),
    "Unknown roles must be denied");
});

Deno.test("only adjudicators and admins can finalize labels", () => {
  assert(canFinalize("adjudicator") && canFinalize("admin"),
    "Adjudicators and admins must be able to finalize");
  assert(!canFinalize("annotator") && !canFinalize("viewer"),
    "Regular annotators must not finalize labels");
});


Deno.test("only adjudicators and admins can view peer annotations for adjudication", () => {
  assert(canViewAdjudicationContext("adjudicator") && canViewAdjudicationContext("admin"),
    "Adjudicators and admins must be able to inspect conflicting evidence");
  assert(!canViewAdjudicationContext("annotator") && !canViewAdjudicationContext("viewer"),
    "Ordinary annotators must not see peer annotations before submitting their own");
});

Deno.test("rounds after the initial independent review require an adjudicator", () => {
  assert(canAnnotateRound("annotator", 1), "Regular reviewers may submit the first independent round");
  assert(!canAnnotateRound("annotator", 2), "Regular reviewers cannot create adjudication rounds");
  assert(canAnnotateRound("adjudicator", 2), "Adjudicators may submit the third-person review");
  assert(!canAnnotateRound("admin", 6), "Rounds outside the database contract must be denied");
});
