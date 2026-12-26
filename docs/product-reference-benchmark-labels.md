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

Annotators must be blind to extractor outputs and strategy candidates during initial labelling. Every holdout page is independently annotated twice; a deterministic sample of train/validation pages receives a second annotation. Conflicts are adjudicated before labels are frozen.

Every page also receives product-family and variant review. Different GTINs can identify sibling variants, so GTIN-disjoint partitions alone do not prove family/variant disjointness. Ambiguous variant scope stays indeterminate and is excluded from scoring until resolved.

## Candidate frame status

The first deterministic candidate frame is recorded in Supabase project memory as `SCRAPERCREATOR-RM1-CANDIDATE-FRAME-V1`: 1,046 canonical pages across 70 domains and eight platform labels, split into 646 train / 200 validation / 200 holdout. Domain and GTIN overlap checks returned zero. This is a candidate sampling frame, not yet a labelled or frozen multi-field benchmark.
