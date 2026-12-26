import { readFile } from "node:fs/promises";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { expect, test } from "@playwright/test";
import { buildEanCandidateConsensusShadow, buildProfileStrategyGuidanceShadow, deriveUrlFallbackData, extractData, isSingleLevelCatalogCategoryContext, isStrategyShadowSample, isUsableProductBrand, isUsableProductCategory, normalizeSiteProfileGuidancePayload, parsePriceValue, splitCategory, validGtin, validIsbn, validateUrl } from "../supabase/functions/universal-product-extractor/extraction-core.ts";
import { isRobotsPathAllowed, parseRobotsText } from "../supabase/functions/_shared/robots-policy.ts";
import { getBrandFacetKeys, isProductDetailUrl } from "../supabase/functions/_shared/catalog-classification.ts";
import { normalizeFunctionPath } from "../supabase/functions/_shared/cluster-routing.ts";
import { emptyResponseErrorCode, fetchBodyReadErrorCode, isEmptyResponseErrorCode, readLimitedResponseBody } from "../supabase/functions/_shared/fetch-diagnostics.ts";
import { buildEvidenceAwareEnrichmentContext, estimateGeminiInputTokenReservation, missingProductFields } from "../supabase/functions/_shared/enrichment-planning.ts";
import { shouldWriteExtractionRun } from "../supabase/functions/_shared/extraction-run-policy.ts";
const fixtureDir = path.join(path.dirname(fileURLToPath(import.meta.url)), "fixtures");

test("normalizes Supabase Edge Function gateway prefixes before coordinator route matching", () => {
  expect(normalizeFunctionPath(
    "/functions/v1/scraper-cluster-coordinator/v1/heartbeat",
    "scraper-cluster-coordinator",
  )).toBe("/v1/heartbeat");
  expect(normalizeFunctionPath(
    "/scraper-cluster-coordinator/v1/heartbeat",
    "scraper-cluster-coordinator",
  )).toBe("/v1/heartbeat");
  expect(normalizeFunctionPath(
    "/v1/heartbeat",
    "scraper-cluster-coordinator",
  )).toBe("/v1/heartbeat");
  expect(normalizeFunctionPath(
    "/functions/v1/scraper-cluster-coordinator",
    "scraper-cluster-coordinator",
  )).toBe("/");
});

async function loadFixture(page: any, name: string): Promise<string> {
  const html = await readFile(path.join(fixtureDir,name),"utf8");
  await page.setContent(html,{waitUntil:"domcontentloaded"});
  return page.content();
}
test("identifies brand-filtered catalog facets without rejecting pagination or product query parameters", () => {
  expect(getBrandFacetKeys(new URL("https://bazartotal.com.ar/catalogo?marca=nadir")))
    .toEqual(["marca"]);
  expect(getBrandFacetKeys(new URL("https://shop.example/catalog?brand=acer&sort=price")))
    .toEqual(["brand"]);
  expect(getBrandFacetKeys(new URL("https://shop.example/search?manufacturer_id=42")))
    .toEqual(["manufacturer_id"]);
  expect(getBrandFacetKeys(new URL("https://shop.example/catalog?fq=B%3ATramontina&map=brand")))
    .toEqual(["fq", "map"]);
  expect(getBrandFacetKeys(new URL("https://shop.example/catalog?map=category&fq=C%2F12")))
    .toEqual([]);
  expect(getBrandFacetKeys(new URL("https://shop.example/catalog?page=2&sort=price")))
    .toEqual([]);
  expect(getBrandFacetKeys(new URL("https://shop.example/product/dove?sku=123")))
    .toEqual([]);
});

test("distinguishes product detail routes from Spanish plural catalog routes", () => {
  expect(isProductDetailUrl(new URL("https://masivos.com/productos/bazar"))).toBe(false);
  expect(isProductDetailUrl(new URL("https://masivos.com/productos/bazar/descuento-salon"))).toBe(false);
  expect(isProductDetailUrl(new URL("https://shop.example/producto/queso-adler"))).toBe(true);
  expect(isProductDetailUrl(new URL("https://shop.example/products/coffee-beans"))).toBe(true);
  expect(isProductDetailUrl(new URL("https://shop.example/camera-12345.html"))).toBe(true);
  expect(isProductDetailUrl(new URL("https://shop.example/product?sku=ABC-123"))).toBe(true);
});

test("splits common category hierarchy separators into the final two levels", () => {
  expect(splitCategory("Higiene | Jabones y ducha"))
    .toEqual({ category: "Higiene", subcategory: "Jabones y ducha" });
  expect(splitCategory("Cuidado Personal » Jabones"))
    .toEqual({ category: "Cuidado Personal", subcategory: "Jabones" });
  expect(splitCategory("Hogar › Cocina › Almacenamiento"))
    .toEqual({ category: "Cocina", subcategory: "Almacenamiento" });
  expect(splitCategory("Electrónica"))
    .toEqual({ category: "Electrónica", subcategory: "" });
});


test("rejects promotional, seasonal and navigation labels as product categories", () => {
  for (const value of ["Nuevo", "Collections", "All", "Ofertas de Navidad", "Black Friday", "Home"]) {
    expect(isUsableProductCategory(value), value).toBe(false);
  }
  expect(isUsableProductCategory("Almacén")).toBe(true);
  expect(isUsableProductCategory("Cuidado personal")).toBe(true);
  expect(isUsableProductCategory("Decoración navideña")).toBe(false);
});

test("samples profile guidance on exactly the deterministic strategy-shadow URL cohort", () => {
  const urls = [
    "https://fixture.example/products/a",
    "https://fixture.example/products/b",
    "https://fixture.example/products/c",
    "https://fixture.example/products/d",
  ];
  const sampled = urls.map(isStrategyShadowSample);
  expect(sampled).toEqual(urls.map(isStrategyShadowSample));
  expect(sampled.every((value) => typeof value === "boolean")).toBe(true);
  expect(sampled.some(Boolean)).toBe(true);
  expect(sampled.some((value) => !value)).toBe(true);
  const sampleUrl = new URL(urls[3]);
  const extraction = extractData("<html><body><h1>Sample product</h1></body></html>", sampleUrl);
  expect(extraction.evidence._strategy_shadow.sampled).toBe(isStrategyShadowSample(sampleUrl.toString()));
});

test("classifies a multi-family EAN candidate separately from uncorroborated alternatives without selecting it", () => {
  const evidence = {
    _strategy_trials: {
      trials: [
        {
          field: "ean", strategy_id: "ean:json_ld_or_embedded_product",
          strategy_kind: "structured_product_data", selected: false,
          candidate_values: [{ value: "7791130683531", valid: true, selected: false, corroborated: true }],
        },
        {
          field: "ean", strategy_id: "ean:script_variable",
          strategy_kind: "embedded_script", selected: false,
          candidate_values: [{ value: "7791130683531", valid: true, selected: false, corroborated: true }],
        },
        {
          field: "ean", strategy_id: "ean:html_attribute_identifier",
          strategy_kind: "metadata", selected: false,
          candidate_values: [{ value: "7791130683531", valid: true, selected: false, corroborated: true }],
        },
        {
          field: "ean", strategy_id: "ean:visible_labelled_barcode",
          strategy_kind: "visible_dom", selected: false,
          candidate_values: [{ value: "7791130683531", valid: true, selected: false, corroborated: true }],
        },
        {
          field: "ean", strategy_id: "ean:visible_labelled_gtin_field",
          strategy_kind: "visible_dom", selected: false,
          candidate_values: [
            { value: "7798057869413", valid: true, selected: false, corroborated: false },
            { value: "7798057869420", valid: true, selected: false, corroborated: false },
            { value: "7798057869437", valid: true, selected: false, corroborated: false },
          ],
        },
      ],
    },
  };
  const original = structuredClone(evidence);
  const summary = buildEanCandidateConsensusShadow(evidence);
  expect(evidence).toEqual(original);
  expect(summary).toMatchObject({
    classification: "multi_family_consensus_with_single_family_alternatives",
    valid_candidate_count: 4,
    high_support_candidate_count: 1,
    multi_family_candidate_count: 1,
    single_family_alternative_count: 3,
    dominant_candidate_method_count: 4,
    dominant_candidate_family_count: 4,
    dominant_candidate_families: [
      "embedded_script", "metadata", "structured_product_data", "visible_dom",
    ],
    dominant_candidate_selected_by_legacy_extractor: false,
    dominant_candidate_corroborated_by_trial_methods: true,
    dominant_candidate_requires_independent_reference_validation: true,
    has_multiple_multi_family_candidates: false,
    selection_changed: false,
    precedence_changed: false,
    promotion_allowed: false,
    raw_candidate_values_in_summary: false,
  });
  expect(JSON.stringify(summary)).not.toContain("7791130683531");
  expect(JSON.stringify(summary)).not.toContain("7798057869413");
});

