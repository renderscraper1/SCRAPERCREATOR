# SCRAPERCREATOR benchmark reviewer guide

## Purpose and independence

This workflow creates reference labels to evaluate the Universal Product Extractor on unseen stores. Reviewers must not be shown:
- extractor output or previously extracted product records;
- strategy candidates, scraper code, selector suggestions or parser confidence;
- labels or submissions from another initial reviewer.

A page must already have a successful robots-allowed capture, a confirmed product-detail route review, and a completed product-family/variant review before field annotation. A failed parser lookup is never evidence that a field is absent.

Two different, actually independent human reviewers must inspect every holdout page-field. Distinct Supabase accounts are only a technical identity boundary; they are not proof that the accounts belong to different people. The benchmark owner must authorize separate real people and must not register alternate accounts belonging to the same person as independent reviewers.

## Before reviewing a page

1. Sign in with the Supabase account explicitly authorized for the assigned reviewer role.
2. Confirm the reviewer identity resolver recognizes the account as active.
3. Open only the assigned captured reference page and the approved authoritative sources needed for that field.
4. Do not open the extractor's product record, scraper diagnostics, strategy output or another reviewer's submission.
5. Recheck the page identity: exact final/reference URL, product, package size, model, colour, volume, bundle count and other variant-defining attributes.
6. If the product or variant cannot be established, stop and mark the affected evidence as **indeterminate**; do not guess.

## Availability states

Use exactly one state per field:
- **present**: evidence directly supports a value.
- **absent_not_published**: a reviewer inspected the relevant allowed source and confirmed the field is not published there.
- **not_applicable**: the field has no semantic meaning for this product.
- **indeterminate**: blocked, ambiguous, contradictory or identity/variant cannot be resolved.

Do not use absent_not_published merely because text, an image or a selector was difficult to locate. Do not infer a field from another field unless the field's evidence policy below explicitly permits that source.

## Field-specific evidence

| Field | What to record | Primary evidence rule |
|---|---|---|
| name | Product's displayed title/name | The product's own page; preserve the observed wording. |
| brand | Displayed brand/manufacturer | Product page or other approved authoritative source; do not infer from the title alone. |
| category | Direct category evidence | Product page taxonomy or reviewed retailer category/breadcrumb source. Keep raw evidence distinct from canonical mapping. |
| subcategory | Direct subcategory evidence | Same policy as category; do not manufacture a deeper taxonomy level. |
| price | Amount and price type | Record regular/sale/quote-required/out-of-stock separately; record the observation time. |
| currency | Explicit currency | Prefer an explicit currency marker or authoritative locale/pricing evidence; do not silently assume based only on the store's country. |
| image | Primary product image URL | Select the product's principal image, not recommendations, unrelated variants, category tiles or decorative artwork. |
| ean_visible_on_page | Boolean | true only when an EAN/GTIN is visibly published on the captured retailer page; otherwise record false only after inspecting the relevant page evidence. |
| product_gtin_identity | Exact product/variant GTIN | Use an approved independent EAN reference corpus, manufacturer reference or authoritative registry. This is not evidence that the retailer page displays the GTIN. |

Every annotation must include source scope, source URL, a short evidence excerpt, a stable locator/selector or source-record locator, and the captured page SHA-256 when the evidence comes from the captured primary page.

## EAN and GTIN are two different questions

- ean_visible_on_page asks: “Could an extractor reasonably recover an EAN/GTIN from this retailer page?”
- product_gtin_identity asks: “Which GTIN belongs to this exact product/variant, based on an independent authority?”

A reference corpus match does not make EAN visible on the retailer page. Do not copy the reference GTIN into the page-visible label.

## Holdout and adjudication

- Holdout is permanently evaluation-only. Never use holdout values for model input, training, strategy selection or extractor tuning.
- The first two reviews are independently submitted without seeing each other's answers.
- Holdout does not accept model or deterministic annotations.
- If two reviewers disagree, an authorized adjudicator examines both evidence records, may submit a separate later-round human annotation, then finalizes the label.
- Only an adjudicator/admin can retrieve peer evidence, submit later-round adjudication evidence or finalize a field.
- A reviewer must never review their own annotation as the independent second reviewer or adjudicator.

## Content and access restrictions

- Recheck robots policy for all captures; do not bypass robots exclusions, authentication walls, CAPTCHAs or paywalls.
- Never send a page marked AI-input=no to any model.
- Never send a page marked AI-train=no into model training.
- AI-train=no, AI-input=no, use=reference and all holdout records remain evaluation-only.
- Retain only evidence required by the annotation contract; do not store full page bodies or HTML in the benchmark.

## Stop conditions

Stop and use indeterminate or escalate when:
- a redirect changes the product or variant;
- pack size, colour, model, volume or bundle count is ambiguous;
- the page is blocked, incomplete or no longer matches its capture fingerprint;
- authoritative sources disagree about GTIN identity;
- price type/currency cannot be established;
- the image appears to represent a sibling variant rather than the reviewed item;
- evidence would require violating robots or site access restrictions.

Do not try to rescue a benchmark label using the extractor's own answer. That would contaminate the ground truth and invalidate the evaluation.

## Freeze is not a manual shortcut

A manifest can be frozen only after all candidate pages have captured evidence and route/variant review, all nine fields have labels, each holdout field has two independent human reviews (plus adjudication when required), all restricted labels are evaluation-only, and GTIN/family/family-variant split leakage checks pass.
