const BRAND_FACET_QUERY_KEYS = new Set([
  "marca",
  "marcas",
  "brand",
  "brands",
  "brand_id",
  "brandid",
  "manufacturer",
  "manufacturer_id",
  "fabricante",
  "maker",
  "vendor",
]);

const PRODUCT_DETAIL_SEGMENTS = new Set([
  "producto",
  "product",
  "products", // Shopify product detail route.
  "item",
  "articulo",
  "p",
  "dp",
  "sku",
]);

/**
 * Recognizes common product-detail URL shapes without treating the Spanish
 * plural catalog route /productos/<category> as a product detail page.
 *
 * /products/<handle> is retained because it is Shopify's standard PDP route.
 */
export function isProductDetailUrl(url: URL): boolean {
  const segments = url.pathname.split("/").filter(Boolean).map((part) => part.toLowerCase());
  const routeMatch = segments.some((segment, index) =>
    PRODUCT_DETAIL_SEGMENTS.has(segment) && Boolean(segments[index + 1])
  );
  const vtexOrMagentoMatch =
    /\/[^/]+\/p\/?$/i.test(url.pathname) ||
    /\/(?:catalog\/)?product\/view(?:\/|$)/i.test(url.pathname);
  const skuSlugMatch = /\/[^/]+-\d+\.html$/i.test(url.pathname);
  const identityQueryMatch = [...url.searchParams.keys()].some((key) =>
    /^(sku|ean|gtin|product_id|id_product)$/i.test(key)
  );
  return routeMatch || vtexOrMagentoMatch || skuSlugMatch || identityQueryMatch;
}

/**
 * Returns the query keys that explicitly identify a brand-filtered listing.
 * Pagination, sorting and ordinary product identifiers are intentionally
 * excluded: these are not sufficient evidence of a brand facet.
 */
export function getBrandFacetKeys(url: URL): string[] {
  const found = new Set<string>();

  for (const key of url.searchParams.keys()) {
    const normalized = key.toLowerCase();
    if (BRAND_FACET_QUERY_KEYS.has(normalized)) found.add(normalized);
  }

  // VTEX often expresses brand filtering through fq=B:<brand>, with map=brand.
  for (const value of url.searchParams.getAll("fq")) {
    if (/^B:/i.test(value.trim())) found.add("fq");
  }
  for (const value of url.searchParams.getAll("map")) {
    if (value.split(",").some((part) => /^(brand|brands|marca|marcas)$/i.test(part.trim()))) {
      found.add("map");
    }
  }

  return [...found].sort();
}