test("does not nominate an EAN when multiple values have multi-family support", () => {
  const summary = buildEanCandidateConsensusShadow({
    _strategy_trials: {
      trials: [
        { field: "ean", strategy_id: "ean:json_ld", strategy_kind: "structured_product_data", candidate_values: [{ value: "7791130683531", valid: true }] },
        { field: "ean", strategy_id: "ean:script", strategy_kind: "embedded_script", candidate_values: [{ value: "7791130683531", valid: true }] },
        { field: "ean", strategy_id: "ean:meta", strategy_kind: "metadata", candidate_values: [{ value: "7798057869413", valid: true }] },
        { field: "ean", strategy_id: "ean:visible", strategy_kind: "visible_dom", candidate_values: [{ value: "7798057869413", valid: true }] },
      ],
    },
  });
  expect(summary).toMatchObject({
    classification: "multiple_multi_family_candidates",
    high_support_candidate_count: 0,
    multi_family_candidate_count: 2,
    has_multiple_multi_family_candidates: true,
    promotion_allowed: false,
    selection_changed: false,
  });
});

test("marks EAN candidates with only one strategy family as insufficient consensus", () => {
  const summary = buildEanCandidateConsensusShadow({
    _strategy_trials: {
      trials: [
        { field: "ean", strategy_id: "ean:visible_labelled_gtin_field", strategy_kind: "visible_dom",
          candidate_values: [{ value: "7791130683531", valid: true }] },
      ],
    },
  });
  expect(summary).toMatchObject({
    classification: "single_family_only",
    valid_candidate_count: 1,
    high_support_candidate_count: 0,
    promotion_allowed: false,
  });
});

test("normalizes single-result profile-guidance RPC payload shapes without choosing arbitrary rows", () => {
  const profile = {
    domain: "example.com",
    platform: "Shopify",
    field_recommendations: {
      ean: { preferred_method: "json_ld_or_embedded_product" },
    },
  };
  expect(normalizeSiteProfileGuidancePayload(profile)).toEqual(profile);
  expect(normalizeSiteProfileGuidancePayload([profile])).toEqual(profile);
  expect(normalizeSiteProfileGuidancePayload({
    get_site_profile_extraction_guidance: profile,
  })).toEqual(profile);
  expect(normalizeSiteProfileGuidancePayload(JSON.stringify(profile))).toEqual(profile);
  expect(normalizeSiteProfileGuidancePayload([profile, profile])).toBeNull();
  expect(normalizeSiteProfileGuidancePayload([{ unexpected: true }])).toBeNull();
  expect(normalizeSiteProfileGuidancePayload("not-json")).toBeNull();
});

test("keeps sampled guidance metadata visible even when no strategy trial array is available", () => {
  const guidance = buildProfileStrategyGuidanceShadow({
    ean: {
      preferred_method: "json_ld_or_embedded_product",
      observations: 24,
      non_ai_observations: 24,
      avg_non_ai_confidence: 0.98,
      verified_ean_observations: 24,
    },
  }, {
    _strategy_shadow: { sampled: true, mode: "shadow" },
  });
  expect(guidance).toMatchObject({
    sampled: true,
    field_count: 1,
    selection_changed: false,
    promotion_allowed: false,
  });
  expect(guidance.fields.ean.trial_status).toBe("no_current_trials");
});

test("records store-guided method comparisons as shadow metadata without changing extraction evidence", () => {
  const evidence = {
    ean: { method: "script_variable", confidence: 0.90 },
    brand: { method: "json_ld_or_embedded_product", confidence: 0.98 },
    _strategy_shadow: { version: 1, mode: "shadow", sampled: true, selection_changed: false },
    _strategy_trials: {
      version: 1,
      mode: "shadow",
      selection_changed: false,
      trials: [
        {
          field: "ean",
          strategy_id: "ean:product_url_gtin",
          attempted: true,
          candidate_found: true,
          candidate_count: 1,
          valid_candidate_count: 1,
          selected: false,
          candidate_values: [
            { value: "7791234567890", valid: true, selected: false, corroborated: true },
          ],
        },
        {
          field: "brand",
          strategy_id: "brand:json_ld_or_embedded_product",
          attempted: true,
          candidate_found: true,
          candidate_count: 1,
          valid_candidate_count: 1,
          selected: true,
          candidate_values: [
            { value: "ACME", valid: true, selected: true, corroborated: true },
          ],
        },
      ],
    },
  };
  const original = structuredClone(evidence);
  const guidance = buildProfileStrategyGuidanceShadow({
    ean: {
      preferred_method: "product_url_gtin",
      observations: 41,
      non_ai_observations: 34,
      avg_non_ai_confidence: 0.91,
      verified_ean_observations: 41,
    },
    brand: {
      preferred_method: "json_ld_or_embedded_product",
      observations: 30,
      non_ai_observations: 28,
      avg_non_ai_confidence: 0.98,
    },
  }, evidence);

  expect(evidence).toEqual(original);
  expect(guidance).toMatchObject({
    version: 1,
    mode: "shadow",
    sampled: true,
    selection_changed: false,
    precedence_changed: false,
    promotion_allowed: false,
    field_count: 2,
  });
  expect(guidance.fields.ean).toMatchObject({
    historical_method: "product_url_gtin",
    historical_support: "repeated_non_ai_observation",
    current_method: "script_variable",
    current_matches_historical_method: false,
    trial_status: "evaluated",
    candidate_found: true,
    valid_candidate_count: 1,
    corroborated_candidate_count: 1,
    selected_by_legacy_extractor: false,
    evidence_scope: "checksum_validity_only_not_product_identity",
    promotion_allowed: false,
  });
  expect(guidance.fields.brand).toMatchObject({
    historical_method: "json_ld_or_embedded_product",
    current_matches_historical_method: true,
    trial_status: "evaluated",
    evidence_scope: "historical_confidence_not_independent_accuracy",
    promotion_allowed: false,
  });
  expect(JSON.stringify(guidance)).not.toContain("7791234567890");
});

test("does not mistake an unsampled page or an unrecognized method for a strategy result", () => {
  const guidance = buildProfileStrategyGuidanceShadow({
    ean: {
      preferred_method: "script_variable",
      observations: 10,
      non_ai_observations: 9,
      avg_non_ai_confidence: 0.90,
      verified_ean_observations: 9,
    },
    unknown: {
      preferred_method: "drop_table",
      observations: 100,
      non_ai_observations: 100,
      avg_non_ai_confidence: 1,
    },
  }, {
    _strategy_shadow: { sampled: false, selection_changed: false },
  });

  expect(guidance.field_count).toBe(1);
  expect(guidance.fields.ean).toMatchObject({
    historical_method: "script_variable",
    historical_support: "limited_non_ai_observation",
    trial_status: "not_sampled",
    promotion_allowed: false,
  });
  expect(guidance.fields.unknown).toBeUndefined();
  expect(guidance.selection_changed).toBe(false);
});

test("keeps profile-guidance RPC restricted to the extraction service role", async () => {
  const migration = await readFile(path.join(path.dirname(fileURLToPath(import.meta.url)),
    "../supabase/migrations/20261226015600_get_site_profile_extraction_guidance.sql"), "utf8");
  const template = await readFile(path.join(path.dirname(fileURLToPath(import.meta.url)),
    "../supabase/migration-templates/get_site_profile_extraction_guidance.sql"), "utf8");
  const indexSource = await readFile(path.join(path.dirname(fileURLToPath(import.meta.url)),
    "../supabase/functions/universal-product-extractor/index.ts"), "utf8");
  expect(migration).toBe(template);
  expect(migration).toContain("SECURITY DEFINER");
  expect(migration).toContain("private.site_field_strategy_recommendations");
  expect(migration).toContain("p_include_guidance boolean");
  expect(migration).toContain("WHEN COALESCE(p_include_guidance, false) THEN");
  expect(migration).toContain("REVOKE ALL ON FUNCTION public.get_site_profile_extraction_guidance(text, boolean)");
  expect(migration).toContain("FROM PUBLIC, anon, authenticated");
  expect(migration).toContain("GRANT EXECUTE ON FUNCTION public.get_site_profile_extraction_guidance(text, boolean)");
  expect(migration).toContain("TO service_role");
  expect(indexSource).toContain('dbFetch("rpc/get_site_profile_extraction_guidance"');
  expect(indexSource).toContain("p_include_guidance: includeStrategyGuidance");
  expect(indexSource).toContain("normalizeSiteProfileGuidancePayload(payload)");
  expect(indexSource).toContain("rpc_payload_shape: profileLoad.payloadShape");
  expect(indexSource).toContain("legacyFallback: legacyProfile !== null");
  expect(indexSource).toContain("isStrategyShadowSample(finalUrl.toString())");
  expect(indexSource).toContain("evidence._strategy_profile_guidance = {");
  expect(indexSource).toContain("evidence._ean_candidate_consensus_shadow = buildEanCandidateConsensusShadow(evidence)");
});

test("treats a verified one-level catalogue category as having no required subcategory", () => {
  const context = {
    category_id: "8e0f99b2-aa5d-4de7-bbc6-b5b53b5478db",
    category_url: "https://funfactorystores.com/collections/walkers",
    breadcrumb_path: ["Walkers"],
    breadcrumb_source: "category_url_path",
  };
  expect(isSingleLevelCatalogCategoryContext(context, "Walkers")).toBe(true);
  expect(isSingleLevelCatalogCategoryContext(context, "WÁLKERS")).toBe(true);
  // When product extraction has not found a category yet, the validated
  // catalogue label will be supplied by the caller before this check.
  expect(isSingleLevelCatalogCategoryContext(context, "")).toBe(true);
});

