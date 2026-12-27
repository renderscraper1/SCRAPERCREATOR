// Pure deterministic extraction helpers shared by the Supabase Edge Function and regression tests.
// Network access, persistence, queue handling and AI orchestration remain in index.ts.
type Dict = Record<string, any>;
const MAX_AI_CHARS = 7_000;

function isPrivateIPv4(host: string): boolean {
  const parts = host.split(".").map(Number);
  if (parts.length !== 4 || parts.some((x) => !Number.isInteger(x) || x < 0 || x > 255)) return false;
  const a = parts[0], b = parts[1];
  return a === 0 || a === 10 || a === 127 || a >= 224 ||
    (a === 169 && b === 254) || (a === 172 && b >= 16 && b <= 31) ||
    (a === 192 && b === 168) || (a === 100 && b >= 64 && b <= 127) ||
    (a === 198 && (b === 18 || b === 19));
}

export function validateUrl(input: string, base?: URL): URL {
  let url: URL;
  try { url = base ? new URL(input, base) : new URL(input); }
  catch { throw new Error("invalid_url"); }
  if (url.protocol !== "https:" && url.protocol !== "http:") throw new Error("unsupported_protocol");
  if (url.username || url.password) throw new Error("url_credentials_not_allowed");
  if (url.port && url.port !== "80" && url.port !== "443") throw new Error("nonstandard_port_not_allowed");
  const host = url.hostname.toLowerCase().replace(/^\[|\]$/g, "");
  if (!host || host === "localhost" || host.endsWith(".localhost") ||
      host.endsWith(".local") || host.endsWith(".internal") ||
      host.endsWith(".test") || host.endsWith(".invalid") ||
      host === "metadata.google.internal" || host === "169.254.169.254") {
    throw new Error("private_host_not_allowed");
  }
  if (host.includes(":")) throw new Error("ipv6_literal_not_allowed");
  if (isPrivateIPv4(host)) throw new Error("private_host_not_allowed");
  url.hash = "";
  return url;
}

