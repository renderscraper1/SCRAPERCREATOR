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

## Product-family and variant review

Family/variant review is a separate page-level decision. It is not a field annotation, and it must not be inferred from extractor output.

### Identity model

Keep these concepts separate:

- **Exact product/variant identity:** the specific sellable item identified by an authoritative product identifier. A GTIN usually identifies this exact item or pack, not its broader family.
- **Product family:** a manufacturer-defined model, series or product line whose members share an explicitly documented identity.
- **Variant:** a distinct, explicitly identified member of that family, differing on a controlled dimension such as shade/color, size/capacity, flavor, edition, model, or pack configuration.

A repeated GTIN across retailers is evidence that the same exact GTIN identity is represented across those retailers. It does not establish a sibling-family relationship. Different GTINs may be sibling variants, but the GTIN difference alone does not prove that relationship.

### Minimum evidence to confirm a family

A family assignment requires evidence that independently identifies the common family, not just resemblance. Acceptable evidence includes:

1. A manufacturer catalogue, technical sheet or official brand source that groups the exact models/SKUs under one family or series identifier.
2. An authoritative product registry or manufacturer dataset that provides a common model/family identifier and distinguishes the relevant variants.
3. A retailer's primary product page that explicitly exposes a variant selector or structured variant group, with the same product/model identity and named selectable values. The selector must link the exact items; generic recommendations are not a variant selector.

Record the authoritative source, URL, family/model identifier, observed variant dimension and exact value for every member. Where the source is not the primary retailer page, retain its scope and the evidence locator as well.

### Evidence that is not sufficient on its own

Do not confirm a family or variant based only on:

- Same brand, category, seller, platform, price range or image.
- Similar or overlapping product titles, descriptions or URL patterns.
- Shared EAN corpus frequency or a GTIN appearing on multiple stores.
- Different GTINs without an authoritative family link.
- A related-products/recommendations carousel.
- An extractor's proposed family, model, confidence score or inferred attributes.
- A pack size or unit count that looks related to another item. A multi-pack can be a separate sellable product with its own GTIN.

A package/count difference is a variant dimension only when the authoritative family evidence explicitly treats the compared sellable items as members of the same family. A retailer note that a pack can be split and sold individually is a review signal, not proof that the pack and each single unit share a family key.

### Page-level review states

The benchmark page schema currently constrains `variant_review_status` to `not_reviewed`, `confirmed`, `same_family_variant`, `ambiguous`, and `not_applicable`. Apply them conservatively:

- `not_reviewed`: no independent family/variant assessment has been completed.
- `confirmed`: the family identity and the page's product/variant scope have been established from acceptable evidence. A stable `product_family_key` is required; set `variant_key` only when an explicit variant identity is established.
- `same_family_variant`: the page is proven to be a distinct sibling variant of another exact product/GTIN in the same evidenced family. A stable family key and a variant key derived from explicit attributes are required.
- `ambiguous`: family or variant scope is plausible but cannot be resolved, sources conflict, or the exact sellable unit cannot be determined. Do not assign family/variant keys and exclude the affected item from family-sensitive scoring until adjudicated.
- `not_applicable`: independent evidence establishes that the record has no meaningful variant/family dimension for the benchmark's purpose. Do not use this as a default for missing evidence.

The database check requires `product_family_key` when the status is `confirmed` or `same_family_variant`. Do not satisfy that check by inventing a key from the retailer title or by using the GTIN as a family key. If a stable family identifier cannot be supported, leave the page `not_reviewed` or `ambiguous`.

### Key construction

- `product_family_key` must be stable across retailers and derived from a namespaced, authoritative family/model identifier. Preserve the source namespace and mapping version. It must not be a retailer-specific identifier, a URL, a fuzzy title slug, or a GTIN.
- `variant_key` must encode only explicit, normalized variant dimensions and values (for example `shade=vida;volume=14ml` or `pack_count=3;unit_volume=90g`), tied to the authoritative family. Do not add dimensions that were not observed.
- The exact GTIN remains on the page as `reference_gtin` and identifies the exact product/variant. Never replace it with the family or variant key.

### Blind review and leakage prevention

Review family/variant evidence without access to extractor outputs or strategy candidates. Record evidence and reviewer identity separately from field labels. Holdout family reviews must be independently checked and disagreements adjudicated before labels are frozen.

Before finalizing a split, all pages that share a confirmed family or exact variant must be assigned consistently so no family/variant relationship crosses train, validation or holdout. GTIN-disjoint splits alone do not prove family-disjoint splits. If family review reveals cross-split leakage, rebuild the candidate manifest and selection hash before training or scoring; do not silently move pages after evaluation has begun.

### Confirmed example: Vogue Efecto Gel color shades

The following holdout pair has independent family evidence and exact retailer-to-GTIN mapping:

- Official Vogue product page for [Eterna](https://www.cosmeticosvogue.com.co/esmalte-de-unas/esmaltes-unas-efecto-gel-larga-duracion-eterna) identifies it as an Efecto Gel shade.
- Official Vogue product page for [Vida](https://www.cosmeticosvogue.com.co/esmalte-de-unas/esmaltes-unas-efecto-gel-larga-duracion-vida) identifies it as an Efecto Gel shade under the same product system.
- Farmacorp's primary product pages map GTIN `7509552845099` to Eterna 14 ml and GTIN `7509552848205` to Vida 14 ml.
- Both benchmark records are in the holdout partition. The candidate manifest contains no matching Efecto Gel family page in train or validation, so this reviewed pair does not create cross-split family leakage.

The persisted namespaced family key is `cosmeticosvogue:efecto-gel-color`; variant keys are `shade=eterna;volume_ml=14` and `shade=vida;volume_ml=14`. The family scope is the colored Step 1 product, not the separate Brillo Diamante Step 2 item. The GTINs remain the exact sellable-product identities.

### Remaining candidate signals (not labels)

Other route-only observations still require additional evidence:

- A DIPA page for a Colgate three-pack says that each toothpaste can be sold individually. This signals a possible pack-versus-unit relationship, but does not establish the family key or the GTIN mapping between the pack and each unit.
- A Mishka page names a product line (Kamari) and gives capacity/material attributes. A line name alone does not identify other pages as siblings.

These remain review leads only. Do not populate `product_family_key`, `variant_key` or a confirmed review status from them without the required evidence.

## Annotation quality

Annotators must be blind to extractor outputs and strategy candidates during initial labelling. Every holdout page is independently annotated twice; a deterministic sample of train/validation pages receives a second annotation. Conflicts are adjudicated before labels are frozen.

Every page also receives product-family and variant review. Different GTINs can identify sibling variants, so GTIN-disjoint partitions alone do not prove family/variant disjointness. Ambiguous variant scope stays indeterminate and is excluded from scoring until resolved.

## Candidate frame status

The first deterministic candidate frame is recorded in Supabase project memory as `SCRAPERCREATOR-RM1-CANDIDATE-FRAME-V1`: 1,046 canonical pages across 70 domains and eight platform labels, split into 646 train / 200 validation / 200 holdout. Domain and GTIN overlap checks returned zero. This is a candidate sampling frame, not yet a labelled or frozen multi-field benchmark.