test("does not waive subcategory for hierarchical, mismatched or unverified catalogue context", () => {
  const base = {
    category_id: "8e0f99b2-aa5d-4de7-bbc6-b5b53b5478db",
    category_url: "https://funfactorystores.com/collections/walkers",
    breadcrumb_source: "category_url_path",
  };
  expect(isSingleLevelCatalogCategoryContext({
    ...base, breadcrumb_path: ["Toys", "Walkers"],
  }, "Toys")).toBe(false);
  expect(isSingleLevelCatalogCategoryContext({
    ...base, breadcrumb_path: ["Walkers"],
  }, "Car Seats")).toBe(false);
  expect(isSingleLevelCatalogCategoryContext({
    ...base, category_id: "", breadcrumb_path: ["Walkers"],
  }, "Walkers")).toBe(false);
  expect(isSingleLevelCatalogCategoryContext({
    ...base, category_url: "", breadcrumb_path: ["Walkers"],
  }, "Walkers")).toBe(false);
  expect(isSingleLevelCatalogCategoryContext({
    ...base, breadcrumb_path: ["Christmas Offers"],
  }, "Christmas Offers")).toBe(false);
  expect(isSingleLevelCatalogCategoryContext({
    ...base, breadcrumb_path: ["Walkers"], breadcrumb_source: "unverified_guess",
  }, "Walkers")).toBe(false);
});

test("does not require a subcategory for a validated one-level catalog category in extraction", async () => {
  const source = await readFile(path.join(path.dirname(fileURLToPath(import.meta.url)),
    "../supabase/functions/universal-product-extractor/index.ts"), "utf8");
  expect(source).toContain("isSingleLevelCatalogCategoryContext(catalogContext, fields.category)");
  expect(source).toContain("subcategory_not_applicable");
  expect(source).toContain('...(subcategoryNotApplicable ? [] : ["subcategory"])');
});

test("rejects a retailer identity masquerading as brand without rejecting ordinary product brands", () => {
  const store = new URL("https://tsmxsupermarket.com/products/caldo-knorr");
  expect(isUsableProductBrand("TSMXSUPERMARKET", store)).toBe(false);
  expect(isUsableProductBrand("Dove", store)).toBe(true);
  expect(isUsableProductBrand("Sin marca", store)).toBe(false);
});

test("records rejected structured brand and category values instead of treating them as product data", () => {
  const html = `<!doctype html>
    <html><head><script type="application/ld+json">
      {"@context":"https://schema.org","@type":"Product","name":"Caldo de pollo Knorr Suiza 3.5 kg",
       "brand":{"@type":"Brand","name":"TSMXSUPERMARKET"},"category":"Nuevo"}
    </script></head><body><h1>Caldo de pollo Knorr Suiza 3.5 kg</h1></body></html>`;
  const result = extractData(html, new URL("https://tsmxsupermarket.com/products/caldo-knorr"));

  expect(result.fields.brand).toBe("");
  expect(result.fields.category).toBe("");
  expect(result.evidence.brand).toBeUndefined();
  expect(result.evidence.category).toBeUndefined();
  expect(result.evidence._quality.rejected_candidates).toEqual(expect.arrayContaining([
    expect.objectContaining({field:"brand",value:"TSMXSUPERMARKET",reason:"retailer_or_placeholder_brand"}),
    expect.objectContaining({field:"category",value:"Nuevo",reason:"navigation_or_campaign_category"}),
  ]));
  expect(result.platformHints.quality_rejected_candidate_count).toBe(2);
});

test("preserves subcategory provenance when Schema.org Product.category contains a pipe-separated path", () => {
  const html = `<!doctype html>
    <html><head><script type="application/ld+json">
      {"@context":"https://schema.org","@type":"Product","name":"Cafetera de ejemplo","category":"Hogar | Cocina"}
    </script></head><body><h1>Cafetera de ejemplo</h1></body></html>`;
  const result = extractData(html, new URL("https://fixture.example/product/cafetera"));

  expect(result.fields.category).toBe("Hogar");
  expect(result.fields.subcategory).toBe("Cocina");
  expect(result.evidence.category).toMatchObject({
    method: "json_ld_or_embedded_product",
    confidence: 0.98,
  });
  expect(result.evidence.subcategory).toEqual(result.evidence.category);
});

test("rejects catalog sort and filter controls as a visible product brand", () => {
  const html = `<!doctype html>
    <html><head><meta property="og:title" content="Productos mayoristas Bazar - Solo con stock | Masivos"></head>
    <body>
      <h1>Productos mayoristas Bazar - Solo con stock</h1>
      <section class="filters">
        <span>Marca: Z–A</span>
        <span>Familia: A–Z</span>
        <span>Familia: Z–A</span>
        <span>Departamento: A–Z</span>
        <span>Departamento: Z–A</span>
      </section>
    </body></html>`;
  const result = extractData(html, new URL("https://masivos.com/productos/bazar"));

  expect(result.fields.brand).toBe("");
  expect(result.evidence.brand).toBeUndefined();
});

test("extracts an explicit product brand before Shopify condition and package metadata labels", () => {
  const html = `<!doctype html>
    <html><head><script type="application/ld+json">
      {"@context":"https://schema.org","@type":"Product",
       "name":"Caldo De Pollo Knorr Suiza 3.5 Kg Ts",
       "brand":{"@type":"Brand","name":"TSMXSUPERMARKET"},
       "category":"Nuevo"}
    </script></head><body>
      <h1>Caldo De Pollo Knorr Suiza 3.5 Kg Ts</h1>
      <section class="product-details">
        <p>Marca: KNORR SUIZA</p>
        <p>Condición del ítem: Nuevo</p>
        <p>Formato de venta: Unidad</p>
        <p>Altura del paquete del seller: 34 cm</p>
        <p>Largo del paquete del seller: 13 cm</p>
        <p>Peso del paquete del seller: 2504 g</p>
        <p>Ancho del paquete del seller: 23 cm</p>
        <p>SKU: Sam's</p>
      </section>
    </body></html>`;
  const result = extractData(html, new URL("https://tsmxsupermarket.com/products/caldo-de-pollo-knorr"));

  expect(result.fields.brand).toBe("KNORR SUIZA");
  expect(result.evidence.brand).toMatchObject({method:"visible_labelled_brand",confidence:0.88});
  expect(result.fields.category).toBe("");
  expect(result.evidence._quality.rejected_candidates).toEqual(expect.arrayContaining([
    expect.objectContaining({field:"brand",value:"TSMXSUPERMARKET",reason:"retailer_or_placeholder_brand"}),
    expect.objectContaining({field:"category",value:"Nuevo",reason:"navigation_or_campaign_category"}),
  ]));
});

test("records cross-domain strategy trials without changing the legacy extraction winner", () => {
  const html = `<!doctype html>
    <html><head><script type="application/ld+json">
      {"@context":"https://schema.org","@type":"Product",
       "name":"Caldo De Pollo Knorr Suiza 3.5 Kg Ts",
       "brand":{"@type":"Brand","name":"TSMXSUPERMARKET"},
       "category":"Nuevo"}
    </script></head><body>
      <h1>Caldo De Pollo Knorr Suiza 3.5 Kg Ts</h1>
      <section class="product-details">
        <p>Marca: KNORR SUIZA</p>
        <p>Condición del ítem: Nuevo</p>
        <p>Formato de venta: Unidad</p>
      </section>
    </body></html>`;
  const result = extractData(html, new URL("https://tsmxsupermarket.com/products/caldo-de-pollo-knorr"));
  const trials = result.evidence._strategy_trials;
  const brandStructured = trials.trials.find((item:any) =>
    item.strategy_id === "brand:json_ld_or_embedded_product");
  const brandVisible = trials.trials.find((item:any) =>
    item.strategy_id === "brand:visible_labelled_brand");
  const categoryStructured = trials.trials.find((item:any) =>
    item.strategy_id === "category:json_ld_or_embedded_product");

  expect(result.fields.brand).toBe("KNORR SUIZA");
  expect(trials.mode).toBe("shadow");
  expect(result.evidence._strategy_shadow).toMatchObject({sampled:true,sample_rate:0.25,selection_changed:false});
  expect(trials.selection_changed).toBe(false);
  expect(trials.strategy_count).toBeGreaterThan(10);
  expect(brandStructured).toMatchObject({attempted:true,candidate_found:true,valid_candidate_count:0,selected:false});
  expect(brandStructured.candidate_values[0]).toMatchObject({
    value:"TSMXSUPERMARKET",valid:false,reason:"placeholder_or_retailer_brand",
  });
  expect(brandVisible).toMatchObject({attempted:true,candidate_found:true,valid_candidate_count:1,selected:true});
  expect(brandVisible.candidate_values[0]).toMatchObject({
    value:"KNORR SUIZA",valid:true,selected:true,
  });
  expect(categoryStructured.candidate_values[0]).toMatchObject({
    value:"Nuevo",valid:false,reason:"navigation_or_campaign_taxonomy",
  });
});

