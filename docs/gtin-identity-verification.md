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

A GTIN, product name or brand change automatically revokes previous product-to-GTIN proof. It must be independently checked again.

## Legacy data

The migration does not delete or rewrite historical product rows or old `global_product_id` values. It adds the new proof flag with a default of false. Existing checksum-only links are:
- masked from `product_extractions_enriched.global_product_id`;
- excluded from `global_product_offers`;
- excluded from cross-store attribute consensus;
- listed in `product_extraction_gtin_identity_review` for later revalidation.

Consequently, trusted global offer counts can fall after rollout until old records are independently revalidated. This is intentional fail-closed behavior, not data deletion.

## Revalidation

Use `public.verify_product_gtin_identity(url, source, evidence)` only after the independent reference or human review has actually been completed. Never generate proof fields merely because a checksum passes or because a row has previously been marked `ean_verified`.

The migration is designed to be additive and reversible at the view/function level. It does not perform a bulk identity backfill.
