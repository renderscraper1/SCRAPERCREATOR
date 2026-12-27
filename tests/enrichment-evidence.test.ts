import { extractVisibleProductFieldsFromExcerpt, planGeminiEnrichmentFields } from "../supabase/functions/universal-product-extractor/extraction-core.ts";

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


Deno.test("recovers an explicit product brand and category from a persisted visible-text excerpt", () => {
  const excerpt = "Cargador Apple 35w Dual Usb-c Power Para iPhone E iPad Blanco " +
    "Precio $184.999 Especificaciones Técnicas Marca: Apple Tipo de producto: Adaptador de corriente " +
    "Potencia: 35W Categoría: Accesorios de computación Valoraciones (0)";
  const fields = extractVisibleProductFieldsFromExcerpt(
    excerpt,
    "Cargador Apple 35w Dual Usb-c Power Para iPhone E iPad Blanco",
    new URL("https://tiendamacro.com.ar/products/cargador-apple-35w"),
  );
  if (fields.brand !== "Apple" || fields.category !== "Accesorios de computación") {
    throw new Error("explicit visible product labels were not recovered: " + JSON.stringify(fields));
  }
});

Deno.test("recovers a singular product category while ignoring labels before the product title", () => {
  const excerpt = "Categoría: Navegación Marca: Tienda de ejemplo Inicio Productos " +
    "Gaseosa Seven Up de 2 Litros $4.800 SKU: 7791813777403 " +
    "Categoría: Bebidas sin Alcohol Valoraciones (0) Productos relacionados";
  const fields = extractVisibleProductFieldsFromExcerpt(
    excerpt,
    "Gaseosa Seven Up de 2 Litros",
    new URL("https://pointlaventanita.com/product/seven-de-2-litros"),
  );
  if (fields.category !== "Bebidas sin Alcohol") {
    throw new Error("product-scoped category was not recovered: " + JSON.stringify(fields));
  }
});

Deno.test("rejects placeholder brands and campaign taxonomy labels", () => {
  const excerpt = "Blippi Ball Pit Flexible Surprise Coleccionable 12 Cm " +
    "Marca: Sin Marca SKU: W86102 Categoría: Ofertas y Combos Valoraciones (0)";
  const fields = extractVisibleProductFieldsFromExcerpt(
    excerpt,
    "Blippi Ball Pit Flexible Surprise Coleccionable 12 Cm",
    new URL("https://jugueteriascarrousel.com.ar/p/blippi-ball-pit"),
  );
  if (fields.brand !== "" || fields.category !== "") {
    throw new Error("placeholder brand or campaign taxonomy escaped validation: " + JSON.stringify(fields));
  }
});

Deno.test("does not borrow a label from related products or accept conflicting brand labels", () => {
  const relatedExcerpt = "Product Alpha 500ml Products related Brand: OtherBrand SKU: 123";
  const related = extractVisibleProductFieldsFromExcerpt(
    relatedExcerpt,"Product Alpha 500ml",new URL("https://shop.example/product/alpha"),
  );
  if (related.brand !== "") throw new Error("related-product label leaked into current product");
  const conflictExcerpt = "Product Alpha 500ml Brand: Acme SKU: 123 Brand: Contoso";
  const conflict = extractVisibleProductFieldsFromExcerpt(
    conflictExcerpt,"Product Alpha 500ml",new URL("https://shop.example/product/alpha"),
  );
  if (conflict.brand !== "") throw new Error("conflicting explicit brands must remain unresolved");
});


Deno.test("trims breadcrumb separators from explicit brand labels", () => {
  const excerpt =
    "Reposera para la Playa de 5 Posiciones Cao Pintado 78 " +
    "Hogar Jardin Reposeras " +
    "Descripción del producto > Marca: Descansar > Modelo: 50028 " +
    "Características - Caño 7/8 - Pintura poliéster gris plata";
  const fields = extractVisibleProductFieldsFromExcerpt(
    excerpt,
    "Reposera para la Playa de 5 Posiciones Cao Pintado 78",
    new URL("https://tiendamacro.com.ar/products/reposera-para-la-playa"),
  );
  if (fields.brand !== "Descansar") {
    throw new Error("breadcrumb separator leaked into brand: " + JSON.stringify(fields));
  }
});


Deno.test("stops at hyphen-delimited product specification labels after the brand", () => {
  const excerpt =
    "Monomero Acrilico Uñas Esculpidas Acrilicas Acryfine 90ml " +
    "Descripción Marca: Acryfine -Contenido: 90ml -Formato de venta: Unidad " +
    "Código de barra: 151Y211301 Garantía: 10 DÍAS";
  const fields = extractVisibleProductFieldsFromExcerpt(
    excerpt,
    "Monomero Acrilico Uñas Esculpidas Acrilicas Acryfine 90ml",
    new URL("https://hotmax.com.ar/product/monomero-acryfine"),
  );
  if (fields.brand !== "Acryfine") {
    throw new Error("product specification leaked into brand: " + JSON.stringify(fields));
  }
});

Deno.test("stops category values before the product tags section", () => {
  const excerpt =
    "LUNA $ 169.000 DUQUE PEDRO • PLAZA & JANES EDITORES COLOMBIA S.A " +
    "• NATIONAL GEOGRAPHIC Sin existencias SKU: 9788482987569 " +
    "Categoría: CIENCIA Etiquetas: DUQUE PEDRO, NATIONAL GEOGRAPHIC Productos relacionados";
  const fields = extractVisibleProductFieldsFromExcerpt(
    excerpt,
    "LUNA",
    new URL("https://libreriainteruniversitaria2.com/product/luna"),
  );
  if (fields.category !== "CIENCIA") {
    throw new Error("tag values leaked into category: " + JSON.stringify(fields));
  }
});


Deno.test("allows a product description label after a related-products block", () => {
  const excerpt =
    "Reposera para la Playa de 5 Posiciones Cao Pintado 78 " +
    "Hogar Jardin Reposeras Tasas y métodos de pagos Productos recomendados " +
    "20 % OFF Termo Stanley Adventure To-Go 473Ml $135.000 " +
    "28 % OFF Sopladora Dowen Pagio Aspiradora 600W $151.999 " +
    "Calculá tu envío Ingresá tu código postal " +
    "Descripción del producto > Marca: Descansar > Modelo: 50028 " +
    "Características - Caño 7/8 - Pintura poliéster gris plata - 5 posiciones.";
  const fields = extractVisibleProductFieldsFromExcerpt(
    excerpt,
    "Reposera para la Playa de 5 Posiciones Cao Pintado 78",
    new URL("https://tiendamacro.com.ar/products/reposera-para-la-playa"),
  );
  if (fields.brand !== "Descansar") {
    throw new Error("explicit brand in product description was rejected: " + JSON.stringify(fields));
  }
});

Deno.test("continues rejecting related-product labels without a new product-description heading", () => {
  const excerpt =
    "Product Alpha 500ml Products related Brand: OtherBrand SKU: 123";
  const fields = extractVisibleProductFieldsFromExcerpt(
    excerpt,"Product Alpha 500ml",new URL("https://shop.example/product/alpha"),
  );
  if (fields.brand !== "") {
    throw new Error("related-product brand leaked without product-description boundary");
  }
});
