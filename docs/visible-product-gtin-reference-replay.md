# Visible product-heading GTIN replay

## Purpose

The extraction audit found that some stores render a valid product GTIN as an unlabelled text node immediately before or after the current product `<h1>`. PR #48 introduced a bounded heading-adjacent detector; PR #49 expanded it to both sides of the heading and kept multiple variant codes ambiguous.

This document records the small reference replay that motivates and protects that detector.

## Sample

On 2026-12-23, ten public product pages across five domains were fetched as rendered HTML excerpts. Seven pages had one unique, unlabelled GTIN in the detector's heading neighborhood. All seven values matched the verified EAN corpus's expected code after canonical GTIN-14 comparison.

| Store | Product | Position relative to H1 | Expected GTIN |
|---|---|---:|---:|
| Farmalife | Dove Bond Intense Repair 400 ml | After | 7791293051017 |
| Farmalife | Skip Ciclo Corto 800 ml | After | 7791290796409 |
| Josimar | Milkaut Yogur Cremoso Natural 300 g | After | 7794820903612 |
| Josimar | Arcor Jugo en Polvo Ananá 15 g | Before | 7790580141516 |
| Josimar | Alicante Bicarbonato 50 g | Before | 7790150430392 |
| Josimar | Gallo Arroz Preparado Queso 240 g | Before | 7790070432261 |
| Josimar | Nescafé Gold Intenso 250 g | Before | 8445290114174 |

Two additional control pages exposed explicitly labelled identifiers: Toledo showed an EAN label and La Yapa showed an SKU label. They must continue through the previous labelled-field paths rather than the new unlabelled detector.

One Farmacia General Paz/Sedal page displayed three distinct EAN values near the product heading (7791293030777, 7791293043357 and 7791293045733). One value matched the reference corpus, but the page is ambiguous at product-variant level; the parser must leave it unresolved instead of selecting the first value.

## Automated regression

`tests/extraction-regression.spec.ts` replays compact product-region HTML excerpts for the seven positive cases through `extractData` and asserts both the exact GTIN and the `visible_product_gtin_near_heading` provenance. Existing tests cover:
- unique codes before and after H1;
- explicit EAN provenance;
- multiple nearby codes remaining ambiguous;
- short internal seller IDs and unrelated recommendation codes being rejected.

## Limits

This is a seven-positive, manually reviewed, bounded sample. The snippets are compact excerpts from rendered page content, not complete origin responses. A 7/7 match is not a general precision/recall guarantee, does not validate every e-commerce platform, and is not sufficient authorization to deploy or enable strategy selection.

GTIN checksum validity proves only structural validity, not that a code belongs to the product on the page. The reference corpus itself has some uncertain product-name labels, so future quality reports must separate trusted identity labels from uncertain rows.

Production remains on extractor v48 and discovery v29 until a separately approved canary and rollback plan are completed.


## Rollout safety: shadow capture is the default

The parser now exposes `selectVisibleHeadingGtin`, which is **false by default**. The extractor worker reads the optional Edge Function environment flag `EXTRACTOR_SELECT_VISIBLE_HEADING_GTIN`; only the exact string `true` enables selection.

With the flag unset (the production-safe default):
- the visible heading GTIN is still collected independently as `ean:visible_product_gtin_near_heading` in sampled `_strategy_trials`;
- the current legacy EAN winner is preserved;
- the method does not replace a script/embedded candidate and does not clear an ambiguous legacy value;
- the existing deterministic 25% evidence sampling and `selection_changed=false` marker remain unchanged.

The opt-in exists only for a separately reviewed canary. Enabling the flag globally would change extraction selection on all requests handled by that Edge Function, so it must not be enabled merely because unit tests or a small reference sample passed. Require broad labelled precision/recall, unseen-domain holdout and a rollback plan first.
