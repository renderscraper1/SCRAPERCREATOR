# Independent multi-field product reference labels

## Purpose

SCRAPERCREATOR needs a frozen benchmark that can tell whether extraction is correct on stores the engine has not seen. The extractor's own output, method confidence, cross-store frequency and parser corroboration are not ground truth.

The private reference schema stores four separate layers:

1. A versioned manifest with the source SHA, deterministic selection hash and train/validation/holdout split definition.
2. One canonical product page per manifest/domain/GTIN pair, including the page capture fingerprint and reviewed product-family/variant scope.
3. Blind individual annotations, one row per page/field/annotator/round.
4. A single final adjudicated label per page/field.

The tables are private, RLS-enabled and granted only to `service_role`. They do not expose URLs, labels or page content to `anon` or `authenticated`. A page may be marked captured only after an explicit `robots.txt` allow result; unknown or disallowed access is not accepted as a successful capture.

## Field availability states

Every field must have exactly one explicit state:

- `present`: the value is supported by the recorded evidence.
- `absent_not_published`: a reviewer inspected the relevant page and confirmed that the field is not published there.
- `not_applicable`: the field does not semantically apply to that product/page.
- `indeterminate`: the page is blocked, ambiguous, contradictory, or the correct product/variant cannot be established.

A parser failing to find a field is not evidence that the page does not publish it.

## EAN identity versus visible EAN

Two independent labels are mandatory:

- `product_gtin_identity`: the GTIN associated with the exact product/variant by the independent EAN corpus or another authoritative source.
- `ean_visible_on_page`: whether the retailer page visibly publishes an EAN/GTIN that an extractor could reasonably recover.

A reference GTIN is not proof that the retailer page displays it. Recall must use only pages where `ean_visible_on_page = present`; the identity label is used to validate the value and product/variant mapping.

## Field evidence policy

- Name and brand: annotate the product's own page. Do not infer brand from the name alone.
- Category and subcategory: preserve the raw breadcrumb/category evidence separately from any canonical taxonomy mapping.
- Price and currency: record the observed amount, currency, price type and capture time. Do not mix regular price, sale price, quote-required or out-of-stock states.
- Image: identify the primary product image, not recommendations or category artwork.
- GTIN: retain product identity and page visibility as separate fields.

For each label, preserve source scope, source URL when applicable, evidence excerpt, evidence locator/selector and the page SHA-256. Full HTML is not retained by this schema; storage/IO must be measured before retaining larger captures.

## Annotation quality

Annotators must be blind to extractor outputs and strategy candidates during initial labelling. Every holdout page-field is independently annotated by two distinct human reviewers; model outputs do not count as a second reviewer. A deterministic sample of train/validation pages receives a second annotation. Conflicts are adjudicated by a separate human reviewer before labels are frozen.

Every page also receives product-family and variant review. Different GTINs can identify sibling variants, so GTIN-disjoint partitions alone do not prove family/variant disjointness. Ambiguous variant scope stays indeterminate and is excluded from scoring until resolved.

## Candidate frame status

The current deterministic candidate frame is `SCRAPERCREATOR-RM1-CANDIDATE-FRAME-V2`: 1,023 canonical pages across 70 root domains and 75 exact origins, split into 646 train / 185 validation / 192 holdout. The frame contains approximately 874 distinct reference GTINs. Domain and GTIN split-overlap checks returned zero at candidate-frame construction. This remains a candidate sampling frame until page captures, family/variant review, independent field annotations, adjudication and freeze checks are complete.

The first controlled production capture was a single holdout canary. It is a transport/connectivity proof only: it does not constitute a labelled example, does not update the extractor and does not increase project maturity.


## Enforced annotation workflow

Annotation and adjudication are handled by three service-role-only RPCs introduced by \`20261227043000_product_reference_annotation_workflow.sql\`:

- \`record_product_reference_field_annotation(...)\` writes one individual observation. It accepts field values and their source/evidence, never an extractor result or strategy output. The page must already be captured, robots-allowed, confirmed as a product detail page, and have a completed family/variant review. Product-page evidence must point to the captured final/reference URL and match its SHA-256.
- \`finalize_product_reference_field_label(...)\` creates the single canonical page/field label from the annotations for one round. Holdout pages reject model and deterministic annotations entirely. Every holdout field requires two distinct human annotators. If their values disagree, a separate human adjudicator must create a later-round annotation before a final label can be selected.
- \`freeze_product_reference_benchmark_manifest(...)\` freezes only a complete manifest: expected page/domain counts match; all pages are captured and reviewed; all nine fields have labels; holdout fields have two distinct reviewers; restricted and holdout labels are evaluation-only; and there is no cross-split GTIN, family or family/variant leakage.

### Blind review and content restrictions

Initial reviewers must not be shown extractor outputs, strategy candidates or confidence scores. This prevents the system's own prediction from becoming its reference answer.

\`AI-input=no\` forbids sending the retailer's page content to a model annotator. Human review can still be used where otherwise permitted, but the resulting annotation and label are marked \`evaluation_only\`. \`AI-train=no\` also marks the record evaluation-only. Every holdout annotation and final label is always evaluation-only, independently of the site's other content signals. These restrictions are enforced when annotations are recorded and are checked again before a manifest can be frozen.

The nine fields remain independently labelled. In particular, \`ean_visible_on_page\` is a page-level boolean based on the captured retailer page, while \`product_gtin_identity\` is an independently sourced identity string. A known GTIN does not prove that the retailer page visibly publishes it.

Each annotation stores its scope, source URL, evidence excerpt, locator and evidence page hash where applicable. The availability states remain explicit: \`present\`, \`absent_not_published\`, \`not_applicable\` and \`indeterminate\`. Parser failure alone must never be labelled as \`absent_not_published\`.