test("records visible labelled ISBN as a validated cross-domain strategy candidate", () => {
  const html = `<!doctype html>
    <html><body>
      <main id="main">
        <div class="product type-product" id="product-30040">
          <div class="product-main">
            <div class="product-info summary">
              <h1 class="product-title">CRIADOR DE GORILAS</h1>
              <div class="product_meta">
                <span class="sku_wrapper">ISBN: <span class="sku">9789876132558</span></span>
                <span class="posted_in">Categoría: <a href="/ficcion/literatura-general/">Literatura general</a></span>
              </div>
            </div>
          </div>
        </div>
      </main>
    </body></html>`;
  const result = extractData(html, new URL("https://cuspide.com/producto/criador-de-gorilas/"));
  expect(result.evidence._strategy_shadow.sampled).toBe(true);
  const isbnTrial = result.evidence._strategy_trials.trials.find((item:any) =>
    item.strategy_id === "ean:visible_labelled_isbn");

  expect(isbnTrial).toMatchObject({
    attempted:true,candidate_found:true,valid_candidate_count:1,selected:true,
  });
  expect(isbnTrial.candidate_values[0]).toMatchObject({
    value:"9789876132558",valid:true,selected:true,
  });
});

test("keeps a real visible product brand after filtering out catalog controls", () => {
  const html = `<!doctype html>
    <html><body>
      <h1>Queso fundido azul 100 g</h1>
      <section class="product-details"><p>Marca: ADLER</p></section>
    </body></html>`;
  const result = extractData(html, new URL("https://masivos.com/producto/adler-queso"));

  expect(result.fields.brand).toBe("ADLER");
  expect(result.evidence.brand).toMatchObject({ method: "visible_labelled_brand" });
});

test("logs one extraction run for a failed fetch even when URL fallback data is persisted", () => {
  expect(shouldWriteExtractionRun("page_extraction")).toBe(true);
  expect(shouldWriteExtractionRun("url_fallback")).toBe(false);
});

test("uses the descriptive slug before a terminal UUID in URL-only product fallback", () => {
  expect(deriveUrlFallbackData(
    "https://hogarytecnologia.com.ar/p/smart-tv-lg-oled-55-4k-ai-thinq/0d488131-2e73-47fb-9e44-976fb6312a3a",
  )).toEqual({
    name: "Smart Tv Lg Oled 55 4k Ai Thinq",
    ean: "",
  });

  expect(deriveUrlFallbackData(
    "https://hogarytecnologia.com.ar/p/0d488131-2e73-47fb-9e44-976fb6312a3a",
  )).toEqual({ name: "", ean: "" });
});

test("preserves product slugs and verified GTINs when no terminal UUID is present", () => {
  expect(deriveUrlFallbackData(
    "https://fixture.example/producto/dove-original-7791293046877",
  )).toEqual({ name: "Dove Original", ean: "7791293046877" });
});

test("normalizes valid ISBN-10 and ISBN-13 to a verified GTIN-13", () => {
  expect(validIsbn("9788416605095")).toBe("9788416605095");
  expect(validIsbn("0-306-40615-2")).toBe("9780306406157");
  expect(validIsbn("0306406152")).toBe("9780306406157");
  expect(validIsbn("0-306-40615-3")).toBe("");
  expect(validIsbn("9788416605096")).toBe("");
  expect(validIsbn("1234567890")).toBe("");
});

test("extracts ISBN and publisher from Schema.org Book JSON-LD", () => {
  const html = `<!doctype html>
    <html><head><script type="application/ld+json">
      {
        "@context":"https://schema.org",
        "@type":"Book",
        "name":"Libro de prueba",
        "isbn":"0-306-40615-2",
        "publisher":{"@type":"Organization","name":"Acme Publishing"}
      }
    </script></head><body><h1>Libro de prueba</h1></body></html>`;
  const result = extractData(html, new URL("https://fixture.example/libro/libro-de-prueba"));

  expect(result.fields.ean).toBe("9780306406157");
  expect(result.fields.brand).toBe("Acme Publishing");
  expect(result.evidence.ean).toMatchObject({method:"json_ld_isbn"});
  expect(result.evidence.brand).toMatchObject({method:"json_ld_publisher"});
});

test("extracts Cúspide-style WooCommerce ISBN from product_meta", () => {
  const html = `<!doctype html>
    <html><body>
      <main id="main">
        <div class="product type-product" id="product-30040">
          <div class="product-main">
            <div class="product-info summary">
              <h1 class="product-title">CRIADOR DE GORILAS</h1>
              <p>Precio: $ 24.800,00</p>
              <form class="cart"><button>Comprar</button></form>
              <div class="product_meta">
                <span class="sku_wrapper">ISBN: <span class="sku">9789876132558</span></span>
                <span class="posted_in">Categoría: <a href="/categoria-producto/ficcion/literatura-general/">Literatura general</a></span>
              </div>
            </div>
          </div>
        </div>
      </main>
    </body></html>`;
  const result = extractData(html, new URL("https://cuspide.com/producto/criador-de-gorilas/"));

  expect(result.fields.ean).toBe("9789876132558");
  expect(result.evidence.ean).toMatchObject({method:"visible_labelled_isbn",confidence:0.94});
});

test("extracts explicitly labelled ISBN, publisher and category from book metadata", () => {
  const html = `<!doctype html>
    <html><body>
      <h1>Libro de prueba</h1>
      <div class="product-data">
        <p>ISBN: 9788416605095</p>
        <p>Categoría: Literatura infantil y juvenil</p>
        <p>Editorial: COMANEGRA</p>
        <p>Fecha de publicación: 2024</p>
      </div>
    </body></html>`;
  const result = extractData(html, new URL("https://fixture.example/producto/libro-de-prueba"));

  expect(result.fields.ean).toBe("9788416605095");
  expect(result.fields.brand).toBe("COMANEGRA");
  expect(result.fields.category).toBe("Literatura infantil y juvenil");
  expect(result.evidence.ean).toMatchObject({method:"visible_labelled_isbn"});
  expect(result.evidence.brand).toMatchObject({method:"visible_labelled_publisher"});
  expect(result.evidence.category).toMatchObject({method:"visible_labelled_category"});
});

test("extracts a visible labelled subcategory without inferring from navigation text", () => {
  const html = `<!doctype html>
    <html><body>
      <h1>Libro de prueba</h1>
      <div>Subcategoría: Narrativa juvenil</div>
      <nav>Libros / Literatura / Infantil</nav>
    </body></html>`;
  const result = extractData(html, new URL("https://fixture.example/producto/libro-de-prueba"));

  expect(result.fields.subcategory).toBe("Narrativa juvenil");
  expect(result.evidence.subcategory).toMatchObject({method:"visible_labelled_subcategory"});
});

test("extracts verified product fields from Schema.org Product JSON-LD",async ({page})=>{
  const html=await loadFixture(page,"product-jsonld.html");
  const result=extractData(html,new URL("https://fixture.example/product/dove-original-90g"));
  expect(result.fields).toMatchObject({name:"Jabón Dove Original 90 g",brand:"Dove",category:"Higiene",subcategory:"Jabones Y Ducha",ean:"7791293046877",image_url:"https://cdn.fixture.example/dove-original-90g.jpg",price:1234.56,currency:"ARS"});
  expect(result.evidence.ean).toMatchObject({method:"json_ld_or_embedded_product",confidence:0.98});
});
test("extracts visible labelled EAN and filters generic/product breadcrumbs",async ({page})=>{
  const html=await loadFixture(page,"product-visible-ean-breadcrumbs.html");
  const result=extractData(html,new URL("https://fixture.example/producto/rexona-aloe-90g"));
  expect(result.fields.ean).toBe("7791293046877");
  expect(["visible_labelled_barcode","visible_labelled_sku_gtin"]).toContain(result.evidence.ean.method);
  expect(result.fields.name).toBe("Jabón Rexona Antibacterial Aloe 90 g");
  expect(result.fields.category).toBe("Higiene");
  expect(result.fields.subcategory).toBe("Jabones Y Ducha");
});
test("extracts a GTIN from a JavaScript product variable only when its object names the current product",async ({page})=>{
  const html=await loadFixture(page,"product-script-gtin.html");
  const result=extractData(html,new URL("https://fixture.example/producto/7791293046877-dove-original"));
  expect(result.fields.ean).toBe("7791293046877");
  expect(result.evidence.ean.method).toBe("script_variable");
});

test("ignores a valid GTIN from an unrelated product object in a page script",()=>{
  const html=`<!doctype html><html><body>
    <h1>Producto actual para el hogar</h1>
    <script id="product-config">
      window.recommendedProduct = { name: "Jabón Dove Original 90 g", ean: "7791293046877" };
    </script>
  </body></html>`;
  const result=extractData(html,new URL("https://fixture.example/producto/producto-actual-hogar"));
  expect(result.fields.ean).toBe("");
  expect(result.evidence.ean).toBeUndefined();
});