export function decodeEntities(value: string): string {
  return value
    .replace(/&nbsp;|&#160;/gi, " ")
    .replace(/&amp;/gi, "&")
    .replace(/&quot;/gi, '"')
    .replace(/&#39;|&apos;/gi, "'")
    .replace(/&lt;/gi, "<")
    .replace(/&gt;/gi, ">")
    .replace(/&#x([0-9a-f]+);/gi, (_m, h) => String.fromCharCode(parseInt(h, 16)))
    .replace(/&#(\d+);/g, (_m, n) => String.fromCharCode(parseInt(n, 10)));
}

export function cleanText(value: unknown): string {
  if (value == null) return "";
  if (typeof value === "object") {
    const obj = value as Dict;
    return cleanText(obj.name || obj.value || obj.text || obj.url || obj.contentUrl || obj["@id"] || "");
  }
  return decodeEntities(String(value).replace(/<[^>]*>/g, " "))
    .replace(/\s+/g, " ").trim().slice(0, 500);
}

// Parse only structured price values. Locale separators are normalized, while
// ambiguous ranges are rejected rather than turned into a fabricated amount.
export function parsePriceValue(value: unknown, currency?: unknown): number | null {
  if (typeof value === "number") return Number.isFinite(value) ? value : null;
  if (value == null) return null;
  if (typeof value === "object") {
    const objectValue = value as Dict;
    const nestedValue = firstValue(objectValue, [
      "amount", "value", "price", "currentPrice", "finalPrice",
      "priceAmount", "price_amount",
    ]);
    const nestedCurrency = currency || firstValue(objectValue, [
      "priceCurrency", "currencyCode", "currency",
    ]);
    if (nestedValue == null || typeof nestedValue === "object") return null;
    return parsePriceValue(nestedValue, nestedCurrency);
  }
  const source = String(value).trim().replace(/\u00a0/g, " ");
  if (/[–—]|\bto\b/i.test(source) || /\d\s*-\s*\d/.test(source)) return null;
  let raw = source.replace(/[^\d,.\-]/g, "");
  if (!/\d/.test(raw)) return null;

  const comma = raw.lastIndexOf(",");
  const dot = raw.lastIndexOf(".");
  const threeDecimalCurrencies = new Set(["BHD","IQD","JOD","KWD","LYD","OMR","TND"]);
  const hasThreeMinorUnits = threeDecimalCurrencies.has(String(currency || "").toUpperCase());
  if (comma >= 0 && dot >= 0) {
    raw = comma > dot ? raw.replace(/\./g, "").replace(",", ".") : raw.replace(/,/g, "");
  } else if (comma >= 0 || dot >= 0) {
    const separator = comma >= 0 ? "," : ".";
    const pieces = raw.split(separator);
    if (pieces.length > 2) {
      const fraction = pieces[pieces.length - 1];
      raw = fraction.length > 0 && (fraction.length <= 2 || (fraction.length === 3 && hasThreeMinorUnits))
        ? pieces.slice(0, -1).join("") + "." + fraction
        : pieces.join("");
    } else {
      const fraction = pieces[1] || "";
      raw = fraction.length === 3 && !hasThreeMinorUnits
        ? pieces.join("")
        : pieces[0] + "." + fraction;
    }
  }

  const parsed = Number(raw);
  return Number.isFinite(parsed) ? parsed : null;
}

function attrs(tag: string): Dict {
  const out: Dict = {};
  const re = /([a-zA-Z_:][a-zA-Z0-9_:.-]*)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))/g;
  let match: RegExpExecArray | null;
  while ((match = re.exec(tag))) out[match[1].toLowerCase()] = decodeEntities(match[2] ?? match[3] ?? match[4] ?? "");
  return out;
}

export function validGtin(value: unknown): string {
  const code = String(value ?? "").replace(/\D/g, "");
  if (!/^(?:\d{8}|\d{12}|\d{13}|\d{14})$/.test(code)) return "";
  const check = Number(code.at(-1));
  let sum = 0, weight = 3;
  for (let i = code.length - 2; i >= 0; i--) {
    sum += Number(code[i]) * weight;
    weight = weight === 3 ? 1 : 3;
  }
  return ((10 - (sum % 10)) % 10) === check ? code : "";
}

/**
 * Plan which missing product fields Gemini can actually attempt from this
 * excerpt. EAN is only accepted downstream when the exact valid GTIN literal
 * already occurs in pageExcerpt, so requesting an EAN without that evidence
 * can never fill the field and only consumes tokens.
 */
export function planGeminiEnrichmentFields(
  fields: Record<string, unknown>,
  pageExcerpt: string,
): { missingFields: string[]; skippedFields: string[] } {
  const requested = ["ean", "name", "brand", "category", "subcategory"]
    .filter((key) => !fields[key]);
  const excerpt = String(pageExcerpt || "");
  const candidates = excerpt.match(/(?<!\d)(?:\d{8}|\d{12}|\d{13}|\d{14})(?!\d)/g) || [];
  const hasAcceptedGtinLiteral = candidates.some((candidate) => {
    const valid = validGtin(candidate);
    return Boolean(valid && excerpt.includes(valid));
  });
  const skippedFields = requested.filter((key) => key === "ean" && !hasAcceptedGtinLiteral);
  const missingFields = requested.filter((key) => !skippedFields.includes(key));
  return { missingFields, skippedFields };
}

/**
 * Read a uniquely identifiable GTIN immediately after the current product H1.
 * The short visible window avoids footer/catalog/recommendation identifiers.
 * Checksum is necessary but not sufficient; ambiguity keeps the field empty.
 */
function findUniqueVisibleProductGtinNearHeading(
  html: string,
  beforeWindowChars = 450,
  afterWindowChars = 900,
): { value: string; candidateCount: number } {
  const heading = /<h1\b[^>]*>[\s\S]*?<\/h1\s*>/i.exec(html);
  if (!heading || heading.index == null) return { value: "", candidateCount: 0 };

  // Some storefronts render the GTIN in the previous sibling immediately
  // before H1; others place it immediately after H1. Keep both windows tight
  // so navigation, recommendations and unrelated catalog products stay out.
  const before = html.slice(Math.max(0, heading.index - beforeWindowChars), heading.index);
  const afterStart = heading.index + heading[0].length;
  const after = html.slice(afterStart, afterStart + afterWindowChars);
  const excerpt = visibleText(before + " " + after, beforeWindowChars + afterWindowChars);
  const matches = [...excerpt.matchAll(/(?<!\d)(\d{12}|\d{13}|\d{14})(?!\d)/g)];
  const unique = new Map<string, { value: string; explicit: boolean }>();
  for (const match of matches) {
    const value = validGtin(match[1]);
    if (!value || match.index == null) continue;

    // Explicit ISBN values stay on the existing ISBN path. Labelled EAN/GTIN,
    // barcode and SKU values stay on their existing parsers. This method is
    // only for unlabelled identifiers close to the current product H1.
    const prefix = excerpt.slice(Math.max(0, match.index - 80), match.index);
    const labels = [...prefix.matchAll(
      /\b(ISBN(?:[-\s]?(?:10|13))?|EAN(?:[-\s]?(?:8|12|13|14))?|GTIN(?:[-\s]?(?:8|12|13|14))?|barcode|c[oó]digo\s+de\s+barras|SKU)\s*[:#]?/gi,
    )];
    const label = labels.at(-1)?.[1]?.toLowerCase() || "";
    if (/^isbn/.test(label) || label === "sku") continue;
    const explicit = Boolean(label);

    // Canonicalize GTIN-12/13 with leading zeroes to compare against GTIN-14.
    const canonical = value.padStart(14, "0");
    const prior = unique.get(canonical);
    if (!prior || value.length > prior.value.length) {
      unique.set(canonical, { value, explicit: explicit || Boolean(prior?.explicit) });
    } else if (explicit && !prior.explicit) {
      unique.set(canonical, { value: prior.value, explicit: true });
    }
  }

  if (unique.size !== 1) return { value: "", candidateCount: unique.size };
  const [candidate] = unique.values();
  if (candidate.explicit) return { value: "", candidateCount: 1 };
  return { value: candidate.value, candidateCount: 1 };
}

type VariantLabelledGtin = { variant_label: string; value: string };

function normalizeProductVariantLabel(value: string): string {
  return cleanText(value).normalize("NFD")
    .replace(/[\u0300-\u036f]/g, "")
    .toLocaleLowerCase("es-AR")
    .replace(/[^a-z0-9]+/g, " ")
    .trim()
    .replace(/\s+/g, " ");
}

/**
 * Collect explicit EAN/GTIN values from the bounded current-product text.
 * Generic labels may contain multiple values (ambiguous unless a selected
 * variant maps one of them). Variant-qualified labels retain their option
 * value so the active variant can be resolved without guessing.
 */
function findProductLabelledGtinCandidates(text: string): {
  generic_values: string[];
  variant_values: VariantLabelledGtin[];
} {
  const generic = new Map<string, string>();
  const variants = new Map<string, VariantLabelledGtin>();
  const genericPattern = /\b(?:EAN(?:[-\s]?(?:8|12|13|14))?|GTIN(?:[-\s]?(?:8|12|13|14))?|barcode|código\s+de\s+barras)\s*[:#]?\s*((?:\d{14}|\d{13}|\d{12}|\d{8})(?:[\s,;|/]+(?:\d{14}|\d{13}|\d{12}|\d{8}))*)/gi;
  for (const match of text.matchAll(genericPattern)) {
    const rawValues = match[1] || "";
    for (const raw of rawValues.matchAll(/(?<!\d)(\d{14}|\d{13}|\d{12}|\d{8})(?!\d)/g)) {
      const value = validGtin(raw[1]);
      if (value) generic.set(value.padStart(14, "0"), value);
    }
  }

  const variantPattern = /\b(?:EAN|GTIN|barcode|código\s+de\s+barras)(?:[-\s]?(?:8|12|13|14))?\s+([A-Za-zÀ-ÿ0-9][A-Za-zÀ-ÿ0-9 /_-]{0,31}?)\s*[:#]\s*(\d{14}|\d{13}|\d{12}|\d{8})(?!\d)/gi;
  for (const match of text.matchAll(variantPattern)) {
    const label = cleanText(match[1] || "");
    const value = validGtin(match[2]);
    if (!label || !value) continue;
    const key = normalizeProductVariantLabel(label) + "|" + value.padStart(14, "0");
    variants.set(key, { variant_label: label, value });
  }

  return {
    generic_values: [...generic.values()],
    variant_values: [...variants.values()],
  };
}

/** Read the storefront's explicit currently selected product-option value. */
function findSelectedProductVariantLabel(html: string): string {
  const customValue = /<variant-option-value\b[^>]*>([\s\S]*?)<\/variant-option-value\s*>/i.exec(html);
  if (customValue?.[1]) return cleanText(customValue[1]);

  // Standard Shopify-style option selectors are supported only when their
  // select name/id explicitly identifies a product option or variant.
  const selectedOption = /<select\b(?=[^>]*(?:name|id)\s*=\s*["'][^"']*(?:option|variant|color|colour)[^"']*["'])[^>]*>[\s\S]{0,1800}?<option\b(?=[^>]*\bselected\b)[^>]*>([\s\S]*?)<\/option\s*>/i.exec(html);
  return selectedOption?.[1] ? cleanText(selectedOption[1]) : "";
}

/** Validate ISBN-10 / ISBN-13 and return its equivalent verified GTIN-13. */
export function validIsbn(value: unknown): string {
  const isbn = String(value ?? "").toUpperCase().replace(/[\s-]/g, "");
  if (/^(?:978|979)\d{10}$/.test(isbn)) return validGtin(isbn);

  if (!/^\d{9}[\dX]$/.test(isbn)) return "";
  let isbn10Sum = 0;
  for (let i = 0; i < 9; i++) isbn10Sum += Number(isbn[i]) * (10 - i);
  const isbn10Check = (11 - (isbn10Sum % 11)) % 11;
  const expectedCheck = isbn10Check === 10 ? "X" : String(isbn10Check);
  if (isbn[9] !== expectedCheck) return "";

  const stem = "978" + isbn.slice(0, 9);
  let gtinSum = 0;
  for (let i = 0; i < stem.length; i++) gtinSum += Number(stem[i]) * (i % 2 === 0 ? 1 : 3);
  const gtinCheck = String((10 - (gtinSum % 10)) % 10);
  return validGtin(stem + gtinCheck);
}


export function deriveUrlFallbackData(inputUrl: string): { name: string; ean: string } {
  let url: URL;
  try { url = validateUrl(inputUrl); } catch { return { name: "", ean: "" }; }
  const pathCodes = [...url.pathname.matchAll(/(?:^|[^0-9])(\d{14}|\d{13}|\d{12}|\d{8})(?=$|[^0-9])/g)]
    .map((match) => validGtin(match[1])).filter(Boolean);
  const ean = pathCodes.at(-1) || "";
  const pathSegments = url.pathname.split("/").filter(Boolean);
  let segment = pathSegments.at(-1) || "";
  try { segment = decodeURIComponent(segment); } catch { /* keep raw segment */ }

  // Some stores append an opaque UUID after the human-readable product slug,
  // for example /p/smart-tv-model/<uuid>. Do not turn that identifier into a
  // fabricated product name; use the descriptive segment immediately before it.
  const terminalUuid = /^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i.test(segment) ||
    /^[0-9a-f]{32}$/i.test(segment);
  if (terminalUuid) {
    segment = pathSegments.at(-2) || "";
    try { segment = decodeURIComponent(segment); } catch { /* keep raw segment */ }
  }

  segment = segment.replace(/\.(?:html?|php|aspx?)$/i, "");
  if (ean) segment = segment.replace(new RegExp("[-_]?" + ean + "$", "i"), "");
  segment = segment.replace(/^\d{3,10}[-_]/, "").replace(/^[-_]+|[-_]+$/g, "");
  const words = segment.split(/[-_]+/).filter(Boolean);
  const meaningful = words.filter((word) => /[a-záéíóúñ]/i.test(word));
  const genericOnly = /^(?:product|producto|productos|item|p|default|index)$/i.test(segment);
  const name = meaningful.length >= 2 && !genericOnly
    ? words.map((word) => /^\d/.test(word) ? word : word.charAt(0).toUpperCase() + word.slice(1)).join(" ").slice(0, 220)
    : "";
  return { name, ean };
}

export function firstValue(obj: Dict, keys: string[], depth = 0): unknown {
  if (!obj || typeof obj !== "object" || depth > 7) return undefined;
  for (const key of keys) {
    if (Object.prototype.hasOwnProperty.call(obj, key) && obj[key] != null &&
        (typeof obj[key] !== "object" || Array.isArray(obj[key]))) return obj[key];
  }
  for (const value of Object.values(obj)) {
    if (value && typeof value === "object") {
      if (Array.isArray(value)) {
        for (const item of value) {
          const found = firstValue(item, keys, depth + 1);
          if (found != null) return found;
        }
      } else {
        const found = firstValue(value, keys, depth + 1);
        if (found != null) return found;
      }
    }
  }
  return undefined;
}

export function firstStructuredValue(obj: unknown, keys: string[], depth = 0): unknown {
  if (!obj || typeof obj !== "object" || depth > 8) return undefined;
  if (Array.isArray(obj)) {
    for (const item of obj) {
      const found = firstStructuredValue(item, keys, depth + 1);
      if (found != null) return found;
    }
    return undefined;
  }
  const record = obj as Dict;
  for (const key of keys) {
    if (Object.prototype.hasOwnProperty.call(record, key) && record[key] != null) {
      return record[key];
    }
  }
  for (const child of Object.values(record)) {
    if (child && typeof child === "object") {
      const found = firstStructuredValue(child, keys, depth + 1);
      if (found != null) return found;
    }
  }
  return undefined;
}

export function walk(value: unknown, visit: (obj: Dict) => void, depth = 0, budget = { n: 0 }) {
  if (!value || typeof value !== "object" || depth > 13 || budget.n > 45_000) return;
  budget.n++;
  if (Array.isArray(value)) {
    for (const item of value) walk(item, visit, depth + 1, budget);
    return;
  }
  const obj = value as Dict;
  visit(obj);
  for (const child of Object.values(obj)) walk(child, visit, depth + 1, budget);
}

export function productType(obj: Dict): boolean {
  const types = Array.isArray(obj["@type"]) ? obj["@type"] : [obj["@type"]];
  return types.some((x) => /^(Product|ProductModel|Book)$/i.test(String(x || "").split("/").pop() ?? ""));
}

export function parseScripts(html: string): { jsonLd: unknown[]; states: unknown[]; scriptText: string; scriptChunks: string[] } {
  const jsonLd: unknown[] = [], states: unknown[] = [];
  const scriptChunks: string[] = [];
  const re = /<script\b([^>]*)>([\s\S]*?)<\/script\s*>/gi;
  let match: RegExpExecArray | null;
  while ((match = re.exec(html))) {
    const at = attrs(match[1]);
    const body = match[2];
    const type = String(at.type || "").toLowerCase();
    const id = String(at.id || "").toLowerCase();
    if (body.length > 1_000_000) continue;
    if (/ean|gtin|barcode|product|isbn/i.test(body.slice(0, 4000))) scriptChunks.push(body.slice(0, 250_000));
    if (type.includes("ld+json") || /application\/ld\+json/i.test(match[1])) {
      try { jsonLd.push(JSON.parse(body.trim())); } catch { /* malformed JSON-LD is ignored */ }
    } else if (type.includes("application/json") || /__next_data__|__nuxt__|product|initial-state|preloaded-state|apollo/i.test(id)) {
      try { states.push(JSON.parse(body.trim())); } catch { /* non-JSON script ignored */ }
    }
  }
  return { jsonLd, states, scriptText: scriptChunks.join("\n"), scriptChunks };
}

/** Normalize words used to correlate a script identifier with the current PDP. */
function normalizedProductContext(value: string): string {
  return decodeEntities(value).normalize("NFD")
    .replace(/[\u0300-\u036f]/g, "")
    .replace(/[^\p{L}\p{N}]+/gu, " ")
    .toLowerCase().trim();
}

/**
 * Return enclosing JavaScript object contexts for an identifier. The nearest
 * object is considered first; parent objects are also checked for variants
 * nested beneath a product object.
 */
function enclosingObjectContexts(source: string, position: number): string[] {
  const stack: number[] = [];
  let quote = "";
  let escaped = false;
  let lineComment = false;
  let blockComment = false;

  for (let i = 0; i < position; i++) {
    const ch = source[i], next = source[i + 1];
    if (lineComment) {
      if (ch === "\n") lineComment = false;
      continue;
    }
    if (blockComment) {
      if (ch === "*" && next === "/") { blockComment = false; i++; }
      continue;
    }
    if (quote) {
      if (escaped) escaped = false;
      else if (ch === "\\") escaped = true;
      else if (ch === quote) quote = "";
      continue;
    }
    if (ch === "/" && next === "/") { lineComment = true; i++; continue; }
    if (ch === "/" && next === "*") { blockComment = true; i++; continue; }
    if (ch === "'" || ch === '"' || ch === "`") { quote = ch; continue; }
    if (ch === "{") stack.push(i);
    else if (ch === "}") stack.pop();
  }

  const contexts: string[] = [];
  for (const openAt of stack.slice(-4).reverse()) {
    let depth = 0, stringQuote = "", stringEscape = false;
    let line = false, block = false;
    for (let i = openAt; i < source.length; i++) {
      const ch = source[i], next = source[i + 1];
      if (line) { if (ch === "\n") line = false; continue; }
      if (block) { if (ch === "*" && next === "/") { block = false; i++; } continue; }
      if (stringQuote) {
        if (stringEscape) stringEscape = false;
        else if (ch === "\\") stringEscape = true;
        else if (ch === stringQuote) stringQuote = "";
        continue;
      }
      if (ch === "/" && next === "/") { line = true; i++; continue; }
      if (ch === "/" && next === "*") { block = true; i++; continue; }
      if (ch === "'" || ch === '"' || ch === "`") { stringQuote = ch; continue; }
      if (ch === "{") depth++;
      else if (ch === "}" && --depth === 0) {
        if (i >= position) contexts.push(source.slice(openAt, i + 1));
        break;
      }
    }
  }
  return contexts;
}

function productVariantTokens(value: string): string[] {
  const normalized = normalizedProductContext(value)
    .replace(/(\d)([a-z])/g, "$1 $2")
    .replace(/([a-z])(\d)/g, "$1 $2");
  const tokens = normalized.split(/\s+/).filter(Boolean);
  const aliases: Record<string, string> = {
    gr: "g", gramo: "g", gramos: "g",
    lt: "l", litro: "l", litros: "l",
    cc: "ml",
    mililitro: "ml", mililitros: "ml",
  };
  const units = new Set(["g","kg","mg","ml","l","cm","mm","gb","tb","w","kw"]);
  const variants: string[] = [];
  for (let index = 0; index < tokens.length; index++) {
    if (!/^\d+$/.test(tokens[index])) continue;
    const rawUnit = tokens[index + 1] || "";
    const unit = aliases[rawUnit] || rawUnit;
    variants.push(tokens[index] + (units.has(unit) ? unit : ""));
  }
  return variants;
}

function productNameMatchesContext(productName: string, context: string): boolean {
  const target = normalizedProductContext(productName);
  const normalizedContext = normalizedProductContext(context);
  if (!target || !normalizedContext) return false;

  // A named product object must agree on numeric variant markers (size,
  // capacity, model, pack count). A broad token overlap must never associate
  // a GTIN for 200 ml with a page for the 150 ml variant.
  const targetVariants = productVariantTokens(productName);
  const contextVariants = new Set(productVariantTokens(context));
  if (targetVariants.some((variant) => !contextVariants.has(variant))) return false;
  if (normalizedContext.includes(target)) return true;

  const stopWords = new Set([
    "de","del","la","las","el","los","y","con","para","por","en","un","una","the","and","of",
  ]);
  const tokens = target.split(" ").filter((token) => token.length > 2 && !stopWords.has(token));
  if (tokens.length < 2) return normalizedContext === target;
  const contextTokens = new Set(normalizedContext.split(" "));
  const matches = tokens.filter((token) => contextTokens.has(token)).length;
  // Script identifiers are high-impact identity fields. Require a strong
  // product-name overlap instead of accepting a 60% match across sibling SKUs.
  const required = Math.min(tokens.length, Math.max(2, Math.ceil(tokens.length * 0.9)));
  return matches >= required;
}

/**
 * Read an explicit product-name field from the nearest enclosing object.
 * A broad parent may contain both the current PDP and unrelated recommendations;
 * a child with its own different name must not inherit the parent's match.
 */
function firstExplicitProductName(context: string): string {
  const match = /(?:^|[,{]\s*)(?:"|')?(?:name|title|productName|product_name|displayName|display_name)(?:"|')?\s*:\s*(?:"([^"]*)"|'([^']*)')/i.exec(context);
  return cleanText(match?.[1] ?? match?.[2] ?? "");
}

/**
 * Inspect enclosing objects from nearest to farthest. The first object with
 * an explicit name owns the GTIN decision. Unnamed wrappers may inherit the
 * parent name only when no competing identifiers make the collection ambiguous.
 */
function isChildOfMultiIdentifierCollection(child: string, parent: string): boolean {
  const childAt = parent.lastIndexOf(child);
  if (childAt < 0) return false;
  const prefix = parent.slice(0, childAt);
  const collectionMarkers = [
    ...prefix.matchAll(/["']?(?:variants?|options?|offers?|recommendations?|related[_ ]?products?|items|products)["']?\s*[:=]\s*\[/gi),
  ];
  const collection = collectionMarkers.at(-1);
  if (!collection || collection.index == null) return false;

  // If multiple GTIN-like fields exist under a named parent's variant/list
  // collection, a nameless child cannot be mapped to the currently selected
  // variant. Do not inherit the parent's product name for an arbitrary child.
  const collectionContent = parent.slice(collection.index);
  const identifierKeys = collectionContent.match(
    /\b(?:isbn(?:10|13)?|gtin(?:8|12|13|14)?|ean(?:8|12|13|14)?|barcode|bar_code)\b\s*[:=]/gi,
  ) || [];
  return identifierKeys.length > 1;
}

function scriptIdentifierMatchesCurrentProduct(
  productName: string,
  contexts: string[],
): boolean {
  for (let index = 0; index < contexts.length; index++) {
    const explicitName = firstExplicitProductName(contexts[index]);
    if (!explicitName) continue;
    if (index > 0 && isChildOfMultiIdentifierCollection(contexts[index - 1], contexts[index])) {
      return false;
    }
    return productNameMatchesContext(productName, explicitName);
  }
  return false;
}

/**
 * Script variables are accepted only when the identifier lives inside an
 * object that also names the page's current product. A checksum alone is not
 * enough: catalog widgets and recommendations can contain valid GTINs for
 * unrelated products.
 */
function findScopedScriptIdentifier(
  scriptChunks: string[],
  productName: string,
): { value: string; isIsbn: boolean } | null {
  if (!productName.trim()) return null;
  const keyed = /\b(isbn(?:10|13)?|gtin(?:8|12|13|14)?|ean(?:8|12|13|14)?|barcode|bar_code)\s*["']?\s*[:=]\s*["']?([0-9Xx][0-9Xx\s-]{8,16}[0-9Xx]|\d{14}|\d{13}|\d{12}|\d{8})(?!\d)/gi;

  for (const chunk of scriptChunks) {
    keyed.lastIndex = 0;
    let match: RegExpExecArray | null;
    while ((match = keyed.exec(chunk))) {
      const fieldName = match[1].toLowerCase();
      const isIsbn = /^isbn/i.test(fieldName);
      const value = isIsbn ? validIsbn(match[2]) : validGtin(match[2]);
      if (!value) continue;

      // Short numeric values under a generic "ean"/"gtin" key are commonly
      // seller SKUs. Require an explicit EAN-8/GTIN-8 field name or a dedicated
      // barcode key instead of trusting checksum validity alone.
      const digitLength = String(value).replace(/\D/g, "").length;
      if (digitLength === 8 && (fieldName === "ean" || fieldName === "gtin")) continue;

      const contexts = enclosingObjectContexts(chunk, match.index);
      if (scriptIdentifierMatchesCurrentProduct(productName, contexts)) {
        return { value, isIsbn };
      }
    }
  }
  return null;
}

export function fromProductObject(obj: Dict): Dict {
  const offer = obj.offers || obj.offer || obj.priceSpecification || obj.price_specification || {};
  const image = Array.isArray(obj.image) ? obj.image[0] : obj.image;
  const directBrand = obj.brand || obj.manufacturer || obj.vendor;
  const publisher = obj.publisher || obj.publisherName || obj.publisher_name || obj.imprint;
  const brand = directBrand || publisher;
  const brandMethod = directBrand ? "json_ld_or_embedded_product" : publisher ? "json_ld_publisher" : "";
  const identifiers = Array.isArray(obj.identifier) ? obj.identifier : [obj.identifier];
  let identifier = "";
  let identifierIsbn = false;
  for (const item of identifiers) {
    if (item && typeof item === "object") {
      const identifierType = String(item.propertyID || item.name || item.type || "");
      if (/gtin|ean|barcode/i.test(identifierType)) {
        identifier = cleanText((item as Dict).value);
        identifierIsbn = false;
        break;
      }
      if (/isbn/i.test(identifierType)) {
        identifier = cleanText((item as Dict).value);
        identifierIsbn = true;
        break;
      }
    }
  }
  const rawGtin = firstValue(obj, ["gtin13","gtin12","gtin14","gtin8","ean13","ean","barcode","bar_code"]);
  const rawIsbn = firstValue(obj, ["isbn","isbn13","isbn_13","isbn10","isbn_10"]);
  const validGtinValue = validGtin(rawGtin) || (identifier && !identifierIsbn ? validGtin(identifier) : "");
  const validIsbnValue = validIsbn(rawIsbn) || (identifierIsbn ? validIsbn(identifier) : "");
  const ean = validGtinValue || validIsbnValue;
  const eanMethod = validIsbnValue && !validGtinValue ? "json_ld_isbn" : "json_ld_or_embedded_product";
  const priceKeys = [
    "price", "priceAmount", "price_amount", "finalPrice", "final_price",
    "currentPrice", "current_price", "salePrice", "sellingPrice",
    "lowPrice", "unitPrice", "unit_price", "regularPrice", "regular_price",
    "priceValue", "price_value",
  ];
  const price = firstStructuredValue(offer, priceKeys) ?? firstStructuredValue(obj, priceKeys);
  const currency = firstValue(offer, ["priceCurrency","currencyCode","currency"]) ??
    firstValue(obj, ["priceCurrency","currencyCode","currency"]);
  return {
    ean,
    ean_method: ean ? eanMethod : "",
    name: cleanText(obj.name || obj.productName || obj.product_name || obj.title),
    brand: cleanText(brand),
    brand_method: brandMethod,
    category: cleanText(obj.category || obj.productType || obj.product_type),
    image_url: cleanText(image),
    price: parsePriceValue(price, currency),
    currency: cleanText(currency),
  };
}

export function extractMeta(html: string): Dict {
  const meta: Dict = {};
  const re = /<(?:meta|link)\b[^>]*>/gi;
  let match: RegExpExecArray | null;
  while ((match = re.exec(html))) {
    const a = attrs(match[0]);
    const key = String(a.property || a.name || a.itemprop || a.rel || "").toLowerCase();
    const value = a.content || a.href || a.value || "";
    if (key && value) meta[key] = decodeEntities(value).trim();
  }
  return meta;
}

export function extractItemprops(html: string): Dict {
  const out: Dict = {};
  const re = /<(meta|span|div|link|data|input)\b([^>]*?)>(?:([\s\S]*?)<\/\1\s*>)?/gi;
  let match: RegExpExecArray | null;
  while ((match = re.exec(html))) {
    const a = attrs(match[2] || "");
    const key = String(a.itemprop || "").toLowerCase();
    if (!key) continue;
    const value = a.content || a.value || a.href || cleanText(match[3] || "");
    if (value) out[key] = value;
  }
  return out;
}

export function breadcrumbPath(value: unknown, pageUrl?: URL, productName = ""): string[] {
  const found: Array<{ name: string; itemUrl: string }> = [];
  walk(value, (obj) => {
    if (!String(obj["@type"] || "").endsWith("ListItem")) return;
    const item = obj.item;
    const name = cleanText(obj.name || (item && typeof item === "object" ? item.name : ""));
    const itemUrl = typeof item === "string" ? item :
      cleanText(item && typeof item === "object" ? (item["@id"] || item.url || item["@id"]?.["@id"]) : "");
    if (name && !found.some((entry) => entry.name === name && entry.itemUrl === itemUrl)) {
      found.push({ name, itemUrl });
    }
  });

  const normalizeLabel = (value: string) => value.normalize("NFD")
    .replace(/[\u0300-\u036f]/g, "").replace(/[^a-z0-9]+/gi, " ").trim().toLowerCase();
  const normalizeUrl = (value: string): string => {
    try {
      const url = new URL(value, pageUrl);
      url.hash = "";
      url.search = "";
      url.hostname = url.hostname.toLowerCase().replace(/^www\./, "");
      url.pathname = url.pathname.replace(/\/+$/, "") || "/";
      return url.origin + url.pathname;
    } catch { return ""; }
  };

  // Product detail pages often append the product itself as the final
  // BreadcrumbList item. Remove that node instead of treating its title as a
  // subcategory. URL comparison is preferred; normalized title is fallback.
  if (found.length) {
    const last = found[found.length - 1];
    const lastUrl = last.itemUrl ? normalizeUrl(last.itemUrl) : "";
    const currentUrl = pageUrl ? normalizeUrl(pageUrl.toString()) : "";
    const normalizedProduct = normalizeLabel(productName);
    const normalizedLast = normalizeLabel(last.name);
    const sameProductTitle = normalizedProduct && normalizedLast &&
      (normalizedLast === normalizedProduct ||
       normalizedLast.startsWith(normalizedProduct + " ") ||
       normalizedProduct.startsWith(normalizedLast + " "));
    if ((lastUrl && currentUrl && lastUrl === currentUrl) || sameProductTitle) found.pop();
  }

  const ignored = /^(home|inicio|principal|portada|productos?|products?|product detail|detalle de producto|ficha de producto)$/i;
  const result: string[] = [];
  for (const entry of found) {
    const label = entry.name.trim();
    if (!label || ignored.test(label) || result.some((x) => normalizeLabel(x) === normalizeLabel(label))) continue;
    result.push(label);
  }
  return result;
}

function htmlBreadcrumbPath(html: string, pageUrl: URL, productName = ""): string[] {
  const breadcrumbAnchors = new Set<number>();
  const stack: Array<{ tag: string; marked: boolean }> = [];
  const voidTags = new Set([
    "area","base","br","col","embed","hr","img","input","link","meta","param","source","track","wbr",
  ]);
  // Preserve source offsets while excluding comments and inert/script content
  // from structural scanning; HTML-looking strings inside JavaScript are not DOM.
  const structuralHtml = html.replace(
    /<!--[\s\S]*?-->|<(script|style|template)\b[\s\S]*?<\/\1\s*>/gi,
    (ignored) => " ".repeat(ignored.length),
  );
  const tagPattern = /<\/?([a-z][a-z0-9:-]*)\b([^>]*)>/gi;
  let tagMatch: RegExpExecArray | null;

  // Recognize explicit breadcrumb containers and links, including VTEX's
  // vtex-breadcrumb-* classes. Ordinary navigation menus are not breadcrumbs.
  while ((tagMatch = tagPattern.exec(structuralHtml))) {
    const tag = tagMatch[1].toLowerCase();
    const rawTag = tagMatch[0];
    if (rawTag.startsWith("</")) {
      for (let i = stack.length - 1; i >= 0; i--) {
        if (stack[i].tag === tag) {
          stack.length = i;
          break;
        }
      }
      continue;
    }

    const attributes = attrs(tagMatch[2] || "");
    const markerText = [
      attributes.class,
      attributes["aria-label"],
      attributes.itemtype,
      attributes.itemprop,
      attributes["data-testid"],
      attributes["data-test"],
    ].filter(Boolean).join(" ");
    const ownBreadcrumbMarker =
      /bread[\s_-]?crumb|crumb/i.test(markerText) ||
      /schema\.org\/BreadcrumbList/i.test(markerText);
    const inBreadcrumb = ownBreadcrumbMarker || stack.some((entry) => entry.marked);

    if (tag === "a" && inBreadcrumb) breadcrumbAnchors.add(tagMatch.index);
    if (!voidTags.has(tag) && !/\/\s*>$/.test(rawTag)) {
      stack.push({ tag, marked: inBreadcrumb });
    }
  }

  const normalizeUrl = (value: string): string => {
    try {
      const url = new URL(value, pageUrl);
      const host = url.hostname.toLowerCase().replace(/^www\./, "");
      const pageHost = pageUrl.hostname.toLowerCase().replace(/^www\./, "");
      if (host !== pageHost) return "";
      url.hash = "";
      url.search = "";
      url.hostname = host;
      url.pathname = url.pathname.replace(/\/+$/, "") || "/";
      return url.origin + url.pathname;
    } catch {
      return "";
    }
  };
  const normalizeLabel = (value: string) => value.normalize("NFD")
    .replace(/[\u0300-\u036f]/g, "")
    .replace(/[^a-z0-9]+/gi, " ")
    .trim()
    .toLowerCase();

  const currentUrl = normalizeUrl(pageUrl.toString());
  const normalizedProduct = normalizeLabel(productName);
  const ignored = /^(home|inicio|principal|portada|productos?|products?|product detail|detalle de producto|ficha de producto)$/i;
  const found: Array<{ name: string; url: string }> = [];
  const anchorPattern = /<a\b([^>]*)>([\s\S]*?)<\/a\s*>/gi;
  let anchorMatch: RegExpExecArray | null;

  while ((anchorMatch = anchorPattern.exec(html))) {
    if (!breadcrumbAnchors.has(anchorMatch.index)) continue;
    const attributes = attrs(anchorMatch[1] || "");
    const href = String(attributes.href || "").trim();
    if (!href || /^(?:javascript:|mailto:|tel:|data:)/i.test(href)) continue;
    const url = normalizeUrl(href);
    if (!url) continue;
    const name = cleanText(anchorMatch[2] || attributes["aria-label"] || attributes.title || "");
    if (!name || ignored.test(name)) continue;

    const normalizedName = normalizeLabel(name);
    if ((currentUrl && url === currentUrl) ||
        (normalizedProduct && normalizedName &&
          (normalizedName === normalizedProduct ||
           normalizedName.startsWith(normalizedProduct + " ") ||
           normalizedProduct.startsWith(normalizedName + " ")))) {
      continue;
    }
    if (!found.some((entry) =>
      normalizeLabel(entry.name) === normalizedName || entry.url === url
    )) {
      found.push({ name, url });
    }
    if (found.length >= 12) break;
  }

  return found.map((entry) => entry.name);
}

export function splitCategory(value: string): { category: string; subcategory: string } {
  // Category metadata commonly uses a pipe or breadcrumb glyph between levels.
  // Treat each separator independently; "\\|»" would only match the pair "|»".
  const parts = value.split(/\s*(?:>|\/|\||»|›|→)\s*/).map((x) => x.trim()).filter(Boolean);
  if (parts.length >= 2) return { category: parts.at(-2) || "", subcategory: parts.at(-1) || "" };
  return { category: parts[0] || "", subcategory: "" };
}


function normalizedQualityLabel(value: unknown): string {
  return cleanText(value).normalize("NFD").replace(/[\u0300-\u036f]/g, "")
    .toLocaleLowerCase("es-AR").replace(/[’'"]/g, "")
    .replace(/[^a-z0-9]+/g, " ").trim().replace(/\s+/g, " ");
}

const REJECTED_CATEGORY_LABELS = new Set([
  "home", "inicio", "principal", "portada", "productos", "producto", "products", "product",
  "product detail", "detalle de producto", "ficha de producto", "catalogo", "catalog",
  "collections", "collection", "all", "todos", "todo", "all products", "nuevo", "new",
  "novedades", "new arrivals", "ofertas", "oferta", "promociones", "promocion",
  "descuentos", "descuento", "sale", "sales", "clearance", "black friday", "cyber monday",
  "navidad", "navidena", "navideno", "christmas", "holiday", "holidays", "halloween",
  "temporada", "sin categoria", "uncategorized", "default", "default category",
  "categorias", "categories", "marcas", "brands",
]);

/** Reject navigation, campaign and placeholder labels before they become product taxonomy. */
export function isUsableProductCategory(value: unknown): boolean {
  const label = normalizedQualityLabel(value);
  if (label.length < 2 || label.length > 120) return false;
  if (REJECTED_CATEGORY_LABELS.has(label)) return false;
  if (/\b(?:oferta|ofertas|promocion|promociones|descuento|descuentos|clearance|black friday|cyber monday)\b/.test(label)) return false;
  if (/\b(?:navidad|navidena|navideno|christmas|holiday|holidays|halloween)(?: \s+\d{4})?\b/.test(label)) return false;
  return true;
}

/**
 * A missing subcategory is not a data gap when a validated catalogue entry
 * explicitly exposes only one category level. The category must be tied to a
 * real category row/URL and must agree with any category already extracted
 * from the product page. Hierarchical, mismatched, or unverified contexts are
 * never treated as "not applicable".
 */
export function isSingleLevelCatalogCategoryContext(
  context: unknown,
  selectedCategory: unknown,
): boolean {
  if (!context || typeof context !== "object" || Array.isArray(context)) return false;
  const value = context as Record<string, unknown>;
  if (!cleanText(value.category_id) || !cleanText(value.category_url)) return false;

  const source = cleanText(value.breadcrumb_source) || "validated_catalog_listing";
  if (!new Set([
    "html_breadcrumbs",
    "category_url_path",
    "validated_catalog_listing",
    "schema_breadcrumbs",
  ]).has(source)) return false;

  const path = Array.isArray(value.breadcrumb_path)
    ? value.breadcrumb_path.map(cleanText).filter(Boolean).slice(-6)
    : [];
  if (path.length !== 1 || !isUsableProductCategory(path[0])) return false;

  const selected = cleanText(selectedCategory);
  return !selected || normalizedQualityLabel(selected) === normalizedQualityLabel(path[0]);
}

/** Reject placeholders and obvious retailer identity values masquerading as product brands. */
export function isUsableProductBrand(value: unknown, baseUrl?: URL): boolean {
  const label = normalizedQualityLabel(value);
  if (label.length < 2 || label.length > 80) return false;
  if (new Set(["sin marca", "no brand", "unknown", "desconocido", "generic", "generico", "default", "n a", "na", "marca", "brand"]).has(label)) return false;
  if (/^(?:filtrar por|filter by|ordenar por|sort by)\b/.test(label)) return false;
  if (baseUrl) {
    const hostRoot = normalizedQualityLabel(baseUrl.hostname.split(".")[0]).replace(/ /g, "");
    const brandRoot = label.replace(/ /g, "");
    const retailerMarker = /(?:supermercado|supermarket|market|retail|store|shop|tienda|distribuidora|mayorista|farmacia|libreria|online|outlet|bazar)$/i;
    if (brandRoot === hostRoot && retailerMarker.test(brandRoot)) return false;
  }
  return true;
}



const PRODUCT_EXCERPT_STOP_LABELS = [
  "sku", "ean", "gtin", "isbn", "codigo(?:\\s+de\\s+barras?)?", "c[oó]digo(?:\\s+de\\s+barras?)?",
  "categor[ií]as?", "category", "subcategor[ií]a", "subcategory", "marca", "brand", "fabricante",
  "manufacturer", "vendor", "precio", "price", "tipo(?:\\s+de\\s+producto)?", "modelo",
  "condici[oó]n(?:\\s+del\\s+(?:[ií]tem|art[ií]culo))?", "formato(?:\\s+de\\s+venta)?",
  "contenido(?:\\s+neto)?", "volumen(?:\\s+de\\s+la\\s+unidad)?", "etiquetas?", "es\\s+a\\s+prueba\\s+de\\s+agua",
  "peso", "altura", "largo", "ancho", "color", "disponibilidad", "stock", "uso", "referencia",
  "estado", "weight", "ean13", "volumen", "cantidad", "presentaci[oó]n", "garant[ií]a",
].join("|");

const PRODUCT_EXCERPT_STOP_HEADINGS = [
  "valoraciones", "reviews", "descripci[oó]n", "description", "especificaciones",
  "specifications", "beneficios", "productos relacionados", "productos recomendados",
  "related products", "products related", "also you may like",
  "tambien te puede interesar", "también te puede interesar", "te puede interesar",
].join("|");

const PRODUCT_EXCERPT_RELATED_BOUNDARY =
  /\b(?:productos relacionados|productos recomendados|related products|products related|also you may like|tambien te puede interesar|también te puede interesar|te puede interesar)\b/i;

function visibleExcerptLabelValues(
  source: string,
  productName: string,
  labelPattern: string,
  maxLength: number,
): string[] {
  const values = new Map<string, string>();
  const regex = new RegExp(
    "(?:^|\\s)(?:" + labelPattern + ")\\s*[:#]\\s*(.{1," + maxLength + "}?)" +
    "(?=\\s+(?:[-–—|>»›→]\\s*)?(?:(?:" + PRODUCT_EXCERPT_STOP_LABELS + ")\\b\\s*[:#]|(?:" + PRODUCT_EXCERPT_STOP_HEADINGS + ")\\b)|\\s+[$€£]\\s*\\d|$)",
    "gi",
  );
  const lowerSource = source.toLocaleLowerCase("es-AR");
  const lowerName = productName.toLocaleLowerCase("es-AR");
  let match: RegExpExecArray | null;
  while ((match = regex.exec(source)) !== null) {
    const markerIndex = match.index ?? 0;
    const titleIndex = lowerSource.lastIndexOf(lowerName, markerIndex);
    if (titleIndex < 0 || markerIndex - titleIndex > 3_500) continue;
    const productContext = source.slice(titleIndex, markerIndex);
    const relatedBoundary = PRODUCT_EXCERPT_RELATED_BOUNDARY.exec(productContext);
    if (relatedBoundary) {
      const afterRelatedSection = productContext.slice(
        relatedBoundary.index + relatedBoundary[0].length,
      );
      // Some product excerpts place recommendations before the long-form
      // description. A subsequent explicit product-description heading safely
      // re-establishes the current product scope; without it, keep failing closed.
      if (!/(?:descripci[oó]n\\s+del\\s+producto|product\\s+description|product\\s+details)/i.test(afterRelatedSection)) {
        continue;
      }
    }
    const candidate = cleanText(match[1]).replace(/[,:;|>»›→]+$/g, "").trim();
    if (!candidate || candidate.length > maxLength) continue;
    values.set(normalizedQualityLabel(candidate), candidate);
  }
  return [...values.values()];
}

/**
 * Recover only explicitly labelled product attributes from the persisted,
 * bounded visible-text excerpt. A nearby exact product-name anchor is required
 * so navigation and recommendation labels elsewhere on the page are ignored.
 * Values pass the same quality gates as HTML extraction. This never infers
 * fields from URLs, retailer names, or neighbouring products.
 */
export function extractVisibleProductFieldsFromExcerpt(
  pageExcerpt: string,
  productName: string,
  baseUrl?: URL,
): { brand: string; category: string; subcategory: string } {
  const result = { brand: "", category: "", subcategory: "" };
  const source = String(pageExcerpt || "").replace(/\s+/g, " ").trim().slice(0, 7_000);
  const name = cleanText(productName);
  if (source.length < 8 || name.length < 4) return result;
  if (!source.toLocaleLowerCase("es-AR").includes(name.toLocaleLowerCase("es-AR"))) return result;

  const brands = visibleExcerptLabelValues(
    source, name, "marca|brand|fabricante|manufacturer|vendor", 100,
  );
  if (brands.length === 1 && isUsableProductBrand(brands[0], baseUrl)) {
    result.brand = brands[0];
  }

  const categories = visibleExcerptLabelValues(
    source, name, "categor[ií]a|category", 120,
  );
  if (categories.length === 1) {
    const split = splitCategory(categories[0]);
    if (isUsableProductCategory(split.category)) {
      result.category = split.category;
      if (split.subcategory && isUsableProductCategory(split.subcategory)) {
        result.subcategory = split.subcategory;
      }
    }
  }

  const subcategories = visibleExcerptLabelValues(
    source, name, "subcategor[ií]a|subcategory", 100,
  );
  if (!result.subcategory && subcategories.length === 1 && isUsableProductCategory(subcategories[0])) {
    result.subcategory = subcategories[0];
  }
  return result;
}


export function detectPlatform(html: string, headers: Headers, profilePlatform?: string): string {
  const source = html.slice(0, 1_500_000).toLowerCase();
  const server = (headers.get("server") || "").toLowerCase();
  if (/cdn\.shopify\.com|shopify-section|shopify\.theme|myshopify\.com/.test(source)) return "Shopify";
  if (/woocommerce|wc-ajax|wp-content\/plugins\/woocommerce/.test(source)) return "WooCommerce";
  if (/prestashop|prestashop_static|ps_shoppingcart/.test(source)) return "PrestaShop";
  if (/magento|mage\/|data-mage-init|catalog_product_view/.test(source)) return "Magento";
  if (/vtex|vtexassets|vtex\.com\.br|__state__|productclusterid/.test(source)) return "VTEX";
  if (/tiendanube|nuvemshop|dcdn\.com|tiendanube\.com/.test(source)) return "Tienda Nube";
  if (/__next_data__|next\/static|nextjs/.test(source)) return "Next.js / React";
  if (/__nuxt__|nuxt\/|data-n-head/.test(source)) return "Nuxt / Vue";
  if (/bigcommerce|cdn11\.bigcommerce/.test(source)) return "BigCommerce";
  if (/opencart|catalog\/view\/theme/.test(source)) return "OpenCart";
  if (profilePlatform) return profilePlatform;
  if (/cloudflare|nginx|apache/.test(server)) return "A medida / Otro";
  return "A medida / Otro";
}

export function isStrategyShadowSample(url: string): boolean {
  const hash = [...String(url || "")].reduce(
    (value, character) => (Math.imul(value ^ character.charCodeAt(0), 16777619) >>> 0),
    2166136261,
  );
  return hash % 4 === 3;
}

export function extractData(
  html: string,
  baseUrl: URL,
  options: { forceStrategyShadow?: boolean } = {},
): { fields: Dict; evidence: Dict; platformHints: Dict } {
  const { jsonLd, states, scriptText, scriptChunks } = parseScripts(html);
  const meta = extractMeta(html);
  const itemprops = extractItemprops(html);
  const products: Dict[] = [];
  const allJson = [...jsonLd, ...states];

  for (const root of jsonLd) {
    walk(root, (obj) => { if (productType(obj)) products.push(obj); });
  }
  for (const root of states) {
    walk(root, (obj) => {
      const hasName = Boolean(obj.name || obj.productName || obj.product_name || obj.title);
      const identifier = firstValue(obj, [
        "gtin13","gtin12","gtin14","gtin8","ean13","ean","barcode","bar_code",
        "isbn","isbn13","isbn_13","isbn10","isbn_10",
        "sku","productId","productID","product_id","productCode",
      ]);
      const priceSignal = firstStructuredValue(obj, [
        "price","priceAmount","price_amount","finalPrice","final_price",
        "currentPrice","current_price","salePrice","sellingPrice","lowPrice",
        "unitPrice","unit_price","regularPrice","regular_price",
      ]);
      const offerSignal = Boolean(obj.offers || obj.offer || obj.priceSpecification || obj.price_specification);
      const variantSignal = Boolean(obj.variants || obj.productVariants || obj.product_variants);
      // Embedded product states frequently omit GTIN. Accept them only when a
      // product name is accompanied by pricing, an offer, a SKU/product ID,
      // or an explicit variant collection; never scrape generic page text.
      if (hasName && (identifier || priceSignal != null || offerSignal || variantSignal)) {
        products.push(obj);
      }
    });
  }

  const fields: Dict = {
    ean: "", name: "", brand: "", category: "", subcategory: "",
    image_url: "", price: null, currency: "",
  };
  const evidence: Dict = {};
  const qualityRejections: Array<{field:string;value:string;method:string;reason:string}> = [];
  const rejectQuality = (field:string, value:unknown, reason:string, methodOverride?:string) => {
    const cleanValue = cleanText(value);
    if (!cleanValue) return;
    qualityRejections.push({field,value:cleanValue.slice(0,120),
      method:methodOverride||String(evidence[field]?.method||"unknown"),reason});
  };
  for (const product of products) {
    const mapped = fromProductObject(product);
    for (const key of ["ean","name","brand","category","image_url","price","currency"]) {
      if ((fields[key] == null || fields[key] === "") && mapped[key] != null && mapped[key] !== "") {
        fields[key] = mapped[key];
        const method = key === "ean" ? mapped.ean_method : key === "brand" ? mapped.brand_method : "";
        evidence[key] = { method: method || "json_ld_or_embedded_product", confidence: key === "brand" && method === "json_ld_publisher" ? 0.87 : 0.98 };
      }
    }
    if (fields.category && !fields.subcategory) {
      const split = splitCategory(fields.category);
      fields.category = split.category;
      fields.subcategory = split.subcategory;
      // Keep field-level provenance when one structured category value contains
      // both hierarchy levels, so future per-store learning sees the subcategory.
      if (split.subcategory && evidence.category && !evidence.subcategory) {
        evidence.subcategory = { ...evidence.category };
      }
    }
  }

  // Structured data is useful, but category and brand values still need semantic checks.
  if (fields.brand && !isUsableProductBrand(fields.brand, baseUrl)) {
    rejectQuality("brand",fields.brand,"retailer_or_placeholder_brand");
    fields.brand = "";
    delete evidence.brand;
  }
  for (const key of ["category","subcategory"]) {
    if (fields[key] && !isUsableProductCategory(fields[key])) {
      rejectQuality(key,fields[key],"navigation_or_campaign_category");
      fields[key] = "";
      delete evidence[key];
    }
  }

  const metaEanKeys = ["product:gtin13","product:gtin","product:ean","gtin13","gtin","ean","barcode","itemprop:gtin13","itemprop:gtin8","itemprop:gtin12","itemprop:gtin14"];
  for (const key of metaEanKeys) {
    const ean = validGtin(meta[key] || itemprops[key.replace(/^itemprop:/,"")]);
    if (ean && !fields.ean) {
      fields.ean = ean;
      evidence.ean = { method: "product_meta_identifier", confidence: 0.96 };
      break;
    }
  }
  const propEan = validGtin(itemprops.gtin13 || itemprops.gtin12 || itemprops.gtin14 || itemprops.gtin8 || itemprops.ean);
  if (propEan && !fields.ean) {
    fields.ean = propEan;
    evidence.ean = { method: "microdata_gtin", confidence: 0.96 };
  }

  if (!fields.ean) {
    const metaIsbn = validIsbn(meta["isbn"] || meta["book:isbn"] || meta["isbn13"] ||
      itemprops.isbn || itemprops.isbn13);
    if (metaIsbn) {
      fields.ean = metaIsbn;
      evidence.ean = { method: "book_isbn_metadata", confidence: 0.96 };
    }
  }

  if (!fields.name) {
    const name = itemprops.name || meta["og:title"] || meta["twitter:title"];
    if (name) {
      fields.name = cleanText(name);
      evidence.name = { method: itemprops.name ? "microdata_name" : "open_graph_title", confidence: 0.83 };
    }
  }
  if (!fields.brand) {
    const brand = itemprops.brand || meta["product:brand"] || meta["brand"];
    if (brand && isUsableProductBrand(brand, baseUrl)) {
      fields.brand = cleanText(brand);
      evidence.brand = { method: "product_meta_or_microdata", confidence: 0.83 };
    } else {
      if (brand) rejectQuality("brand",brand,"retailer_or_placeholder_brand");
      const publisher = itemprops.publisher || itemprops.imprint || meta["book:publisher"];
      if (publisher && isUsableProductBrand(publisher, baseUrl)) {
        fields.brand = cleanText(publisher);
        evidence.brand = { method: "microdata_publisher", confidence: 0.84 };
      } else if (publisher) rejectQuality("brand",publisher,"retailer_or_placeholder_brand");
    }
  }
  if (!fields.category && itemprops.category) {
    const split = splitCategory(cleanText(itemprops.category));
    if (isUsableProductCategory(split.category)) {
      fields.category = split.category;
      evidence.category = { method: "product_itemprop_category", confidence: 0.84 };
    } else rejectQuality("category",split.category,"navigation_or_campaign_category");
    if (split.subcategory && !fields.subcategory) {
      if (isUsableProductCategory(split.subcategory)) {
        fields.subcategory = split.subcategory;
        evidence.subcategory = { method: "product_itemprop_category", confidence: 0.82 };
      } else rejectQuality("subcategory",split.subcategory,"navigation_or_campaign_category");
    }
  }
  if (!fields.image_url) {
    const image = itemprops.image || meta["og:image"] || meta["twitter:image"];
    if (image) {
      fields.image_url = cleanText(image);
      evidence.image_url = { method: "open_graph_image", confidence: 0.85 };
    }
  }

  if (!fields.ean) {
    const headingForIdentifier = /<h1\b[^>]*>([\s\S]*?)<\/h1>/i.exec(html);
    const productNameHint = cleanText(headingForIdentifier?.[1]) ||
      cleanText(fields.name || itemprops.name || meta["og:title"] || meta["twitter:title"]) ||
      deriveUrlFallbackData(baseUrl.toString()).name;
    const scriptIdentifier = findScopedScriptIdentifier(scriptChunks, productNameHint);

    if (scriptIdentifier) {
      fields.ean = scriptIdentifier.value;
      evidence.ean = {
        method: scriptIdentifier.isIsbn ? "script_or_attribute_isbn" : "script_variable",
        confidence: scriptIdentifier.isIsbn ? 0.94 : 0.90,
      };
    } else {
      // Keep provenance accurate: inspect identifier-bearing HTML tags only,
      // not visible page text (handled by the labelled-field extraction below).
      const keyed = /\b(isbn(?:10|13)?|gtin(?:8|12|13|14)?|ean(?:8|12|13|14)?|barcode|bar_code)\s*["']?\s*[:=]\s*["']?([0-9Xx][0-9Xx\s-]{8,16}[0-9Xx]|\d{14}|\d{13}|\d{12}|\d{8})(?!\d)/gi;
      const identifierAttributes = [...html.matchAll(/<[^>]+\b(?:isbn(?:10|13)?|gtin(?:8|12|13|14)?|ean(?:8|12|13|14)?|barcode|bar_code)\b[^>]*>/gi)]
        .map((match) => match[0]).join(" ");
      const attributeMatch = keyed.exec(identifierAttributes);
      if (attributeMatch) {
        const isIsbn = /^isbn/i.test(attributeMatch[1]);
        const ean = isIsbn ? validIsbn(attributeMatch[2]) : validGtin(attributeMatch[2]);
        if (ean) {
          fields.ean = ean;
          evidence.ean = { method: isIsbn ? "script_or_attribute_isbn" : "html_attribute_identifier",
            confidence: isIsbn ? 0.94 : 0.86 };
        }
      }
    }
  }

  // A unique visible GTIN beside the current H1 outranks a generic script
  // variable. Multiple distinct nearby GTINs are ambiguous: do not guess.
  const nearbyVisibleGtin = findUniqueVisibleProductGtinNearHeading(html);
  const nearbyVisibleGtinAmbiguous = nearbyVisibleGtin.candidateCount > 1;
  if (nearbyVisibleGtinAmbiguous) {
    qualityRejections.push({
      field: "ean",
      value: nearbyVisibleGtin.candidateCount + " distinct checksum-valid GTINs near current H1",
      method: "visible_product_gtin_near_heading",
      reason: "ambiguous_multiple_gtins_near_product_heading",
    });
  }
  const replaceableEanSources = new Set(["script_variable", "json_ld_or_embedded_product"]);
  if (nearbyVisibleGtin.value &&
      (!fields.ean || replaceableEanSources.has(String(evidence.ean?.method || "")))) {
    if (fields.ean && fields.ean !== nearbyVisibleGtin.value) {
      rejectQuality("ean", fields.ean, "script_gtin_conflicts_with_unique_visible_heading_gtin");
    }
    fields.ean = nearbyVisibleGtin.value;
    evidence.ean = { method: "visible_product_gtin_near_heading", confidence: 0.88 };
  } else if (nearbyVisibleGtinAmbiguous &&
      replaceableEanSources.has(String(evidence.ean?.method || ""))) {
    rejectQuality("ean", fields.ean, "multiple_visible_gtins_near_product_heading");
    fields.ean = "";
    delete evidence.ean;
  }

  const productHeadingForIsbn = html.search(/<h1\b/i);
  const isbnHtmlWindow = productHeadingForIsbn >= 0
    ? html.slice(Math.max(0, productHeadingForIsbn - 3_000), productHeadingForIsbn + 35_000)
    : html;
  const visibleIsbnRegion = isbnHtmlWindow.replace(/<script\b[\s\S]*?<\/script\s*>/gi, " ")
    .replace(/<style\b[\s\S]*?<\/style\s*>/gi, " ")
    .replace(/<[^>]+>/g, " ");
  const labelledGtinCandidates = findProductLabelledGtinCandidates(decodeEntities(visibleIsbnRegion));
  const selectedVariantLabel = findSelectedProductVariantLabel(html);
  const normalizedSelectedVariant = normalizeProductVariantLabel(selectedVariantLabel);
  const selectedVariantEntries = normalizedSelectedVariant
    ? labelledGtinCandidates.variant_values.filter((entry) =>
      normalizeProductVariantLabel(entry.variant_label) === normalizedSelectedVariant)
    : [];
  let labelledGtinFieldAmbiguous = false;
  let selectedVariantGtinResolved = false;

  if (labelledGtinCandidates.variant_values.length > 0) {
    if (normalizedSelectedVariant && selectedVariantEntries.length === 1) {
      const selectedVariantGtin = selectedVariantEntries[0].value;
      if (fields.ean && fields.ean !== selectedVariantGtin) {
        rejectQuality("ean", fields.ean, "gtin_conflicts_with_selected_product_variant");
      }
      fields.ean = selectedVariantGtin;
      evidence.ean = { method: "visible_variant_labelled_gtin", confidence: 0.92 };
      selectedVariantGtinResolved = true;
      // The short H1 scan reports multiple visible values before variant
      // labels are considered. The selected option disambiguates that set,
      // so remove only that superseded ambiguity diagnostic.
      for (let index = qualityRejections.length - 1; index >= 0; index--) {
        const rejected = qualityRejections[index];
        if (rejected.field === "ean" &&
            rejected.method === "visible_product_gtin_near_heading" &&
            rejected.reason === "ambiguous_multiple_gtins_near_product_heading") {
          qualityRejections.splice(index, 1);
        }
      }
    } else {
      const reason = !normalizedSelectedVariant
        ? "variant_gtin_without_selected_variant"
        : selectedVariantEntries.length > 1
          ? "multiple_gtins_for_selected_product_variant"
          : "selected_variant_has_no_matching_labelled_gtin";
      rejectQuality(
        "ean",
        labelledGtinCandidates.variant_values.length + " variant-labelled GTINs without one unique active option match",
        reason,
        "visible_variant_labelled_gtin",
      );
      fields.ean = "";
      delete evidence.ean;
      labelledGtinFieldAmbiguous = true;
    }
  }

  if (!selectedVariantGtinResolved && labelledGtinCandidates.generic_values.length > 1) {
    rejectQuality(
      "ean",
      labelledGtinCandidates.generic_values.length + " distinct GTINs in a product-labelled identifier field",
      "ambiguous_multiple_gtins_in_labelled_identifier_field",
      "visible_labelled_gtin_field",
    );
    fields.ean = "";
    delete evidence.ean;
    labelledGtinFieldAmbiguous = true;
  }

  if (!fields.ean) {
    const labelledIsbn = /\bISBN(?:[-\s]?(?:10|13))?\s*[:#]?\s*([0-9Xx][0-9Xx\s-]{8,16}[0-9Xx])/i.exec(decodeEntities(visibleIsbnRegion));
    const isbn = validIsbn(labelledIsbn?.[1]);
    if (isbn) {
      fields.ean = isbn;
      evidence.ean = { method: "visible_labelled_isbn", confidence: 0.94 };
    } else {
      // Visible identifiers must come from the bounded product region around
      // the current H1, never from recommendations, footer text or the whole page.
      const labelled = (nearbyVisibleGtinAmbiguous || labelledGtinFieldAmbiguous) ? null :
        /(?:EAN(?:[-\s]?(?:8|12|13|14))?|GTIN(?:[-\s]?(?:8|12|13|14))?|código\s+de\s+barras|barcode)\D{0,45}(\d{14}|\d{13}|\d{12}|\d{8})(?!\d)/i.exec(
          productHeadingForIsbn >= 0 ? decodeEntities(visibleIsbnRegion) : ""
        );
      const ean = validGtin(labelled?.[1]);
      if (ean) {
        fields.ean = ean;
        evidence.ean = { method: "visible_labelled_barcode", confidence: 0.82 };
      }
    }
  }

  // Prefer a complete GTIN from the product URL when a script exposed only
  // its first 8 digits. The prefix must match exactly and the full code must
  // pass the GS1 check digit to avoid replacing a legitimate unrelated EAN-8.
  const pathCodes = [...baseUrl.pathname.matchAll(/(?:^|[^0-9])(\d{14}|\d{13}|\d{12}|\d{8})(?=$|[^0-9])/g)]
    .map((match) => validGtin(match[1])).filter(Boolean);
  const pathGtin = pathCodes.at(-1) || "";
  const pathGtinCanImprove = !labelledGtinFieldAmbiguous && Boolean(pathGtin) &&
    (!fields.ean || (fields.ean.length === 8 && pathGtin.length > 8 && pathGtin.startsWith(fields.ean)));
  if (pathGtinCanImprove) {
    fields.ean = pathGtin;
    evidence.ean = { method: "product_url_gtin", confidence: 0.93 };
  }

  if (!fields.category || !fields.subcategory) {
    const paths = breadcrumbPath(allJson, baseUrl, fields.name || "");
    if (paths.length >= 2) {
      if (!fields.category) {
        const candidate = paths.at(-2) || "";
        if (isUsableProductCategory(candidate)) {
          fields.category = candidate;
          evidence.category = { method: "schema_breadcrumbs", confidence: 0.88 };
        } else rejectQuality("category",candidate,"navigation_or_campaign_category");
      }
      if (!fields.subcategory) {
        const candidate = paths.at(-1) || "";
        if (isUsableProductCategory(candidate)) {
          fields.subcategory = candidate;
          evidence.subcategory = { method: "schema_breadcrumbs", confidence: 0.88 };
        } else rejectQuality("subcategory",candidate,"navigation_or_campaign_category");
      }
    }
  }
  if (!fields.category || !fields.subcategory) {
    const htmlPaths = htmlBreadcrumbPath(html, baseUrl, fields.name || "");
    if (htmlPaths.length >= 2) {
      if (!fields.category) {
        const candidate = htmlPaths.at(-2) || "";
        if (isUsableProductCategory(candidate)) {
          fields.category = candidate;
          evidence.category = { method: "html_breadcrumbs", confidence: 0.86 };
        } else rejectQuality("category",candidate,"navigation_or_campaign_category");
      }
      if (!fields.subcategory) {
        const candidate = htmlPaths.at(-1) || "";
        if (isUsableProductCategory(candidate)) {
          fields.subcategory = candidate;
          evidence.subcategory = { method: "html_breadcrumbs", confidence: 0.86 };
        } else rejectQuality("subcategory",candidate,"navigation_or_campaign_category");
      }
    }
  }
  if (!fields.category || !fields.subcategory) {
    const crumbText = meta["product:category"] || meta["article:section"] || meta["og:section"] || "";
    if (crumbText) {
      const split = splitCategory(crumbText);
      if (!fields.category && isUsableProductCategory(split.category)) {
        fields.category = split.category;
        evidence.category = { method: "category_meta", confidence: 0.72 };
      } else if (!fields.category && split.category) rejectQuality("category",split.category,"navigation_or_campaign_category");
      if (!fields.subcategory && isUsableProductCategory(split.subcategory)) {
        fields.subcategory = split.subcategory;
        evidence.subcategory = { method: "category_meta", confidence: 0.72 };
      } else if (!fields.subcategory && split.subcategory) rejectQuality("subcategory",split.subcategory,"navigation_or_campaign_category");
    }
  }

  const titleMatch = /<h1\b[^>]*>([\s\S]*?)<\/h1>/i.exec(html);
  if (!fields.name && titleMatch) {
    fields.name = cleanText(titleMatch[1]);
    evidence.name = { method: "visible_h1", confidence: 0.78 };
  }
  // extractMeta/itemprops are attribute-order independent and cover both
  // Schema.org itemprop and Open Graph product-price metadata.
  if (!fields.currency) {
    fields.currency = itemprops.pricecurrency ||
      meta["pricecurrency"] ||
      meta["product:price:currency"] ||
      meta["og:price:currency"] || "";
  }
  if (!fields.currency) {
    const currencyMatch = /(?:priceCurrency|price_currency|currencyCode)\s*[:=]\s*["']([A-Z]{3})["']/i.exec(scriptText + "\n" + html);
    if (currencyMatch) fields.currency = currencyMatch[1].toUpperCase();
  }
  const priceCandidate = itemprops.price || meta["price"] ||
    meta["product:price:amount"] || meta["og:price:amount"];
  if ((fields.price == null || Number(fields.price) <= 0) && priceCandidate != null) {
    const parsedPrice = parsePriceValue(priceCandidate, fields.currency);
    if (parsedPrice != null) {
      fields.price = parsedPrice;
      evidence.price = {
        method: itemprops.price ? "schema_itemprop_price" : "price_meta",
        confidence: 0.87,
      };
    }
  }

  // Magento commonly exposes the final product price as data-price-amount
  // even when its page omits JSON-LD offers. Prefer finalPrice markers and
  // reject ambiguous pages containing several unrelated price boxes.
  if (fields.price == null || Number(fields.price) <= 0) {
    const priceTags = [...html.matchAll(/<[^>]*\bdata-price-amount\s*=\s*(?:"[^"]*"|'[^']*'|[^\s>]+)[^>]*>/gi)]
      .map((match) => ({ tag: match[0], attributes: attrs(match[0]) }))
      .filter((entry) => entry.attributes["data-price-amount"] != null);
    const finalTags = priceTags.filter((entry) =>
      String(entry.attributes["data-price-type"] || "").toLowerCase() === "finalprice"
    );
    const candidates = finalTags.length ? finalTags : priceTags;
    const parsed = candidates
      .map((entry) => {
        const raw = String(entry.attributes["data-price-amount"] || "").trim();
        const amount = /^[+-]?\d+(?:\.\d+)?$/.test(raw)
          ? Number(raw)
          : parsePriceValue(raw, fields.currency);
        return typeof amount === "number" && Number.isFinite(amount) && amount > 0 ? amount : null;
      })
      .filter((amount): amount is number => amount != null);
    const distinct = [...new Set(parsed)];
    if (distinct.length === 1) {
      fields.price = distinct[0];
      evidence.price = { method: "magento_data_price_amount", confidence: 0.93 };
    }
  }

  // Some wholesale stores intentionally publish "Consultar" instead of a
  // numeric price. Detect this only near the product heading and only when
  // no positive price was extracted, so footer/menu text cannot trigger it.
  const productHeadingIndex = html.search(/<h1\b/i);
  const productRegion = productHeadingIndex >= 0
    ? html.slice(Math.max(0, productHeadingIndex - 3_000), productHeadingIndex + 35_000)
    : "";

  const productRegionText = productRegion ? visibleText(productRegion, 20_000) : "";

  // WooCommerce product metadata can sit beyond the initial HTML window around H1.
  // Search a bounded product-only continuation for labelled brand links.
  const productMetadataWindow = productHeadingIndex >= 0
    ? html.slice(productHeadingIndex, productHeadingIndex + 120_000)
    : productRegion;
  const productMetadataText = productMetadataWindow
    ? visibleText(productMetadataWindow, 30_000)
    : productRegionText;

  // WooCommerce and other storefronts may expose these only in visible product metadata.
  // A SKU is accepted as a GTIN only when its GS1 check digit is valid.
  if (productRegionText) {
    if (!fields.ean && !nearbyVisibleGtinAmbiguous) {
      const skuOrBarcode = /(?:^|\s)(?:EAN(?:[-\s]?(?:8|12|13|14))?|GTIN(?:[-\s]?(?:8|12|13|14))?|SKU|c[oó]digo(?:\s+de\s+barras?)?)\s*[:#]\s*(\d{8}|\d{12}|\d{13}|\d{14})(?!\d)/i.exec(productRegionText);
      const verifiedSkuGtin = validGtin(skuOrBarcode?.[1]);
      if (verifiedSkuGtin) {
        fields.ean = verifiedSkuGtin;
        evidence.ean = { method: "visible_labelled_sku_gtin", confidence: 0.90 };
      }
    }
    if (!fields.brand) {
      // Stop at the next labelled product attribute, including Shopify marketplace
      // metadata such as "Condición del ítem" and shipping-package dimensions.
      const visibleBrand = /(?:^|\s)(?:marca|brand|fabricante|manufacturer|vendor)\s*:\s*(.{1,80}?)(?=\s+(?:(?:sku|ean|gtin|isbn|c[oó]digo(?:\s+de\s+barras?)?|categor[ií]as?|category|etiquetas?|tags?|modelo|descripci[oó]n|informaci[oó]n adicional|condici[oó]n(?:\s+del\s+(?:[ií]tem|art[ií]culo))?|formato\s+de\s+venta|altura(?:\s+del)?\s+paquete(?:\s+del\s+seller)?|largo(?:\s+del)?\s+paquete(?:\s+del\s+seller)?|peso(?:\s+del)?\s+paquete(?:\s+del\s+seller)?|ancho(?:\s+del)?\s+paquete(?:\s+del\s+seller)?|cantidad\s+de\s+envases|presentaci[oó]n|contenido(?:\s+neto)?|sabor|color|unidad(?:es)?)\s*:|open filters\b|barra lateral\b|mi cuenta\b|carrito\b|empresa\b|compra online\b|m[eé]todos de pago\b|redes sociales\b)|$)/i.exec(productMetadataText);
      const rawBrandLink = /(?:marca|brand|fabricante|manufacturer|vendor)\s*:\s*(?:<\/?(?:span|strong|b|a)\b[^>]*>\s*)*<a\b[^>]*>([\s\S]{1,200}?)<\/a>/i.exec(productMetadataWindow);
      const candidate = cleanText(rawBrandLink?.[1] || visibleBrand?.[1]).replace(/[,:;|]+$/g, "").trim();
      // Product pages can expose sort/filter facets near the first H1. Never
      // accept a value that contains adjacent catalog controls as a brand.
      const containsFacetControls = /\b(?:familia|departamento|ordenar|filtrar)\s*:/i.test(candidate);
      const isSortDirectionOnly = /^(?:A|Z)\s*[–—-]\s*(?:Z|A)$/i.test(candidate);
      if (candidate && isUsableProductBrand(candidate, baseUrl) && candidate.length <= 80 && !containsFacetControls && !isSortDirectionOnly &&
          !/^(?:no disponible|sin marca|ver m[aá]s)$/i.test(candidate)) {
        fields.brand = candidate;
        evidence.brand = { method: "visible_labelled_brand", confidence: 0.88 };
      }
    }
    if (!fields.brand) {
      const visiblePublisher = /(?:^|\s)(?:editorial|publisher|publishing house|imprint)\s*[:#]\s*(.{1,80}?)(?=\s+(?:(?:isbn(?:[-\s]?(?:10|13))?|categor[ií]a|category|subcategor[ií]a|subcategory|fecha(?:\s+de\s+publicaci[oó]n)?|autor|author|especificaciones|specifications|sinopsis|descripci[oó]n|description)\b)|$)/i.exec(productMetadataText);
      const publisherLink = /(?:editorial|publisher|publishing house|imprint)\s*[:#]\s*(?:<\/?(?:span|strong|b)\b[^>]*>\s*)*<a\b[^>]*>([\s\S]{1,200}?)<\/a>/i.exec(productMetadataWindow);
      const candidate = cleanText(publisherLink?.[1] || visiblePublisher?.[1]).replace(/[,:;|]+$/g, "").trim();
      if (candidate && isUsableProductBrand(candidate, baseUrl) && candidate.length <= 80 && !/^(?:no disponible|sin editorial|ver m[aá]s|filtrar por editorial)$/i.test(candidate)) {
        fields.brand = candidate;
        evidence.brand = { method: "visible_labelled_publisher", confidence: 0.86 };
      }
    }
    if (!fields.category) {
      const visibleCategory = /(?:^|\s)(?:categor[ií]a|category)\s*[:#]\s*(.{2,120}?)(?=\s+(?:(?:subcategor[ií]a|subcategory|editorial|publisher|isbn(?:[-\s]?(?:10|13))?|autor|author|fecha(?:\s+de\s+publicaci[oó]n)?|especificaciones|specifications|descripci[oó]n|description)\b)|$)/i.exec(productMetadataText);
      if (visibleCategory) {
        const split = splitCategory(cleanText(visibleCategory[1]));
        if (isUsableProductCategory(split.category)) {
          fields.category = split.category;
          evidence.category = { method: "visible_labelled_category", confidence: 0.88 };
        } else rejectQuality("category",split.category,"navigation_or_campaign_category");
        if (!fields.subcategory && split.subcategory) {
          if (isUsableProductCategory(split.subcategory)) {
            fields.subcategory = split.subcategory;
            evidence.subcategory = { method: "visible_labelled_category", confidence: 0.86 };
          } else rejectQuality("subcategory",split.subcategory,"navigation_or_campaign_category");
        }
      }
    }
    if (!fields.subcategory) {
      const visibleSubcategory = /(?:^|\s)(?:subcategor[ií]a|subcategory)\s*[:#]\s*(.{2,100}?)(?=\s+(?:(?:editorial|publisher|isbn(?:[-\s]?(?:10|13))?|categor[ií]a|category|fecha(?:\s+de\s+publicaci[oó]n)?|autor|author|especificaciones|descripci[oó]n|description)\b|(?:libros?|books?)\s*\/)|$)/i.exec(productMetadataText);
      if (visibleSubcategory) {
        const candidate = cleanText(visibleSubcategory[1]).replace(/[,:;|]+$/g, "").trim();
        if (isUsableProductCategory(candidate)) {
          fields.subcategory = candidate;
          evidence.subcategory = { method: "visible_labelled_subcategory", confidence: 0.86 };
        } else rejectQuality("subcategory",candidate,"navigation_or_campaign_category");
      }
    }
  }
  const outOfStock = /\bSIN\s+STOCK\b|\bAGOTADO\b|\bNO\s+DISPONIBLE\b/i.test(productRegionText);
  const quoteRequired = !outOfStock && productRegion.length > 0 &&
    /\bconsultar\b/i.test(productRegionText);
  const productHasPriceMarkup = /itemprop=["']price["']|product:price:amount|og:price:amount|data-price-amount|our_price_display|price_amount|final_price/i.test(productRegion);
  const hasProductCodeLabel = /\b(?:cod(?:igo)?\.?|c\.?\s*barras?)\s*:/i.test(productRegionText);
  const priceUnpublished = !outOfStock && !quoteRequired &&
    (fields.price == null || Number(fields.price) <= 0) &&
    productRegion.length > 0 &&
    !productHasPriceMarkup &&
    hasProductCodeLabel &&
    /\bcontactanos\b|\bcontacta(?:r|nos)\b/i.test(productRegionText);
  if (outOfStock && (fields.price == null || Number(fields.price) <= 0)) {
    fields.price = null;
    evidence.price = { method: "out_of_stock", confidence: 0.95 };
  } else if (quoteRequired && (fields.price == null || Number(fields.price) <= 0)) {
    fields.price = null;
    evidence.price = { method: "quote_required", confidence: 0.92 };
  } else if (priceUnpublished) {
    fields.price = null;
    evidence.price = { method: "price_unpublished", confidence: 0.88 };
  }

  // Keep the discovered URL only if it is absolute and safe to render as a link.
  if (fields.image_url && !/^https?:\/\//i.test(fields.image_url)) {
    try { fields.image_url = new URL(fields.image_url, baseUrl).toString(); }
    catch { fields.image_url = ""; }
  }

  const readableText = visibleText(html);
  const productPriceMarkers = (html.match(/(?:itemprop=["']price["']|product:price:amount|our_price_display|data-price-amount|price_amount|final_price)/gi) || []).length;
  const hasH1 = /<h1\b/i.test(html);
  const hasHtmlTitle = /<title\b/i.test(html);
  if (qualityRejections.length) {
    evidence._quality = {
      rejected_candidates: qualityRejections.slice(0,20),
      rejected_candidate_count: qualityRejections.length,
    };
  }
  // Hash-based 25% sample keeps the cross-domain strategy lab representative
  // while bounding CPU overhead on the production extractor.
  const strategyShadowSampled = options.forceStrategyShadow === true ||
    isStrategyShadowSample(baseUrl.toString());
  evidence._strategy_shadow = {
    version: 1,
    mode: "shadow",
    sampled: strategyShadowSampled,
    sample_rate: options.forceStrategyShadow === true ? 1 : 0.25,
    sampling_mode: options.forceStrategyShadow === true ? "explicit_reference_benchmark" : "deterministic_25_percent",
    selection_changed: false,
  };
  if (strategyShadowSampled) {
  // Shadow strategy lab: execute the same reusable source families independently
  // of the legacy winner, so the engine learns which methods discover valid fields
  // across domains. This telemetry never changes the selected extraction result.
  type StrategyCandidate = { value: string; normalized: string; valid: boolean; variant_label?: string };
  type StrategyTrial = {
    field: string;
    strategy_id: string;
    strategy_kind: string;
    attempted: true;
    candidate_found: boolean;
    candidate_count: number;
    valid_candidate_count: number;
    selected: boolean;
    candidate_values: Array<{value:string;valid:boolean;selected:boolean;corroborated:boolean;reason:string|null;variant_label?:string}>;
  };
  const trialMethods: Record<string,string[]> = {
    ean: ["json_ld_or_embedded_product","json_ld_isbn","product_meta_identifier","microdata_gtin",
      "book_isbn_metadata","script_variable","script_or_attribute_isbn","html_attribute_identifier",
      "visible_labelled_isbn","visible_labelled_barcode","visible_labelled_gtin_field",
      "visible_variant_labelled_gtin","visible_labelled_sku_gtin",
      "visible_product_gtin_near_heading","product_url_gtin"],
    name: ["json_ld_or_embedded_product","microdata_name","open_graph_title","visible_h1"],
    brand: ["json_ld_or_embedded_product","json_ld_publisher","product_meta_or_microdata",
      "microdata_publisher","visible_labelled_brand","visible_labelled_publisher"],
    category: ["json_ld_or_embedded_product","product_itemprop_category","schema_breadcrumbs",
      "html_breadcrumbs","category_meta","visible_labelled_category"],
    subcategory: ["json_ld_or_embedded_product","product_itemprop_category","schema_breadcrumbs",
      "html_breadcrumbs","category_meta","visible_labelled_category","visible_labelled_subcategory"],
    price: ["json_ld_or_embedded_product","schema_itemprop_price","price_meta","magento_data_price_amount"],
    currency: ["json_ld_or_embedded_product","price_meta_currency","script_currency"],
    image_url: ["json_ld_or_embedded_product","open_graph_image"],
  };
  const trialMap = new Map<string,{field:string;method:string;candidates:StrategyCandidate[]}>();
  const trialKey = (field:string,method:string) => field+"|"+method;
  const touchTrial = (field:string,method:string) => {
    const key=trialKey(field,method);
    if(!trialMap.has(key))trialMap.set(key,{field,method,candidates:[]});
  };
  for(const [field,methods] of Object.entries(trialMethods)) {
    for(const method of methods)touchTrial(field,method);
  }
  const normalizeTrialValue = (value:string) => value.normalize("NFD")
    .replace(/[\u0300-\u036f]/g,"").toLocaleLowerCase("es-AR")
    .replace(/[’'"]/g,"").replace(/[^a-z0-9]+/g," ").trim().replace(/\s+/g," ");
  const trialValidity = (field:string,value:string):{valid:boolean;reason:string|null} => {
    const cleaned=cleanText(value);
    const normalized=normalizeTrialValue(cleaned);
    if(!cleaned)return{valid:false,reason:"empty_candidate"};
    if(field==="ean")return(validGtin(cleaned)||validIsbn(cleaned))
      ?{valid:true,reason:null}:{valid:false,reason:"invalid_gtin_or_isbn_checksum"};
    if(field==="name"){
      const valid=cleaned.length>=2&&cleaned.length<=240&&
        !new Set(["home","inicio","producto","product","products","catalogo","catalog"]).has(normalized);
      return valid?{valid:true,reason:null}:{valid:false,reason:"placeholder_or_invalid_name"};
    }
    if(field==="brand")return isUsableProductBrand(cleaned,baseUrl)
      ?{valid:true,reason:null}:{valid:false,reason:"placeholder_or_retailer_brand"};
    if(field==="category"||field==="subcategory")return isUsableProductCategory(cleaned)
      ?{valid:true,reason:null}:{valid:false,reason:"navigation_or_campaign_taxonomy"};
    if(field==="price"){
      const number=typeof value==="string"?parsePriceValue(value,fields.currency):Number(value);
      return typeof number==="number"&&Number.isFinite(number)&&number>0
        ?{valid:true,reason:null}:{valid:false,reason:"non_positive_or_unparseable_price"};
    }
    if(field==="currency")return /^[A-Z]{3}$/i.test(cleaned)
      ?{valid:true,reason:null}:{valid:false,reason:"invalid_currency_code"};
    if(field==="image_url"){
      try{
        const parsed=new URL(cleaned,baseUrl);
        return /^https?:$/.test(parsed.protocol)
          ?{valid:true,reason:null}:{valid:false,reason:"unsafe_image_protocol"};
      }catch{return{valid:false,reason:"invalid_image_url"};}
    }
    return{valid:true,reason:null};
  };
  const addTrialCandidate=(field:string,method:string,value:unknown,variantLabel?:string)=>{
    touchTrial(field,method);
    if(value==null)return;
    const cleaned=cleanText(value);
    if(!cleaned)return;
    const normalized=normalizeTrialValue(cleaned);
    if(!normalized)return;
    const trial=trialMap.get(trialKey(field,method))!;
    if(trial.candidates.some(item=>item.normalized===normalized&&item.variant_label===variantLabel))return;
    const check=trialValidity(field,cleaned);
    trial.candidates.push({
      value:cleaned.slice(0,160),
      normalized,
      valid:check.valid,
      ...(variantLabel?{variant_label:cleanText(variantLabel).slice(0,48)}:{}),
    });
  };
  const strategyKind=(method:string)=>{
    if(/breadcrumb|category_meta/i.test(method))return"taxonomy_path";
    if(/script/i.test(method))return"embedded_script";
    if(/url/i.test(method))return"url_pattern";
    if(/magento/i.test(method))return"platform_markup";
    if(/visible/i.test(method))return"visible_dom";
    if(/meta|microdata|itemprop|attribute/i.test(method))return"metadata";
    return"structured_product_data";
  };

  // Structured Product/Book objects, including multiple product objects and variants.
  for(const product of products){
    const mapped=fromProductObject(product);
    addTrialCandidate("ean",mapped.ean_method||"json_ld_or_embedded_product",mapped.ean);
    addTrialCandidate("name","json_ld_or_embedded_product",mapped.name);
    addTrialCandidate("brand",mapped.brand_method||"json_ld_or_embedded_product",mapped.brand);
    const split=splitCategory(cleanText(mapped.category||""));
    addTrialCandidate("category","json_ld_or_embedded_product",split.category);
    addTrialCandidate("subcategory","json_ld_or_embedded_product",split.subcategory);
    addTrialCandidate("price","json_ld_or_embedded_product",mapped.price);
    addTrialCandidate("currency","json_ld_or_embedded_product",mapped.currency);
    addTrialCandidate("image_url","json_ld_or_embedded_product",mapped.image_url);
  }

  // Metadata and Microdata alternatives are evaluated even when a stronger
  // source already populated the field in the legacy precedence chain.
  const shadowMetaEan=metaEanKeys.map(key=>meta[key]||itemprops[key.replace(/^itemprop:/,"")]).find(value=>value!=null);
  addTrialCandidate("ean","product_meta_identifier",shadowMetaEan);
  addTrialCandidate("ean","microdata_gtin",
    itemprops.gtin13||itemprops.gtin12||itemprops.gtin14||itemprops.gtin8||itemprops.ean);
  addTrialCandidate("ean","book_isbn_metadata",
    meta["isbn"]||meta["book:isbn"]||meta["isbn13"]||itemprops.isbn||itemprops.isbn13);
  addTrialCandidate("name","microdata_name",itemprops.name);
  addTrialCandidate("name","open_graph_title",meta["og:title"]||meta["twitter:title"]);
  addTrialCandidate("brand","product_meta_or_microdata",
    itemprops.brand||meta["product:brand"]||meta["brand"]);
  addTrialCandidate("brand","microdata_publisher",
    itemprops.publisher||itemprops.imprint||meta["book:publisher"]);
  const shadowItemCategory=splitCategory(cleanText(itemprops.category||""));
  addTrialCandidate("category","product_itemprop_category",shadowItemCategory.category);
  addTrialCandidate("subcategory","product_itemprop_category",shadowItemCategory.subcategory);
  addTrialCandidate("image_url","open_graph_image",
    itemprops.image||meta["og:image"]||meta["twitter:image"]);
  addTrialCandidate("price","schema_itemprop_price",itemprops.price);
  addTrialCandidate("price","price_meta",
    meta["price"]||meta["product:price:amount"]||meta["og:price:amount"]);
  addTrialCandidate("currency","price_meta_currency",
    itemprops.pricecurrency||meta["pricecurrency"]||meta["product:price:currency"]||meta["og:price:currency"]);

  // Breadcrumb strategies are executed in shadow mode on every product page.
  const shadowSchemaPath=breadcrumbPath(allJson,baseUrl,fields.name||"");
  addTrialCandidate("category","schema_breadcrumbs",shadowSchemaPath.at(-2)||"");
  addTrialCandidate("subcategory","schema_breadcrumbs",shadowSchemaPath.at(-1)||"");
  const shadowHtmlPath=htmlBreadcrumbPath(html,baseUrl,fields.name||"");
  addTrialCandidate("category","html_breadcrumbs",shadowHtmlPath.at(-2)||"");
  addTrialCandidate("subcategory","html_breadcrumbs",shadowHtmlPath.at(-1)||"");
  const shadowMetaCategory=splitCategory(cleanText(
    meta["product:category"]||meta["article:section"]||meta["og:section"]||""));
  addTrialCandidate("category","category_meta",shadowMetaCategory.category);
  addTrialCandidate("subcategory","category_meta",shadowMetaCategory.subcategory);

  // Product-scoped visible labels are collected independently of the legacy winner.
  const shadowVisibleBrand=/(?:^|\s)(?:marca|brand|fabricante|manufacturer|vendor)\s*:\s*(.{1,80}?)(?=\s+(?:(?:sku|ean|gtin|isbn|c[oó]digo(?:\s+de\s+barras?)?|categor[ií]as?|category|etiquetas?|tags?|modelo|descripci[oó]n|informaci[oó]n adicional|condici[oó]n(?:\s+del\s+(?:[ií]tem|art[ií]culo))?|formato\s+de\s+venta|altura(?:\s+del)?\s+paquete(?:\s+del\s+seller)?|largo(?:\s+del)?\s+paquete(?:\s+del\s+seller)?|peso(?:\s+del)?\s+paquete(?:\s+del\s+seller)?|ancho(?:\s+del)?\s+paquete(?:\s+del\s+seller)?|cantidad\s+de\s+envases|presentaci[oó]n|contenido(?:\s+neto)?|sabor|color|unidad(?:es)?)\s*:|open filters\b|barra lateral\b|mi cuenta\b|carrito\b|empresa\b|compra online\b|m[eé]todos de pago\b|redes sociales\b)|$)/i.exec(productMetadataText);
  addTrialCandidate("brand","visible_labelled_brand",shadowVisibleBrand?.[1]);
  const shadowPublisher=/(?:^|\s)(?:editorial|publisher|publishing house|imprint)\s*[:#]\s*(.{1,80}?)(?=\s+(?:(?:isbn(?:[-\s]?(?:10|13))?|categor[ií]a|category|subcategor[ií]a|subcategory|fecha(?:\s+de\s+publicaci[oó]n)?|autor|author|especificaciones|specifications|sinopsis|descripci[oó]n|description)\b)|$)/i.exec(productMetadataText);
  addTrialCandidate("brand","visible_labelled_publisher",shadowPublisher?.[1]);
  const shadowVisibleCategory=/(?:^|\s)(?:categor[ií]a|category)\s*[:#]\s*(.{2,120}?)(?=\s+(?:(?:subcategor[ií]a|subcategory|editorial|publisher|isbn(?:[-\s]?(?:10|13))?|autor|author|fecha(?:\s+de\s+publicaci[oó]n)?|especificaciones|specifications|descripci[oó]n|description)\b)|$)/i.exec(productMetadataText);
  const shadowSplitCategory=splitCategory(cleanText(shadowVisibleCategory?.[1]||""));
  addTrialCandidate("category","visible_labelled_category",shadowSplitCategory.category);
  addTrialCandidate("subcategory","visible_labelled_category",shadowSplitCategory.subcategory);
  const shadowVisibleSubcategory=/(?:^|\s)(?:subcategor[ií]a|subcategory)\s*[:#]\s*(.{2,100}?)(?=\s+(?:(?:editorial|publisher|isbn(?:[-\s]?(?:10|13))?|categor[ií]a|category|fecha(?:\s+de\s+publicaci[oó]n)?|autor|author|especificaciones|descripci[oó]n|description)\b|(?:libros?|books?)\s*\/)|$)/i.exec(productMetadataText);
  addTrialCandidate("subcategory","visible_labelled_subcategory",shadowVisibleSubcategory?.[1]);
  const shadowH1=/<h1\b[^>]*>([\s\S]*?)<\/h1>/i.exec(html);
  addTrialCandidate("name","visible_h1",shadowH1?.[1]);

  // Script identifiers and URL identifiers are also evaluated, even if the
  // legacy parser already found an EAN through a different source.
  const shadowNameHint=cleanText(shadowH1?.[1])||
    cleanText(fields.name||itemprops.name||meta["og:title"]||meta["twitter:title"])||
    deriveUrlFallbackData(baseUrl.toString()).name;
  const shadowScriptIdentifier=findScopedScriptIdentifier(scriptChunks,shadowNameHint);
  addTrialCandidate("ean",shadowScriptIdentifier?.isIsbn?"script_or_attribute_isbn":"script_variable",
    shadowScriptIdentifier?.value);

  // The legacy winner inspects identifier attributes only when no EAN was
  // selected from script data. Shadow mode evaluates those attributes
  // independently so a shadow method is not invisible when it loses precedence.
  const shadowIdentifierAttributes=[...html.matchAll(
    /<[^>]+\b(?:isbn(?:10|13)?|gtin(?:8|12|13|14)?|ean(?:8|12|13|14)?|barcode|bar_code)\b[^>]*>/gi
  )].map(match=>match[0]).join(" ");
  const shadowAttributeIdentifierMatch=/\b(isbn(?:10|13)?|gtin(?:8|12|13|14)?|ean(?:8|12|13|14)?|barcode|bar_code)\s*["']?\s*[:=]\s*["']?([0-9Xx][0-9Xx\s-]{8,16}[0-9Xx]|\d{14}|\d{13}|\d{12}|\d{8})(?!\d)/i.exec(shadowIdentifierAttributes);
  if(shadowAttributeIdentifierMatch){
    if(/^isbn/i.test(shadowAttributeIdentifierMatch[1])){
      addTrialCandidate("ean","script_or_attribute_isbn",shadowAttributeIdentifierMatch[2]);
    }else{
      addTrialCandidate("ean","html_attribute_identifier",shadowAttributeIdentifierMatch[2]);
    }
  }

  // Independently record the product-scoped visible SKU/GTIN strategy used by
  // the selected extraction chain; validGtin filtering remains in trialValidity.
  const shadowVisibleSkuOrBarcode=/(?:^|\s)(?:EAN(?:[-\s]?(?:8|12|13|14))?|GTIN(?:[-\s]?(?:8|12|13|14))?|SKU|c[oó]digo(?:\s+de\s+barras?)?)\s*[:#]\s*(\d{8}|\d{12}|\d{13}|\d{14})(?!\d)/i.exec(productRegionText);
  addTrialCandidate("ean","visible_labelled_sku_gtin",shadowVisibleSkuOrBarcode?.[1]);

  for(const value of labelledGtinCandidates.generic_values.slice(0,3)){
    addTrialCandidate("ean","visible_labelled_gtin_field",value);
  }
  const shadowVariantEntries=[...labelledGtinCandidates.variant_values];
  if(normalizedSelectedVariant){
    shadowVariantEntries.sort((left,right)=>
      Number(normalizeProductVariantLabel(right.variant_label)===normalizedSelectedVariant)-
      Number(normalizeProductVariantLabel(left.variant_label)===normalizedSelectedVariant));
  }
  for(const entry of shadowVariantEntries.slice(0,3)){
    addTrialCandidate("ean","visible_variant_labelled_gtin",entry.value,entry.variant_label);
  }
  const shadowVisibleIsbn=/\bISBN(?:[-\s]?(?:10|13))?\s*[:#]?\s*([0-9Xx][0-9Xx\s-]{8,16}[0-9Xx])/i.exec(productMetadataText||productRegionText);
  addTrialCandidate("ean","visible_labelled_isbn",shadowVisibleIsbn?.[1]);
  const shadowVisibleBarcode=/(?:EAN(?:[-\s]?(?:8|12|13|14))?|GTIN(?:[-\s]?(?:8|12|13|14))?|c[oó]digo\s+de\s+barras|barcode)\D{0,45}(\d{14}|\d{13}|\d{12}|\d{8})(?!\d)/i.exec(productRegionText);
  addTrialCandidate("ean","visible_labelled_barcode",shadowVisibleBarcode?.[1]);
  // The heading-adjacent visible GTIN is evaluated independently even when
  // another parser source already filled the persisted field.
  addTrialCandidate("ean","visible_product_gtin_near_heading",nearbyVisibleGtin.value);
  addTrialCandidate("ean","product_url_gtin",pathGtin);

  // Platform markup and script-derived price/currency candidates.
  const shadowMagentoTags=[...html.matchAll(/<[^>]*\bdata-price-amount\s*=\s*(?:"[^"]*"|'[^']*'|[^\s>]+)[^>]*>/gi)]
    .map(match=>attrs(match[0])).filter(entry=>entry["data-price-amount"]!=null);
  const shadowMagentoFinal=shadowMagentoTags.filter(entry=>String(entry["data-price-type"]||"").toLowerCase()==="finalprice");
  const shadowMagentoCandidates=shadowMagentoFinal.length?shadowMagentoFinal:shadowMagentoTags;
  for(const item of shadowMagentoCandidates.slice(0,5)){
    addTrialCandidate("price","magento_data_price_amount",item["data-price-amount"]);
  }
  const shadowCurrency=/(?:priceCurrency|price_currency|currencyCode)\s*[:=]\s*["']([A-Z]{3})["']/i.exec(scriptText+"\n"+html);
  addTrialCandidate("currency","script_currency",shadowCurrency?.[1]);

  const strategyValues=new Map<string,Set<string>>();
  for(const trial of trialMap.values()){
    for(const candidate of trial.candidates){
      const key=trial.field+"|"+candidate.normalized;
      if(!strategyValues.has(key))strategyValues.set(key,new Set());
      strategyValues.get(key)!.add(trial.method);
    }
  }
  const strategyTrials:StrategyTrial[]=[...trialMap.values()].map(trial=>{
    const selectedMethod=String(evidence[trial.field]?.method||"");
    const selectedValue=normalizeTrialValue(cleanText(fields[trial.field]??""));
    const candidateValues=trial.candidates.slice(0,3).map(candidate=>{
      const selected=selectedMethod===trial.method&&selectedValue===candidate.normalized;
      const corroborated=(strategyValues.get(trial.field+"|"+candidate.normalized)?.size||0)>=2;
      const valid=trialValidity(trial.field,candidate.value);
      return{
        value:candidate.value,
        valid:valid.valid,
        selected,
        corroborated,
        reason:valid.reason,
        ...(candidate.variant_label?{variant_label:candidate.variant_label}:{}),
      };
    });
    return{
      field:trial.field,strategy_id:trial.field+":"+trial.method,strategy_kind:strategyKind(trial.method),
      attempted:true as const,candidate_found:trial.candidates.length>0,candidate_count:trial.candidates.length,
      valid_candidate_count:candidateValues.filter(item=>item.valid).length,
      selected:candidateValues.some(item=>item.selected),candidate_values:candidateValues,
      ...(trial.method==="visible_variant_labelled_gtin" && selectedVariantLabel
        ? {selected_variant_label:cleanText(selectedVariantLabel).slice(0,48)}
        : {}),
    };
  });
  evidence._strategy_trials={
    version:1,
    mode:"shadow",
    selection_changed:false,
    strategy_count:strategyTrials.length,
    candidate_count:strategyTrials.reduce((sum,item)=>sum+item.candidate_count,0),
    valid_candidate_count:strategyTrials.reduce((sum,item)=>sum+item.valid_candidate_count,0),
    selected_strategy_count:strategyTrials.filter(item=>item.selected).length,
    corroborated_candidate_count:strategyTrials.reduce((sum,item)=>sum+item.candidate_values.filter(value=>value.corroborated).length,0),
    trials:strategyTrials,
  };
  }

  return {
    fields,
    evidence,
    platformHints: {
      jsonld_products: products.length,
      json_scripts: allJson.length,
      html_chars: html.length,
      visible_text_chars: readableText.length,
      has_h1: hasH1,
      has_html_title: hasHtmlTitle,
      product_price_markers: productPriceMarkers,
      product_region_chars: productRegion.length,
      product_metadata_window_chars: productMetadataWindow.length,
      product_metadata_has_brand_label: /(?:marca|brand|fabricante|manufacturer|vendor)\\s*:/i.test(productMetadataWindow),
      product_region_has_contact_cta: /\bcontactanos\b|\bcontacta(?:r|nos)\b/i.test(productRegionText),
      product_region_has_code_label: /\b(?:cod(?:igo)?\.?|c\.?\s*barras?)\s*:/i.test(productRegionText),
      product_region_has_price_markup: productHasPriceMarkup,
      product_region_has_out_of_stock: outOfStock,
      product_region_has_quote_request: quoteRequired,
      quality_rejected_candidate_count: qualityRejections.length,
      strategy_shadow_sampled: strategyShadowSampled,
      strategy_trial_count: Number(evidence._strategy_trials?.strategy_count || 0),
      strategy_candidate_count: Number(evidence._strategy_trials?.candidate_count || 0),
    },
  };
}

/**
 * Correlates the store's historical per-field method recommendation with the
 * current extraction and its independent shadow trials. This is diagnostic
 * metadata only: it never selects, overwrites, or promotes an extraction method.
 */
/**
 * PostgREST can surface JSON-returning RPC payloads as a scalar object or
 * through a one-row/result wrapper depending on the transport. Normalize only
 * known single-result shapes; never pick an arbitrary row from a multi-row
 * response.
 */
/**
 * Describes EAN/GTIN candidates that are repeated across independent parser
 * strategy families while keeping the legacy selected value untouched.
 *
 * A strong cross-family candidate is only marked for independent reference
 * validation. This helper never returns candidate values and never promotes
 * or writes an EAN.
 */
export function buildEanCandidateConsensusShadow(evidence: Dict): Dict {
  const trialsContainer = evidence?._strategy_trials && typeof evidence._strategy_trials === "object"
    ? evidence._strategy_trials as Dict
    : {};
  const trials = Array.isArray(trialsContainer.trials) ? trialsContainer.trials as Dict[] : [];
  const grouped = new Map<string, {
    methods: Set<string>;
    families: Set<string>;
    selected: boolean;
    corroborated: boolean;
  }>();

  for (const trial of trials) {
    if (cleanText(trial?.field).toLowerCase() !== "ean") continue;
    const strategyId = cleanText(trial?.strategy_id).slice(0, 120);
    const family = cleanText(trial?.strategy_kind).slice(0, 60);
    const candidates = Array.isArray(trial?.candidate_values) ? trial.candidate_values as Dict[] : [];
    for (const candidate of candidates) {
      if (candidate?.valid !== true) continue;
      const normalized = cleanText(candidate?.value).replace(/\s+/g, "").toUpperCase();
      if (!normalized) continue;
      let item = grouped.get(normalized);
      if (!item) {
        item = { methods: new Set<string>(), families: new Set<string>(), selected: false, corroborated: false };
        grouped.set(normalized, item);
      }
      if (strategyId) item.methods.add(strategyId);
      if (family) item.families.add(family);
      item.selected ||= candidate?.selected === true || trial?.selected === true;
      item.corroborated ||= candidate?.corroborated === true;
    }
  }

  const candidates = [...grouped.values()].map((item) => ({
    methodCount: item.methods.size,
    familyCount: item.families.size,
    families: [...item.families].sort(),
    selected: item.selected,
    corroborated: item.corroborated,
  })).sort((a, b) =>
    b.familyCount - a.familyCount ||
    b.methodCount - a.methodCount ||
    Number(b.selected) - Number(a.selected)
  );

  const dominant = candidates[0] || null;
  const highSupport = candidates.filter((item) => item.methodCount >= 3 && item.familyCount >= 3);
  const multiFamily = candidates.filter((item) => item.familyCount >= 2);
  const singleFamilyAlternatives = candidates.filter((item) => item.familyCount === 1);
  const hasMultipleMultiFamilyCandidates = multiFamily.length > 1;

  let classification = "no_valid_candidates";
  if (candidates.length > 0) {
    if (hasMultipleMultiFamilyCandidates || highSupport.length > 1) {
      classification = "multiple_multi_family_candidates";
    } else if (highSupport.length === 1 && singleFamilyAlternatives.length > 0) {
      classification = "multi_family_consensus_with_single_family_alternatives";
    } else if (highSupport.length === 1) {
      classification = "single_multi_family_candidate";
    } else if (multiFamily.length > 0) {
      classification = "limited_multi_family_support";
    } else {
      classification = "single_family_only";
    }
  }

  return {
    version: 1,
    mode: "shadow",
    classification,
    valid_candidate_count: candidates.length,
    high_support_candidate_count: highSupport.length,
    multi_family_candidate_count: multiFamily.length,
    single_family_alternative_count: singleFamilyAlternatives.length,
    dominant_candidate_method_count: dominant?.methodCount || 0,
    dominant_candidate_family_count: dominant?.familyCount || 0,
    dominant_candidate_families: dominant?.families || [],
    dominant_candidate_selected_by_legacy_extractor: dominant?.selected || false,
    dominant_candidate_corroborated_by_trial_methods: dominant?.corroborated || false,
    dominant_candidate_requires_independent_reference_validation: highSupport.length === 1 && !dominant?.selected,
    has_multiple_multi_family_candidates: hasMultipleMultiFamilyCandidates,
    selection_changed: false,
    precedence_changed: false,
    promotion_allowed: false,
    raw_candidate_values_in_summary: false,
  };
}

export function normalizeSiteProfileGuidancePayload(payload: unknown): Dict | null {
  let candidate: unknown = payload;
  for (let depth = 0; depth < 4; depth++) {
    if (typeof candidate === "string") {
      try {
        candidate = JSON.parse(candidate);
        continue;
      } catch {
        return null;
      }
    }
    if (Array.isArray(candidate)) {
      if (candidate.length !== 1) return null;
      candidate = candidate[0];
      continue;
    }
    if (!candidate || typeof candidate !== "object") return null;
    const record = candidate as Dict;
    if (
      "domain" in record ||
      "platform" in record ||
      "field_recommendations" in record ||
      "guidance_kind" in record
    ) return record;

    const wrapped = record.get_site_profile_extraction_guidance ?? record.data ?? record.result;
    if (wrapped !== undefined) {
      candidate = wrapped;
      continue;
    }
    return null;
  }
  return null;
}

export function buildProfileStrategyGuidanceShadow(
  recommendations: unknown,
  evidence: Dict,
): Dict {
  const allowedFields = new Set([
    "ean", "name", "brand", "category", "subcategory", "price", "currency", "image_url",
  ]);
  const entries: Array<[string, Dict]> = [];
  if (Array.isArray(recommendations)) {
    for (const item of recommendations) {
      if (item && typeof item === "object" && !Array.isArray(item)) {
        const field = cleanText((item as Dict).field);
        if (field) entries.push([field, item as Dict]);
      }
    }
  } else if (recommendations && typeof recommendations === "object") {
    for (const [field, item] of Object.entries(recommendations as Dict)) {
      if (item && typeof item === "object" && !Array.isArray(item)) entries.push([field, item as Dict]);
    }
  }

  const shadow = evidence?._strategy_shadow && typeof evidence._strategy_shadow === "object"
    ? evidence._strategy_shadow as Dict
    : {};
  const trialContainer = evidence?._strategy_trials && typeof evidence._strategy_trials === "object"
    ? evidence._strategy_trials as Dict
    : {};
  const trials = Array.isArray(trialContainer.trials) ? trialContainer.trials as Dict[] : [];
  const sampled = shadow.sampled === true;
  const fields: Dict = {};

  for (const [field, recommendation] of entries) {
    if (!allowedFields.has(field)) continue;
    const preferredMethod = cleanText(recommendation.preferred_method).slice(0, 80);
    if (!/^[a-z0-9_]{2,80}$/i.test(preferredMethod)) continue;

    const rawCount = Number(recommendation.non_ai_observations || 0);
    const nonAiObservations = Number.isFinite(rawCount) ? Math.max(0, Math.floor(rawCount)) : 0;
    const rawObservations = Number(recommendation.observations || 0);
    const observations = Number.isFinite(rawObservations) ? Math.max(0, Math.floor(rawObservations)) : 0;
    const rawConfidence = Number(recommendation.avg_non_ai_confidence);
    const avgNonAiConfidence = Number.isFinite(rawConfidence) && rawConfidence >= 0 && rawConfidence <= 1
      ? Math.round(rawConfidence * 1000) / 1000
      : null;
    const rawVerifiedEan = Number(recommendation.verified_ean_observations || 0);
    const verifiedEanObservations = Number.isFinite(rawVerifiedEan)
      ? Math.max(0, Math.floor(rawVerifiedEan))
      : 0;

    const currentEvidence = evidence?.[field] && typeof evidence[field] === "object"
      ? evidence[field] as Dict
      : {};
    const currentMethod = cleanText(currentEvidence.method) || null;
    const strategyId = field + ":" + preferredMethod;
    const trial = sampled ? trials.find((item) => item?.strategy_id === strategyId) : null;
    const candidateValues = trial && Array.isArray(trial.candidate_values)
      ? trial.candidate_values as Dict[]
      : [];
    const corroboratedCandidateCount = candidateValues.filter((item) => item?.corroborated === true).length;

    fields[field] = {
      historical_method: preferredMethod,
      observations,
      non_ai_observations: nonAiObservations,
      avg_non_ai_confidence: avgNonAiConfidence,
      ...(field === "ean" ? { checksum_valid_observations: verifiedEanObservations } : {}),
      historical_support: nonAiObservations >= 20 && avgNonAiConfidence !== null && avgNonAiConfidence >= 0.85
        ? "repeated_non_ai_observation"
        : "limited_non_ai_observation",
      current_method: currentMethod,
      current_matches_historical_method: currentMethod === preferredMethod,
      trial_status: !sampled
        ? "not_sampled"
        : trials.length === 0
          ? "no_current_trials"
          : trial
            ? "evaluated"
            : "method_not_in_trial_catalog",
      ...(trial ? {
        candidate_found: trial.candidate_found === true,
        candidate_count: Math.max(0, Math.floor(Number(trial.candidate_count || 0))),
        valid_candidate_count: Math.max(0, Math.floor(Number(trial.valid_candidate_count || 0))),
        corroborated_candidate_count: corroboratedCandidateCount,
        selected_by_legacy_extractor: trial.selected === true,
      } : {}),
      evidence_scope: field === "ean"
        ? "checksum_validity_only_not_product_identity"
        : "historical_confidence_not_independent_accuracy",
      promotion_allowed: false,
    };
  }

  return {
    version: 1,
    mode: "shadow",
    source: "private.site_field_strategy_recommendations",
    recommendation_semantics: "most_observed_historical_method_not_proven_accuracy",
    sampled,
    field_count: Object.keys(fields).length,
    fields,
    selection_changed: false,
    precedence_changed: false,
    promotion_allowed: false,
  };
}

export function visibleText(html: string, maxChars = MAX_AI_CHARS): string {
  return decodeEntities(html
    .replace(/<script\b[\s\S]*?<\/script\s*>/gi, " ")
    .replace(/<style\b[\s\S]*?<\/style\s*>/gi, " ")
    .replace(/<svg\b[\s\S]*?<\/svg\s*>/gi, " ")
    .replace(/<noscript\b[\s\S]*?<\/noscript\s*>/gi, " ")
    .replace(/<!--[\s\S]*?-->/g, " ")
    .replace(/<[^>]+>/g, " "))
    .replace(/\s+/g, " ").trim().slice(0, Math.max(0, maxChars));
}

export function confidenceScore(evidence: Dict): number {
  const vals = Object.values(evidence).map((x: any) => Number(x?.confidence || 0)).filter((x) => x > 0);
  return vals.length ? Math.round(vals.reduce((a,b) => a+b,0) / vals.length * 10000) / 10000 : 0;
}
