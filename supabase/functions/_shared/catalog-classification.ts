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