test("selects the GTIN whose containing product object matches the current page",()=>{
  const html=`<!doctype html><html><body>
    <h1>Aguantadora Yerba Mate 500 g</h1>
    <script id="product-config">
      window.recommendations = [
        { name: "Jabón Dove Original 90 g", ean: "7791293046877" },
        { name: "Aguantadora Yerba Mate 500 g", ean: "7790326001302" }
      ];
    </script>
  </body></html>`;
  const result=extractData(html,new URL("https://fixture.example/producto/aguantadora-yerba-mate-500g"));
  expect(result.fields.ean).toBe("7790326001302");
  expect(result.evidence.ean).toMatchObject({method:"script_variable",confidence:0.90});
});

test("does not accept an unrelated nested recommendation GTIN via a matching parent wrapper",()=>{
  const html=`<!doctype html><html><body>
    <h1>Aguantadora Yerba Mate 500 g</h1>
    <script id="product-config">
      window.pageData = {
        name: "Aguantadora Yerba Mate 500 g",
        recommendations: [
          { name: "Jabón Dove Original 90 g", ean: "7791293046877" }
        ]
      };
    </script>
  </body></html>`;
  const result=extractData(html,new URL("https://fixture.example/producto/aguantadora-yerba-mate-500g"));
  expect(result.fields.ean).toBe("");
  expect(result.evidence.ean).toBeUndefined();
});

test("allows a nameless nested variant to inherit its immediate product object's name",()=>{
  const html=`<!doctype html><html><body>
    <h1>Aguantadora Yerba Mate 500 g</h1>
    <script id="product-config">
      window.product = {
        name: "Aguantadora Yerba Mate 500 g",
        variants: [{ sku: "YM-500", ean: "7790326001302" }]
      };
    </script>
  </body></html>`;
  const result=extractData(html,new URL("https://fixture.example/producto/aguantadora-yerba-mate-500g"));
  expect(result.fields.ean).toBe("7790326001302");
  expect(result.evidence.ean).toMatchObject({method:"script_variable",confidence:0.90});
});

test("rejects a GTIN from an unnamed child when multiple sibling variants share a parent product name",()=>{
  const html=`<!doctype html><html><body>
    <h1>Axe Gold Deodorant</h1>
    <script id="product-config">
      window.product = {
        name: "Axe Gold Deodorant",
        variants: [
          { sku: "AXE-GOLD-150", ean: "7791293046877" },
          { sku: "AXE-GOLD-200", ean: "7791293043845" }
        ]
      };
    </script>
  </body></html>`;
  const result=extractData(html,new URL("https://fixture.example/product/axe-gold"));
  expect(result.fields.ean).toBe("");
  expect(result.evidence.ean).toBeUndefined();
});

test("selects only the script GTIN from the explicitly named current size variant",()=>{
  const html=`<!doctype html><html><body>
    <h1>Axe Gold Deodorant 150 ml</h1>
    <script id="product-config">
      window.product = {
        name: "Axe Gold Deodorant",
        variants: [
          { name: "Axe Gold Deodorant 200 ml", ean: "7791293043845" },
          { name: "Axe Gold Deodorant 150 ml", ean: "7791293046877" }
        ]
      };
    </script>
  </body></html>`;
  const result=extractData(html,new URL("https://fixture.example/product/axe-gold-150ml"));
  expect(result.fields.ean).toBe("7791293046877");
  expect(result.evidence.ean).toMatchObject({method:"script_variable",confidence:0.90});
});

test("does not accept an ambiguous eight-digit value from a generic EAN script key",()=>{
  const html=`<!doctype html><html><body>
    <h1>Yerba Mate Aguantadora 500 g</h1>
    <script id="product-config">
      window.product = { name: "Yerba Mate Aguantadora 500 g", ean: "12345670" };
    </script>
  </body></html>`;
  const result=extractData(html,new URL("https://fixture.example/product/yerba-aguantadora-500g"));
  expect(result.fields.ean).toBe("");
  expect(result.evidence.ean).toBeUndefined();
});

test("preserves explicitly typed GTIN-8 script identifiers",()=>{
  const html=`<!doctype html><html><body>
    <h1>Producto EAN 8 de prueba</h1>
    <script id="product-config">
      window.product = { name: "Producto EAN 8 de prueba", gtin8: "12345670" };
    </script>
  </body></html>`;
  const result=extractData(html,new URL("https://fixture.example/product/producto-ean8"));
  expect(result.fields.ean).toBe("12345670");
  expect(result.evidence.ean).toMatchObject({method:"script_variable",confidence:0.90});
});

test("rejects a script identifier when a descriptive product variant token differs",()=>{
  const html=`<!doctype html><html><body>
    <h1>Yogur Milkaut Frutilla 190 g</h1>
    <script id="product-config">
      window.product = { name: "Yogur Milkaut Vainilla 190 g", ean: "7794820903612" };
    </script>
  </body></html>`;
  const result=extractData(html,new URL("https://fixture.example/product/yogur-milkaut-frutilla-190g"));
  expect(result.fields.ean).toBe("");
  expect(result.evidence.ean).toBeUndefined();
});


test("extracts a unique unlabelled GTIN directly below the current product heading", () => {
  const html = `<!doctype html><html><body>
    <h1>Shampoo Dove Bond Intense Repair 400 Ml</h1>
    <p>7791293051017</p>
    <p>$ 11.252,24</p>
    <section>Descripción del producto</section>
  </body></html>`;
  const result = extractData(html, new URL("https://fixture.example/product/shampoo-dove-bond-400ml"));
  expect(result.fields.ean).toBe("7791293051017");
  expect(result.evidence.ean).toMatchObject({
    method: "visible_product_gtin_near_heading",
    confidence: 0.88,
  });
});

test("prefers a unique visible GTIN below the heading over a conflicting script variable", () => {
  const html = `<!doctype html><html><body>
    <h1>Yogur Cremoso Natural sin Lactosa Milkaut 300 gr</h1>
    <p>7794820903612</p>
    <script id="product-config">
      window.product = {
        name: "Yogur Cremoso Natural sin Lactosa Milkaut 300 gr",
        variants: [{ sku: "MILKAUT-300", ean: "7791293030777" }]
      };
    </script>
  </body></html>`;
  const result = extractData(html, new URL("https://fixture.example/product/yogur-milkaut-300g"));
  expect(result.fields.ean).toBe("7794820903612");
  expect(result.evidence.ean).toMatchObject({ method: "visible_product_gtin_near_heading" });
  expect(result.evidence._quality?.rejected_candidates).toEqual(
    expect.arrayContaining([
      expect.objectContaining({ field: "ean", reason: "script_gtin_conflicts_with_unique_visible_heading_gtin" }),
    ]),
  );
});

test("replaces a checksum-valid short internal product code with the unique visible GTIN", () => {
  const html = `<!doctype html><html><body>
    <h1>Yogur Cremoso Natural sin Lactosa Milkaut 300 gr</h1>
    <p>7794820903612</p>
    <script id="product-config">
      window.product = {
        name: "Yogur Cremoso Natural sin Lactosa Milkaut 300 gr",
        ean: "00016100"
      };
    </script>
  </body></html>`;
  const result = extractData(html, new URL("https://fixture.example/product/yogur-milkaut-300g"));
  expect(result.fields.ean).toBe("7794820903612");
  expect(result.evidence.ean).toMatchObject({ method: "visible_product_gtin_near_heading" });
});

test("keeps the EAN empty when multiple labelled GTINs appear near the current heading", () => {
  const html = `<!doctype html><html><body>
    <h1>Shampoo Sedal Ceramidas x 340ml</h1>
    <dl>
      <p>EAN: 7791293030777, 7791293043357, 7791293045733</p>
    </dl>
    <section>Descripción</section>
  </body></html>`;
  const result = extractData(html, new URL("https://fixture.example/product/shampoo-sedal-340ml"));
  expect(result.fields.ean).toBe("");
  expect(result.evidence.ean).toBeUndefined();
  expect(result.evidence._quality?.rejected_candidates).toEqual(
    expect.arrayContaining([
      expect.objectContaining({ field: "ean", reason: "ambiguous_multiple_gtins_near_product_heading" }),
    ]),
  );
});

test("clears a generic embedded Product GTIN when multiple visible variants are ambiguous", () => {
  const html = `<!doctype html><html><body>
    <h1>Shampoo Sedal Ceramidas 340 ml</h1>
    <p>EAN: 7791293030777, 7791293043357, 7791293045733</p>
    <script type="application/ld+json">
      { "@context":"https://schema.org", "@type":"Product",
        "name":"Shampoo Sedal Ceramidas 340 ml", "gtin13":"7791293030777" }
    </script>
  </body></html>`;
  const result = extractData(html, new URL("https://fixture.example/product/shampoo-sedal-340ml"));
  expect(result.fields.ean).toBe("");
  expect(result.evidence.ean).toBeUndefined();
  expect(result.evidence._quality?.rejected_candidates).toEqual(
    expect.arrayContaining([
      expect.objectContaining({ field: "ean", reason: "multiple_visible_gtins_near_product_heading" }),
    ]),
  );
});

