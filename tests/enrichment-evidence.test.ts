import { planGeminiEnrichmentFields } from "../supabase/functions/universal-product-extractor/extraction-core.ts";

function assertEqual(actual: unknown, expected: unknown, label: string): void {
  if (JSON.stringify(actual) !== JSON.stringify(expected)) {
    throw new Error(`${label}: expected ${JSON.stringify(expected)}, received ${JSON.stringify(actual)}`);
  }
}

Deno.test("EAN-only requests are skipped when the page excerpt has no valid GTIN literal", () => {
  assertEqual(
    planGeminiEnrichmentFields(
      { ean: "", name: "Product", brand: "Brand", category: "Tools", subcategory: "Drills" },
      "Product description without a barcode.",
    ),
    { missingFields: [], skippedFields: ["ean"] },
    "EAN-only request",
  );
});

Deno.test("EAN is skipped but other missing fields still go to Gemini", () => {
  assertEqual(
    planGeminiEnrichmentFields(
      { ean: "", name: "Product", brand: "", category: "Tools", subcategory: "" },
      "Product description without a barcode.",
    ),
    { missingFields: ["brand", "subcategory"], skippedFields: ["ean"] },
    "mixed missing fields",
  );
});

Deno.test("EAN remains eligible when a valid GTIN is literally present in the excerpt", () => {
  assertEqual(
    planGeminiEnrichmentFields(
      { ean: "", name: "Product", brand: "Brand", category: "Tools", subcategory: "Drills" },
      "EAN: 4006381333931",
    ),
    { missingFields: ["ean"], skippedFields: [] },
    "valid visible GTIN",
  );
});

Deno.test("invalid checksum and embedded longer numeric strings are not GTIN evidence", () => {
  assertEqual(
    planGeminiEnrichmentFields(
      { ean: "", name: "Product", brand: "Brand", category: "Tools", subcategory: "Drills" },
      "EAN: 4006381333932; unrelated 94006381333931",
    ),
    { missingFields: [], skippedFields: ["ean"] },
    "invalid or embedded GTIN",
  );
});

Deno.test("EAN and brand can both be requested when a valid GTIN candidate exists", () => {
  assertEqual(
    planGeminiEnrichmentFields(
      { ean: "", name: "Product", brand: "", category: "Tools", subcategory: "Drills" },
      "Brand page text. Barcode 4006381333931.",
    ),
    { missingFields: ["ean", "brand"], skippedFields: [] },
    "EAN plus brand",
  );
});
Deno.test("EAN-8 remains eligible when a valid GTIN-8 literal is visible", () => {
  assertEqual(
    planGeminiEnrichmentFields(
      { ean: "", name: "Product", brand: "Brand", category: "Tools", subcategory: "Drills" },
      "Barcode: 96385074",
    ),
    { missingFields: ["ean"], skippedFields: [] },
    "valid GTIN-8",
  );
});
