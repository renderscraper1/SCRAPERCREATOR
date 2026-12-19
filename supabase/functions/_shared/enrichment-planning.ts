export type ProductFieldKey = "ean" | "name" | "brand" | "category" | "subcategory";
export type ProductFieldSet = Record<ProductFieldKey, string>;

const REQUIRED_FIELDS: ProductFieldKey[] = ["ean", "name", "brand", "category", "subcategory"];
const TRUSTED_BRAND_SOURCES = new Set([
  "gtin_multi_store_inference",
  "gtin_name_corroborated_inference",
]);

function cleanField(value: unknown): string {
  return typeof value === "string" || typeof value === "number" ? String(value).trim() : "";
}

/**
 * Peer resolutions can prevent redundant AI requests, but are never copied
 * into the raw source-store fields.
 */
export function buildEvidenceAwareEnrichmentContext(record: Record<string, unknown>): {
  rawFields: ProductFieldSet;
  fieldsForAi: ProductFieldSet;
  peerResolvedFields: ProductFieldKey[];
} {
  const rawFields: ProductFieldSet = {
    ean: cleanField(record.ean),
    name: cleanField(record.name),
    brand: cleanField(record.brand),
    category: cleanField(record.category),
    subcategory: cleanField(record.subcategory),
  };
  const fieldsForAi: ProductFieldSet = { ...rawFields };
  const peerResolvedFields: ProductFieldKey[] = [];

  const brandSource = cleanField(record.effective_brand_source);
  const effectiveBrand = cleanField(record.effective_brand);
  if (!rawFields.brand && effectiveBrand && TRUSTED_BRAND_SOURCES.has(brandSource)) {
    fieldsForAi.brand = effectiveBrand;
    peerResolvedFields.push("brand");
  }

  const categorySource = cleanField(record.effective_category_source);
  const effectiveCategory = cleanField(record.effective_category);
  if (!rawFields.category && effectiveCategory && categorySource === "gtin_multi_store_consensus") {
    fieldsForAi.category = effectiveCategory;
    peerResolvedFields.push("category");
  }

  return { rawFields, fieldsForAi, peerResolvedFields };
}

/** Conservative prompt-length estimate with a safety margin and a bounded reservation. */
export function estimateGeminiInputTokenReservation(prompt: string): number {
  const inputLength = typeof prompt === "string" ? prompt.length : 0;
  return Math.min(4_000, Math.max(512, Math.ceil((inputLength + 384) / 2.4)));
}

export function missingProductFields(fields: ProductFieldSet): ProductFieldKey[] {
  return REQUIRED_FIELDS.filter((key) => !fields[key]);
}