test("does not accept a short numeric seller identifier as an unlabelled GTIN below the heading", () => {
  const html = `<!doctype html><html><body>
    <h1>Shampoo Dove Bond Intense Repair 400 Ml</h1>
    <p>00015530</p>
    <p>$ 11.252,24</p>
  </body></html>`;
  const result = extractData(html, new URL("https://fixture.example/product/shampoo-dove-bond-400ml"));
  expect(result.fields.ean).toBe("");
  expect(result.evidence.ean).toBeUndefined();
});

test("does not scan related-product GTINs beyond the short current-heading window", () => {
  const relatedProduct = "7791293051017";
  const html = `<!doctype html><html><body>
    <h1>Shampoo Dove Bond Intense Repair 400 Ml</h1>
    <p>Descripción del producto.</p>
    ${"<p>Información adicional.</p>".repeat(140)}
    <section><h2>Productos relacionados</h2><p>${relatedProduct}</p></section>
  </body></html>`;
  const result = extractData(html, new URL("https://fixture.example/product/shampoo-dove-bond-400ml"));
  expect(result.fields.ean).toBe("");
  expect(result.evidence.ean).toBeUndefined();
});


test("extracts a unique unlabelled GTIN immediately before the current product heading", () => {
  const html = `<!doctype html><html><body>
    <section><p>7790580141516</p><h1>Jugo en Polvo Anana Arcor 15 gr</h1></section>
    <p>$ 399,00</p>
  </body></html>`;
  const result = extractData(html, new URL("https://fixture.example/product/jugo-arcor-anana-15g"));
  expect(result.fields.ean).toBe("7790580141516");
  expect(result.evidence.ean).toMatchObject({ method: "visible_product_gtin_near_heading" });
});

test("preserves explicit EAN provenance when the labelled code appears before H1", () => {
  const html = `<!doctype html><html><body>
    <section><p>EAN: 7790070432261</p><h1>Arroz Preparado Queso Gallo 240 gr</h1></section>
  </body></html>`;
  const result = extractData(html, new URL("https://fixture.example/product/arroz-gallo-240g"));
  expect(result.fields.ean).toBe("7790070432261");
  expect(result.evidence.ean).toMatchObject({ method: "visible_labelled_barcode" });
});

test("replays seven bounded live product HTML snippets and matches their verified GTIN references", () => {
  // Compact excerpts from current rendered product pages fetched on 2026-12-23.
  // These are product-region snapshots, not full origin HTML responses.
  const samples = [
    {
      label: "Farmalife Dove, GTIN after H1",
      url: "https://www.farmalife.com.ar/dove-sh-bond-intense-repair-12x400ml--3030601824/p",
      expectedGtin: "7791293051017",
      html: "<!doctype html><html><body><h1>Shampoo Dove Bond Intense Repair 400 Ml</h1><p>7791293051017</p><p>$ 11.252,24</p></body></html>",
    },
    {
      label: "Farmalife Skip, GTIN after H1",
      url: "https://www.farmalife.com.ar/skip-jab-liq-conc-ciclo-corto-limpieza-activa-bot-x-800ml--3030607670/p",
      expectedGtin: "7791290796409",
      html: "<!doctype html><html><body><h1>Jabón Líquido Concentrado Skip Para Ciclo Corto Limpieza Activa Botella 800 Ml</h1><p>7791290796409</p><p>$ 12.739,55</p></body></html>",
    },
    {
      label: "Josimar Milkaut yogurt, GTIN after H1",
      url: "https://www.josimar.com.ar/yogur-cremoso-natural-sin-lactosa-milkaut-300-gr/p",
      expectedGtin: "7794820903612",
      html: "<!doctype html><html><body><h1>Yogur Cremoso Natural sin Lactosa Milkaut 300 gr</h1><p>7794820903612</p><p>$ 3.100,00</p></body></html>",
    },
    {
      label: "Josimar Arcor juice, GTIN before H1",
      url: "https://www.josimar.com.ar/jugo-en-polvo-anana-arcor-18-gr/p",
      expectedGtin: "7790580141516",
      html: "<!doctype html><html><body><p>7790580141516</p><h1>Jugo en Polvo Anana Arcor 15 gr</h1><p>$ 399,00</p></body></html>",
    },
    {
      label: "Josimar Alicante bicarbonate, GTIN before H1",
      url: "https://www.josimar.com.ar/alicante-bicarbonato-50gr-2/p",
      expectedGtin: "7790150430392",
      html: "<!doctype html><html><body><p>7790150430392</p><h1>Bicarbonato Alicante 50 gr</h1><p>$ 879,00</p></body></html>",
    },
    {
      label: "Josimar Gallo rice, GTIN before H1",
      url: "https://www.josimar.com.ar/arroz-preparado-queso-gallo-240-gr/p",
      expectedGtin: "7790070432261",
      html: "<!doctype html><html><body><p>7790070432261</p><h1>Arroz Preparado Queso Gallo 240 gr</h1><p>$ 2.650,00</p></body></html>",
    },
    {
      label: "Josimar Nescafe coffee, GTIN before H1",
      url: "https://www.josimar.com.ar/cafe-gold-intenso-nescafe-250-gr/p",
      expectedGtin: "8445290114174",
      html: "<!doctype html><html><body><p>8445290114174</p><h1>Cafe Gold Intenso Nescafe 250 gr</h1><p>$ 23.349,00</p></body></html>",
    },
  ] as const;

  expect(samples).toHaveLength(7);
  for (const sample of samples) {
    const result = extractData(sample.html, new URL(sample.url));
    expect(result.fields.ean, sample.label).toBe(sample.expectedGtin);
    expect(result.evidence.ean?.method, sample.label).toBe("visible_product_gtin_near_heading");
  }
});

test("keeps a product unresolved when multiple unlabelled GTINs appear immediately before H1", () => {
  const html = `<!doctype html><html><body>
    <section><p>7791293030777, 7791293043357, 7791293045733</p>
    <h1>Shampoo Sedal Ceramidas x 340ml</h1></section>
  </body></html>`;
  const result = extractData(html, new URL("https://fixture.example/product/shampoo-sedal-340ml"));
  expect(result.fields.ean).toBe("");
  expect(result.evidence.ean).toBeUndefined();
  expect(result.evidence._quality?.rejected_candidates).toEqual(
    expect.arrayContaining([
      expect.objectContaining({ field: "ean", reason: "ambiguous_multiple_gtins_near_product_heading" }),
    ]),
  );
});

test("ignores a visible labelled EAN outside the bounded current-product region",()=>{
  const unrelatedPageContent = "related catalog content ".repeat(1900);
  const html=`<!doctype html><html><body>
    <h1>Producto actual para el hogar</h1>
    <div>${unrelatedPageContent}</div>
    <section class="recommended-products">
      <h2>Productos relacionados</h2>
      <p>EAN: 7791293046877</p>
    </section>
  </body></html>`;
  const result=extractData(html,new URL("https://fixture.example/producto/producto-actual-hogar"));
  expect(result.fields.ean).toBe("");
  expect(result.evidence.ean).toBeUndefined();
});

test("keeps HTML data-attribute GTIN provenance distinct from script and visible text", async ({page})=>{
  const html=await loadFixture(page,"product-data-gtin-attribute.html");
  const result=extractData(html,new URL("https://fixture.example/producto/dove-original-90g"));
  expect(result.fields.ean).toBe("7791293046877");
  expect(result.evidence.ean.method).toBe("html_attribute_identifier");
});


test("extracts category and subcategory from explicitly marked VTEX HTML breadcrumbs",async ({page})=>{
  const html=await loadFixture(page,"product-vtex-html-breadcrumbs.html");
  const result=extractData(html,new URL("https://fixture.example/botella-c-shaker-ball-neg-33052/p"));
  expect(result.fields.name).toBe("BOTELLA C/SHAKER BALL NEG");
  expect(result.fields.category).toBe("Bazar");
  expect(result.fields.subcategory).toBe("Baldes y herméticos");
  expect(result.evidence.category).toMatchObject({method:"html_breadcrumbs",confidence:0.86});
  expect(result.evidence.subcategory).toMatchObject({method:"html_breadcrumbs",confidence:0.86});
});

test("does not infer category from unrelated primary navigation links",async ({page})=>{
  const html=await loadFixture(page,"product-unrelated-navigation.html");
  const result=extractData(html,new URL("https://fixture.example/producto/example-123/p"));
  expect(result.fields.category).toBe("");
  expect(result.fields.subcategory).toBe("");
  expect(result.evidence.category).toBeUndefined();
  expect(result.evidence.subcategory).toBeUndefined();
});

test("prefers Schema.org BreadcrumbList over conflicting HTML breadcrumbs",async ({page})=>{
  const html=await loadFixture(page,"product-schema-breadcrumbs-precedence.html");
  const result=extractData(html,new URL("https://fixture.example/producto/dove-original-90g"));
  expect(result.fields.category).toBe("Higiene");
  expect(result.fields.subcategory).toBe("Jabones Y Ducha");
  expect(result.evidence.category.method).toBe("schema_breadcrumbs");
  expect(result.evidence.subcategory.method).toBe("schema_breadcrumbs");
});

