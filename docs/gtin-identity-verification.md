# Product-to-GTIN identity verification

## Two different facts

- `ean_verified` means only that the 12/13/14-digit GTIN has a valid check digit.
- `ean_identity_verified` means independent evidence has established that this GTIN belongs to this specific product.

A check digit detects many transcription errors. It does not establish product identity. A checksum-valid code must never be used by itself to merge listings across stores.

## Trust boundary

Only `ean_identity_verified = true` permits the product extraction to link into `global_products` and participate in trusted cross-store offers and attribute consensus.

The accepted proof sources are:
- `independent_reference_match`: an HTTP(S) reference URL, a reference GTIN that canonicalizes to the same GTIN-14, and an exact normalized match between the independently labelled reference product name and the extracted product name.
- `human_review`: a non-empty review ID and explicit review reason.

The verification RPC is executable only by `service_role`. Its evidence is stored as compact JSON metadata; raw HTML and secrets must not be stored there.

A GTIN, product name or brand change automatically revokes previous product-to-GTIN proof. It must be independently checked again. Before the current link is cleared, the previous global product ID and the prior EAN/name/brand/proof metadata are appended to `product_global_identity_history`. That history row is audit evidence only; it is not a current offer or a trusted identity.

## Staged legacy-data rollout

The first-stage migration leaves the canonical `product_extractions_enriched` and `global_product_offers` compatibility contracts untouched. It does not delete, overwrite or hide historical `global_product_id` links.

A parallel labelled sidecar exposes the proof status explicitly:

- `product_extractions_enriched_legacy` retains the original enriched columns and adds `product_identity_status`, `ean_identity_verified` and proof metadata. Checksum-only old links are labelled `legacy_gtin_checksum_only`.
- `global_product_offers_legacy` keeps the existing offers and appends `product_identity_verified` and `product_identity_status`.
- `product_extraction_gtin_identity_review` lists rows that require revalidation.

Separate proof-filtered views are created for new consumers:

- `global_product_attribute_consensus_trusted`
- `product_extractions_enriched_trusted`
- `global_product_offers_trusted`

Only `ean_identity_verified = true` rows contribute to trusted consensus or appear in trusted offers. A checksum-only legacy row remains available for audit and compatibility, but it cannot influence trusted cross-store inference. An unchanged enrichment update preserves its existing compatibility link and offer, while the sidecar continues to label it as unverified. When EAN/name/brand changes or proof is explicitly revoked, the old link is archived and removed from the current row so it cannot be mistaken for the current product identity.

This is deliberately a two-stage rollout. A later cutover may switch canonical consumers to the trusted views only after identity-proof coverage, catalog parity and application compatibility have been measured. The migration does not bulk-mark historical records as verified.

## Revalidation

Use `public.verify_product_gtin_identity(url, source, evidence)` only after the independent reference or human review has actually been completed. Never generate proof fields merely because a checksum passes or because a row has previously been marked `ean_verified`.

The migration is designed to be additive and reversible at the view/function level. It does not perform a bulk identity backfill. Stage one exposes proof-filtered views without removing the legacy compatibility surface.