test("does not infer a product from generic breadcrumb-only Schema.org data",async ({page})=>{
  const html=await loadFixture(page,"generic-breadcrumbs.html");
  const result=extractData(html,new URL("https://fixture.example/productos"));
  expect(result.fields.ean).toBe("");
  expect(result.fields.brand).toBe("");
  expect(result.fields.price).toBeNull();
  expect(result.evidence.ean).toBeUndefined();
});
test("accepts checksum-valid GTINs and rejects altered check digits",()=>{
  expect(validGtin("7791293046877")).toBe("7791293046877");
  expect(validGtin("7791293046878")).toBe("");
});
test("normalizes locale prices and rejects ambiguous price ranges",()=>{
  expect(parsePriceValue("1.234,56","ARS")).toBe(1234.56);
  expect(parsePriceValue("1,234.56","USD")).toBe(1234.56);
  expect(parsePriceValue("Desde 1.000 - 1.200","ARS")).toBeNull();
});
test("blocks private hosts and unsupported protocols before fetching",()=>{
  expect(()=>validateUrl("http://127.0.0.1")).toThrow("private_host_not_allowed");
  expect(()=>validateUrl("http://169.254.169.254/latest/meta-data")).toThrow("private_host_not_allowed");
  expect(()=>validateUrl("file:///etc/passwd")).toThrow("unsupported_protocol");
});

test("selects the most specific robots user-agent group instead of combining wildcard rules",()=>{
  const rules=parseRobotsText([
    "User-agent: *",
    "Disallow: /",
    "",
    "User-agent: UniversalProductExtractor",
    "Allow: /catalog/",
    "Disallow: /private/",
  ].join("\n"),"UniversalProductExtractor");
  expect(isRobotsPathAllowed("/catalog/item",rules)).toBe(true);
  expect(isRobotsPathAllowed("/private/item",rules)).toBe(false);
  expect(isRobotsPathAllowed("/other",rules)).toBe(true);
});

test("uses longest robots path match and lets Allow win equal-specificity ties",()=>{
  const rules=parseRobotsText([
    "User-agent: *",
    "Disallow: /catalog/",
    "Allow: /catalog/public/",
    "Disallow: /catalog/public/private/",
    "Allow: /catalog/public/private/item/",
    "Disallow: /tie/",
    "Allow: /tie/",
  ].join("\n"),"UniversalProductExtractor");
  expect(isRobotsPathAllowed("/catalog/private",rules)).toBe(false);
  expect(isRobotsPathAllowed("/catalog/public/item",rules)).toBe(true);
  expect(isRobotsPathAllowed("/catalog/public/private/file",rules)).toBe(false);
  expect(isRobotsPathAllowed("/catalog/public/private/item/1",rules)).toBe(true);
  expect(isRobotsPathAllowed("/tie/",rules)).toBe(true);
});

test("supports wildcard and terminal end-anchor robots patterns without regex injection",()=>{
  const rules=parseRobotsText([
    "User-agent: *",
    "Disallow: /private/*/export$",
    "Disallow: /literal.path/",
  ].join("\n"),"UniversalProductExtractor");
  expect(isRobotsPathAllowed("/private/a/export",rules)).toBe(false);
  expect(isRobotsPathAllowed("/private/a/export/item",rules)).toBe(true);
  expect(isRobotsPathAllowed("/literalXpath/item",rules)).toBe(true);
  expect(isRobotsPathAllowed("/literal.path/item",rules)).toBe(false);
});


test("an empty specific user-agent group does not inherit wildcard-group rules",()=>{
  const robots=[
    "User-agent: UniversalProductExtractor",
    "",
    "User-agent: *",
    "Disallow: /",
  ].join("\n");
  const rules=parseRobotsText(robots,"UniversalProductExtractor");
  expect(isRobotsPathAllowed("/product/123",rules)).toBe(true);
});

test("defaults to allowed when no robots rules match and ignores empty Disallow",()=>{
  const rules=parseRobotsText([
    "User-agent: *",
    "Disallow:",
    "Allow:",
    "Sitemap: https://fixture.example/sitemap.xml",
  ].join("\n"),"UniversalProductExtractor");
  expect(isRobotsPathAllowed("/product/123",rules)).toBe(true);
});

test("distinguishes empty body stream, zero bytes and whitespace-only body with HTTP/MIME context",()=>{
  expect(emptyResponseErrorCode("no_body_stream",200,"text/html; charset=utf-8"))
    .toBe("empty_response_no_body_stream_http_200_text_html");
  expect(emptyResponseErrorCode("zero_bytes",204,"application/xhtml+xml"))
    .toBe("empty_response_zero_bytes_http_204_application_xhtml_xml");
  expect(emptyResponseErrorCode("whitespace_only",200,"application/json; charset=utf-8"))
    .toBe("empty_response_whitespace_only_http_200_application_json");
});

test("keeps detailed empty-response codes under the existing retry-once classifier",()=>{
  expect(isEmptyResponseErrorCode("empty_response")).toBe(true);
  expect(isEmptyResponseErrorCode("empty_response_zero_bytes_http_200_text_html")).toBe(true);
  expect(isEmptyResponseErrorCode("empty_response_whitespace_only_http_200_application_json")).toBe(true);
  expect(isEmptyResponseErrorCode("http_403")).toBe(false);
  expect(isEmptyResponseErrorCode("fetch_failed")).toBe(false);
});



test("uses only conservative GTIN peer evidence as enrichment context without changing raw fields", () => {
  const context = buildEvidenceAwareEnrichmentContext({
    ean: "7791293046877",
    name: "Detergente Ejemplo 500 ml",
    brand: null,
    category: "",
    subcategory: "",
    effective_brand: "Marca Ejemplo",
    effective_brand_source: "gtin_multi_store_inference",
    effective_category: "Limpieza",
    effective_category_source: "gtin_multi_store_consensus",
  });
  expect(context.rawFields.brand).toBe("");
  expect(context.rawFields.category).toBe("");
  expect(context.fieldsForAi.brand).toBe("Marca Ejemplo");
  expect(context.fieldsForAi.category).toBe("Limpieza");
  expect(context.peerResolvedFields).toEqual(["brand", "category"]);
  expect(missingProductFields(context.fieldsForAi)).toEqual(["subcategory"]);
  expect(context.rawFields).toMatchObject({brand: "", category: ""});
});

test("rejects single-store category hints and uncorroborated peer brand sources", () => {
  const context = buildEvidenceAwareEnrichmentContext({
    brand: "",
    category: "",
    effective_brand: "Marca Dudosa",
    effective_brand_source: "source_observed_peer_confirmed",
    effective_category: "Hogar",
    effective_category_source: "gtin_single_store_hint",
  });
  expect(context.fieldsForAi.brand).toBe("");
  expect(context.fieldsForAi.category).toBe("");
  expect(context.peerResolvedFields).toEqual([]);
});

test("preserves source-observed fields over effective peer values", () => {
  const context = buildEvidenceAwareEnrichmentContext({
    brand: "Marca de la tienda",
    category: "Categoria observada",
    effective_brand: "Otra marca",
    effective_brand_source: "gtin_multi_store_inference",
    effective_category: "Otra categoria",
    effective_category_source: "gtin_multi_store_consensus",
  });
  expect(context.rawFields.brand).toBe("Marca de la tienda");
  expect(context.fieldsForAi.brand).toBe("Marca de la tienda");
  expect(context.rawFields.category).toBe("Categoria observada");
  expect(context.fieldsForAi.category).toBe("Categoria observada");
  expect(context.peerResolvedFields).toEqual([]);
});

test("reserves Gemini input tokens proportionally to prompt length within safe bounds", () => {
  const tiny = estimateGeminiInputTokenReservation("");
  const short = estimateGeminiInputTokenReservation("product name and a missing brand");
  const typical = estimateGeminiInputTokenReservation("x".repeat(4_000));
  const long = estimateGeminiInputTokenReservation("x".repeat(7_500));
  const oversized = estimateGeminiInputTokenReservation("x".repeat(50_000));
  expect(tiny).toBe(512);
  expect(short).toBeLessThan(2_400);
  expect(typical).toBeGreaterThan(short);
  expect(long).toBeGreaterThan(typical);
  expect(oversized).toBe(4_000);
});

test("aborts a pending body read after response headers have arrived", async () => {
  const controller = new AbortController();
  let notifySecondPull!: () => void;
  const secondPull = new Promise<void>((resolve) => { notifySecondPull = resolve; });
  let pullCount = 0;
  let cancelCount = 0;
  const body = new ReadableStream<Uint8Array>({
    pull(stream) {
      pullCount += 1;
      if (pullCount === 1) stream.enqueue(new TextEncoder().encode("first chunk"));
      else notifySecondPull();
    },
    cancel() { cancelCount += 1; },
  });

  const pendingRead = readLimitedResponseBody(body, 100, controller.signal);
  await secondPull;
  controller.abort();

  await expect(pendingRead).rejects.toThrow("fetch_timeout");
  expect(cancelCount).toBe(1);
});

test("reads response bodies across chunks and cancels bodies exceeding the byte limit", async () => {
  const controller = new AbortController();
  const body = new ReadableStream<Uint8Array>({
    start(stream) {
      stream.enqueue(new TextEncoder().encode("first "));
      stream.enqueue(new TextEncoder().encode("second"));
      stream.close();
    },
  });
  const bytes = await readLimitedResponseBody(body, 100, controller.signal);
  expect(new TextDecoder().decode(bytes)).toBe("first second");

  let cancelled = false;
  const oversized = new ReadableStream<Uint8Array>({
    start(stream) { stream.enqueue(new Uint8Array([1, 2, 3, 4])); },
    cancel() { cancelled = true; },
  });
  await expect(readLimitedResponseBody(oversized, 3, controller.signal)).rejects.toThrow("page_too_large");
  expect(cancelled).toBe(true);
});

test("maps aborted body streams to fetch_timeout and preserves non-timeout body errors",()=>{
  const controller=new AbortController();
  controller.abort();
  expect(fetchBodyReadErrorCode(new Error("stream closed"),controller.signal)).toBe("fetch_timeout");
  const openController=new AbortController();
  expect(fetchBodyReadErrorCode(new Error("page_too_large"),openController.signal)).toBe("page_too_large");
  expect(fetchBodyReadErrorCode(new Error("socket reset"),openController.signal)).toBe("fetch_body_failed");
  expect(fetchBodyReadErrorCode(new DOMException("Aborted","AbortError"),openController.signal)).toBe("fetch_timeout");
});


test("rejects a product EAN field with multiple distinct GTINs even when the script parser selected the first",()=>{
  const first="7891150082687";
  const reference="7891150055209";
  const html=`<!doctype html><html><body>
    <h1>Dove Acondicionador Nutricion Micelar 200 ml</h1>
    <section class="product-description">${"Additional product detail. ".repeat(70)}</section>
    <dl><dt>SKU</dt><dd>8034382</dd><dt>EAN</dt><dd>${first}, ${reference}</dd></dl>
    <script>window.product={name:"Dove Acondicionador Nutricion Micelar 200 ml",ean:"${first}"};</script>
  </body></html>`;
  const result=extractData(html,new URL("https://fixture.example/product/dove-acondicionador-micelar-200ml"),{forceStrategyShadow:true});
  expect(result.fields.ean).toBe("");
  expect(result.evidence.ean).toBeUndefined();
  expect(result.evidence._quality?.rejected_candidates).toEqual(expect.arrayContaining([
    expect.objectContaining({
      field:"ean",
      method:"visible_labelled_gtin_field",
      reason:"ambiguous_multiple_gtins_in_labelled_identifier_field",
    }),
  ]));
  const trial=result.evidence._strategy_trials.trials.find((item:any)=>
    item.strategy_id==="ean:visible_labelled_gtin_field");
  expect(trial).toMatchObject({attempted:true,candidate_found:true,valid_candidate_count:2,selected:false});
  expect(trial.candidate_values).toEqual(expect.arrayContaining([
    expect.objectContaining({value:first,valid:true}),
    expect.objectContaining({value:reference,valid:true}),
  ]));
});

test("deduplicates a repeated code in one labelled EAN field instead of treating it as ambiguous",()=>{
  const value="7891150082687";
  const html=`<!doctype html><html><body>
    <h1>Dove Acondicionador Nutricion Micelar 200 ml</h1>
    <section>${"Additional product detail. ".repeat(70)}</section>
    <p>EAN: ${value}, ${value}</p>
  </body></html>`;
  const result=extractData(html,new URL("https://fixture.example/product/dove-acondicionador-micelar-200ml"),{forceStrategyShadow:true});
  expect(result.fields.ean).toBe(value);
  expect(result.evidence._quality?.rejected_candidates||[]).not.toEqual(expect.arrayContaining([
    expect.objectContaining({reason:"ambiguous_multiple_gtins_in_labelled_identifier_field"}),
  ]));
});

test("selects the EAN belonging to the explicitly selected colour variant and records all variant GTINs",()=>{
  const black="7798135512385";
  const blue="7798135512408";
  const red="7798135512392";
  const html=`<!doctype html><html><body>
    <h1>MOONKI MO-L2077BT-V2</h1>
    <variant-option-value>Black</variant-option-value>
    <script>window.product={name:"MOONKI MO-L2077BT-V2",ean:"7798135512392"};</script>
    <section class="product-specifications">
      <p><strong>EAN Black:</strong> ${black}</p>
      <p><strong>EAN Blue:</strong> ${blue}</p>
      <p><strong>EAN Red:</strong> ${red}</p>
    </section>
  </body></html>`;
  const result=extractData(html,new URL("https://fixture.example/products/portable-bluetooth-speaker-mo-l2077bt-v2"),{forceStrategyShadow:true});
  expect(result.fields.ean).toBe(black);
  expect(result.evidence.ean).toMatchObject({method:"visible_variant_labelled_gtin"});
  const trial=result.evidence._strategy_trials.trials.find((item:any)=>
    item.strategy_id==="ean:visible_variant_labelled_gtin");
  expect(trial).toMatchObject({attempted:true,candidate_found:true,valid_candidate_count:3,selected:true});
  expect(trial.candidate_values).toEqual(expect.arrayContaining([
    expect.objectContaining({value:black,variant_label:"Black",valid:true,selected:true}),
    expect.objectContaining({value:blue,variant_label:"Blue",valid:true,selected:false}),
    expect.objectContaining({value:red,variant_label:"Red",valid:true,selected:false}),
  ]));
});

test("keeps variant-labelled EANs unresolved when the page does not identify its selected variant",()=>{
  const black="7798135512385";
  const blue="7798135512408";
  const red="7798135512392";
  const html=`<!doctype html><html><body>
    <h1>MOONKI MO-L2077BT-V2</h1>
    <script>window.product={name:"MOONKI MO-L2077BT-V2",ean:"7798135512392"};</script>
    <section class="product-specifications">
      <p><strong>EAN Black:</strong> ${black}</p>
      <p><strong>EAN Blue:</strong> ${blue}</p>
      <p><strong>EAN Red:</strong> ${red}</p>
    </section>
  </body></html>`;
  const result=extractData(html,new URL("https://fixture.example/products/portable-bluetooth-speaker-mo-l2077bt-v2"),{forceStrategyShadow:true});
  expect(result.fields.ean).toBe("");
  expect(result.evidence.ean).toBeUndefined();
  expect(result.evidence._quality?.rejected_candidates).toEqual(expect.arrayContaining([
    expect.objectContaining({
      field:"ean",
      method:"visible_variant_labelled_gtin",
      reason:"variant_gtin_without_selected_variant",
    }),
  ]));
  const trial=result.evidence._strategy_trials.trials.find((item:any)=>
    item.strategy_id==="ean:visible_variant_labelled_gtin");
  expect(trial.candidate_values).toEqual(expect.arrayContaining([
    expect.objectContaining({value:black,variant_label:"Black",valid:true}),
    expect.objectContaining({value:blue,variant_label:"Blue",valid:true}),
    expect.objectContaining({value:red,variant_label:"Red",valid:true}),
  ]));
});


test("does not infer a single variant-labelled EAN when the active variant is unknown",()=>{
  const html=`<!doctype html><html><body>
    <h1>MOONKI MO-L2077BT-V2</h1>
    <script>window.product={name:"MOONKI MO-L2077BT-V2",ean:"7798135512392"};</script>
    <p><strong>EAN Red:</strong> 7798135512392</p>
  </body></html>`;
  const result=extractData(html,new URL("https://fixture.example/products/portable-bluetooth-speaker-mo-l2077bt-v2"),{forceStrategyShadow:true});
  expect(result.fields.ean).toBe("");
  expect(result.evidence.ean).toBeUndefined();
  expect(result.evidence._quality?.rejected_candidates).toEqual(expect.arrayContaining([
    expect.objectContaining({
      field:"ean",
      method:"visible_variant_labelled_gtin",
      reason:"variant_gtin_without_selected_variant",
    }),
  ]));
});

test("does not select a variant-labelled EAN when its label differs from the active option",()=>{
  const html=`<!doctype html><html><body>
    <h1>MOONKI MO-L2077BT-V2</h1>
    <variant-option-value>Black</variant-option-value>
    <script>window.product={name:"MOONKI MO-L2077BT-V2",ean:"7798135512392"};</script>
    <p><strong>EAN Red:</strong> 7798135512392</p>
  </body></html>`;
  const result=extractData(html,new URL("https://fixture.example/products/portable-bluetooth-speaker-mo-l2077bt-v2"),{forceStrategyShadow:true});
  expect(result.fields.ean).toBe("");
  expect(result.evidence.ean).toBeUndefined();
  expect(result.evidence._quality?.rejected_candidates).toEqual(expect.arrayContaining([
    expect.objectContaining({
      field:"ean",
      method:"visible_variant_labelled_gtin",
      reason:"selected_variant_has_no_matching_labelled_gtin",
    }),
  ]));
});
