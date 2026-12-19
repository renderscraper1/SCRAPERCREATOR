// Universal Product Extractor — Supabase Edge Function
// Deterministic-first extraction; Gemini is a sparse fallback only.
// Does not bypass authentication, CAPTCHA, paywalls, or anti-bot controls.

type Dict = Record<string, any>;

const CORS_HEADERS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, apikey, content-type, x-worker-token",
  "Access-Control-Allow-Methods": "GET, POST, OPTIONS",
};

const MODEL_DEFAULT = "gemini-3.5-flash-lite";
const MAX_HTML_BYTES = 2_500_000;
const MAX_AI_CHARS = 7_000;

function json(data: unknown, status = 200) {
  return new Response(JSON.stringify(data), {
    status,
    headers: { ...CORS_HEADERS, "Content-Type": "application/json; charset=utf-8" },
  });
}

function env(name: string): string {
  return (Deno.env.get(name) || "").trim();
}

function parseKeyBag(raw: string, wanted: string): string {
  try {
    const parsed = JSON.parse(raw);
    if (typeof parsed === "string") return parsed;
    if (parsed && typeof parsed === "object") {
      const value = parsed[wanted] || parsed.default || Object.values(parsed)[0];
      return typeof value === "string" ? value : "";
    }
  } catch { /* not a JSON key bag */ }
  return "";
}

function serviceKey(): string {
  return env("SUPABASE_SERVICE_ROLE_KEY") ||
    env("SUPABASE_SECRET_KEY") ||
    parseKeyBag(env("SUPABASE_SECRET_KEYS"), "default");
}

function publishableKey(): string {
  return env("SUPABASE_ANON_KEY") ||
    env("SUPABASE_PUBLISHABLE_KEY") ||
    parseKeyBag(env("SUPABASE_PUBLISHABLE_KEYS"), "default");
}

function isPrivateIPv4(host: string): boolean {
  const parts = host.split(".").map(Number);
  if (parts.length !== 4 || parts.some((x) => !Number.isInteger(x) || x < 0 || x > 255)) return false;
  const a = parts[0], b = parts[1];
  return a === 0 || a === 10 || a === 127 || a >= 224 ||
    (a === 169 && b === 254) || (a === 172 && b >= 16 && b <= 31) ||
    (a === 192 && b === 168) || (a === 100 && b >= 64 && b <= 127) ||
    (a === 198 && (b === 18 || b === 19));
}

function validateUrl(input: string, base?: URL): URL {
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

async function fetchHtml(start: URL): Promise<{ html: string; finalUrl: URL; status: number; contentType: string }> {
  let current = start;
  for (let hop = 0; hop <= 4; hop++) {
    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), 12_000);
    let response: Response;
    try {
      response = await fetch(current.toString(), {
        method: "GET",
        redirect: "manual",
        signal: controller.signal,
        headers: {
          "Accept": "text/html,application/xhtml+xml,application/json;q=0.9,*/*;q=0.7",
          "Accept-Language": "es-AR,es;q=0.9,en;q=0.7",
          "User-Agent": "Mozilla/5.0 (compatible; UniversalProductExtractor/1.0; +https://supabase.com)",
        },
      });
    } catch (error) {
      clearTimeout(timer);
      throw new Error(error instanceof Error && error.name === "AbortError" ? "fetch_timeout" : "fetch_failed");
    }
    clearTimeout(timer);

    if ([301, 302, 303, 307, 308].includes(response.status)) {
      const location = response.headers.get("location");
      if (!location || hop === 4) throw new Error("redirect_limit");
      current = validateUrl(location, current);
      continue;
    }
    if (!response.ok) throw new Error("http_" + response.status);
    const contentType = response.headers.get("content-type") || "";
    if (!/text\/html|application\/xhtml\+xml|application\/json/i.test(contentType)) {
      throw new Error("not_html_content");
    }
    const reader = response.body?.getReader();
    if (!reader) throw new Error("empty_response");
    const chunks: Uint8Array[] = [];
    let total = 0;
    try {
      while (true) {
        const part = await reader.read();
        if (part.done) break;
        total += part.value.byteLength;
        if (total > MAX_HTML_BYTES) {
          await reader.cancel();
          throw new Error("page_too_large");
        }
        chunks.push(part.value);
      }
    } finally {
      try { reader.releaseLock(); } catch { /* ignored */ }
    }
    if (total === 0) throw new Error("empty_response");
    const merged = new Uint8Array(total);
    let offset = 0;
    for (const chunk of chunks) { merged.set(chunk, offset); offset += chunk.byteLength; }
    const html = new TextDecoder("utf-8", { fatal: false }).decode(merged);
    if (!html.trim()) throw new Error("empty_response");
    return { html, finalUrl: current, status: response.status, contentType };
  }
  throw new Error("redirect_limit");
}

function decodeEntities(value: string): string {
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

function cleanText(value: unknown): string {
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
function parsePriceValue(value: unknown, currency?: unknown): number | null {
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

function validGtin(value: unknown): string {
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


function deriveUrlFallbackData(inputUrl: string): { name: string; ean: string } {
  let url: URL;
  try { url = validateUrl(inputUrl); } catch { return { name: "", ean: "" }; }
  const pathCodes = [...url.pathname.matchAll(/(?:^|[^0-9])(\d{14}|\d{13}|\d{12}|\d{8})(?=$|[^0-9])/g)]
    .map((match) => validGtin(match[1])).filter(Boolean);
  const ean = pathCodes.at(-1) || "";
  let segment = url.pathname.split("/").filter(Boolean).at(-1) || "";
  try { segment = decodeURIComponent(segment); } catch { /* keep raw segment */ }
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

function firstValue(obj: Dict, keys: string[], depth = 0): unknown {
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

function firstStructuredValue(obj: unknown, keys: string[], depth = 0): unknown {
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

function walk(value: unknown, visit: (obj: Dict) => void, depth = 0, budget = { n: 0 }) {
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

function productType(obj: Dict): boolean {
  const types = Array.isArray(obj["@type"]) ? obj["@type"] : [obj["@type"]];
  return types.some((x) => /^(Product|ProductModel)$/i.test(String(x || "").split("/").pop()));
}

function parseScripts(html: string): { jsonLd: unknown[]; states: unknown[]; scriptText: string } {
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
    if (/ean|gtin|barcode|product/i.test(body.slice(0, 4000))) scriptChunks.push(body.slice(0, 250_000));
    if (type.includes("ld+json") || /application\/ld\+json/i.test(match[1])) {
      try { jsonLd.push(JSON.parse(body.trim())); } catch { /* malformed JSON-LD is ignored */ }
    } else if (type.includes("application/json") || /__next_data__|__nuxt__|product|initial-state|preloaded-state|apollo/i.test(id)) {
      try { states.push(JSON.parse(body.trim())); } catch { /* non-JSON script ignored */ }
    }
  }
  return { jsonLd, states, scriptText: scriptChunks.join("\n") };
}

function fromProductObject(obj: Dict): Dict {
  const offer = obj.offers || obj.offer || obj.priceSpecification || obj.price_specification || {};
  const image = Array.isArray(obj.image) ? obj.image[0] : obj.image;
  const brand = obj.brand || obj.manufacturer || obj.vendor;
  const identifiers = Array.isArray(obj.identifier) ? obj.identifier : [obj.identifier];
  let identifier = "";
  for (const item of identifiers) {
    if (item && typeof item === "object" &&
        /gtin|ean|barcode/i.test(String(item.propertyID || item.name || ""))) {
      identifier = cleanText((item as Dict).value);
      break;
    }
  }
  const ean = validGtin(firstValue(obj, ["gtin13","gtin12","gtin14","gtin8","ean13","ean","barcode","bar_code"]) || identifier);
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
    name: cleanText(obj.name || obj.productName || obj.product_name || obj.title),
    brand: cleanText(brand),
    category: cleanText(obj.category || obj.productType || obj.product_type),
    image_url: cleanText(image),
    price: parsePriceValue(price, currency),
    currency: cleanText(currency),
  };
}

function extractMeta(html: string): Dict {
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

function extractItemprops(html: string): Dict {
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

function breadcrumbPath(value: unknown, pageUrl?: URL, productName = ""): string[] {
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

function splitCategory(value: string): { category: string; subcategory: string } {
  const parts = value.split(/\s*(?:>|\/|\|»)\s*/).map((x) => x.trim()).filter(Boolean);
  if (parts.length >= 2) return { category: parts.at(-2) || "", subcategory: parts.at(-1) || "" };
  return { category: parts[0] || "", subcategory: "" };
}

function detectPlatform(html: string, headers: Headers, profilePlatform?: string): string {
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

function extractData(html: string, baseUrl: URL): { fields: Dict; evidence: Dict; platformHints: Dict } {
  const { jsonLd, states, scriptText } = parseScripts(html);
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
  for (const product of products) {
    const mapped = fromProductObject(product);
    for (const key of ["ean","name","brand","category","image_url","price","currency"]) {
      if ((fields[key] == null || fields[key] === "") && mapped[key] != null && mapped[key] !== "") {
        fields[key] = mapped[key];
        evidence[key] = { method: "json_ld_or_embedded_product", confidence: 0.98 };
      }
    }
    if (fields.category && !fields.subcategory) {
      const split = splitCategory(fields.category);
      fields.category = split.category;
      fields.subcategory = split.subcategory;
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

  if (!fields.name) {
    const name = itemprops.name || meta["og:title"] || meta["twitter:title"];
    if (name) {
      fields.name = cleanText(name);
      evidence.name = { method: itemprops.name ? "microdata_name" : "open_graph_title", confidence: 0.83 };
    }
  }
  if (!fields.brand) {
    const brand = itemprops.brand || meta["product:brand"] || meta["brand"];
    if (brand) {
      fields.brand = cleanText(brand);
      evidence.brand = { method: "product_meta_or_microdata", confidence: 0.83 };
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
    const keyed = /(?:gtin(?:8|12|13|14)?|ean(?:8|12|13|14)?|barcode|bar_code)\s*["']?\s*[:=]\s*["']?(\d{14}|\d{13}|\d{12}|\d{8})(?!\d)/gi;
    let m: RegExpExecArray | null;
    while ((m = keyed.exec(scriptText + "\n" + html))) {
      const ean = validGtin(m[1]);
      if (ean) {
        fields.ean = ean;
        evidence.ean = { method: "script_variable", confidence: 0.90 };
        break;
      }
    }
  }
  if (!fields.ean) {
    const visible = html.replace(/<script\b[\s\S]*?<\/script\s*>/gi, " ")
      .replace(/<style\b[\s\S]*?<\/style\s*>/gi, " ")
      .replace(/<[^>]+>/g, " ");
    const labelled = /(?:EAN(?:[-\s]?(?:8|12|13|14))?|GTIN(?:[-\s]?(?:8|12|13|14))?|c[oó]digo\s+de\s+barras|barcode)\D{0,45}(\d{14}|\d{13}|\d{12}|\d{8})(?!\d)/i.exec(decodeEntities(visible));
    const ean = validGtin(labelled?.[1]);
    if (ean) {
      fields.ean = ean;
      evidence.ean = { method: "visible_labelled_barcode", confidence: 0.82 };
    }
  }

  // Prefer a complete GTIN from the product URL when a script exposed only
  // its first 8 digits. The prefix must match exactly and the full code must
  // pass the GS1 check digit to avoid replacing a legitimate unrelated EAN-8.
  const pathCodes = [...baseUrl.pathname.matchAll(/(?:^|[^0-9])(\d{14}|\d{13}|\d{12}|\d{8})(?=$|[^0-9])/g)]
    .map((match) => validGtin(match[1])).filter(Boolean);
  const pathGtin = pathCodes.at(-1) || "";
  const pathGtinCanImprove = Boolean(pathGtin) &&
    (!fields.ean || (fields.ean.length === 8 && pathGtin.length > 8 && pathGtin.startsWith(fields.ean)));
  if (pathGtinCanImprove) {
    fields.ean = pathGtin;
    evidence.ean = { method: "product_url_gtin", confidence: 0.93 };
  }

  if (!fields.category || !fields.subcategory) {
    const paths = breadcrumbPath(allJson, baseUrl, fields.name || "");
    if (paths.length >= 2) {
      if (!fields.category) fields.category = paths.at(-2) || "";
      if (!fields.subcategory) fields.subcategory = paths.at(-1) || "";
      evidence.category = evidence.category || { method: "schema_breadcrumbs", confidence: 0.88 };
      evidence.subcategory = { method: "schema_breadcrumbs", confidence: 0.88 };
    }
  }
  if (!fields.category || !fields.subcategory) {
    const crumbText = meta["product:category"] || meta["article:section"] || meta["og:section"] || "";
    if (crumbText) {
      const split = splitCategory(crumbText);
      if (!fields.category) fields.category = split.category;
      if (!fields.subcategory) fields.subcategory = split.subcategory;
      evidence.category = evidence.category || { method: "category_meta", confidence: 0.72 };
      if (fields.subcategory) evidence.subcategory = { method: "category_meta", confidence: 0.72 };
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
        return Number.isFinite(amount) && amount > 0 ? amount : null;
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
    if (!fields.ean) {
      const skuOrBarcode = /(?:^|\s)(?:EAN(?:[-\s]?(?:8|12|13|14))?|GTIN(?:[-\s]?(?:8|12|13|14))?|SKU|c[oó]digo(?:\s+de\s+barras?)?)\s*[:#]\s*(\d{8}|\d{12}|\d{13}|\d{14})(?!\d)/i.exec(productRegionText);
      const verifiedSkuGtin = validGtin(skuOrBarcode?.[1]);
      if (verifiedSkuGtin) {
        fields.ean = verifiedSkuGtin;
        evidence.ean = { method: "visible_labelled_sku_gtin", confidence: 0.90 };
      }
    }
    if (!fields.brand) {
      const visibleBrand = /(?:^|\s)(?:marca|brand|fabricante|manufacturer|vendor)\s*:\s*(.{1,80}?)(?=\s+(?:(?:sku|ean|gtin|c[oó]digo(?:\s+de\s+barras?)?|categor[ií]as?|category|etiquetas?|tags?|modelo|descripci[oó]n|informaci[oó]n adicional)\s*:|open filters\b|barra lateral\b|mi cuenta\b|carrito\b|empresa\b|compra online\b|m[eé]todos de pago\b|redes sociales\b)|$)/i.exec(productMetadataText);
      const rawBrandLink = /(?:marca|brand|fabricante|manufacturer|vendor)\s*:\s*(?:<\/?(?:span|strong|b|a)\b[^>]*>\s*)*<a\b[^>]*>([\s\S]{1,200}?)<\/a>/i.exec(productMetadataWindow);
      const candidate = cleanText(rawBrandLink?.[1] || visibleBrand?.[1]).replace(/[,:;|]+$/g, "").trim();
      if (candidate && candidate.length <= 80 && !/^(?:no disponible|sin marca|ver m[aá]s)$/i.test(candidate)) {
        fields.brand = candidate;
        evidence.brand = { method: "visible_labelled_brand", confidence: 0.88 };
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
    },
  };
}

function visibleText(html: string, maxChars = MAX_AI_CHARS): string {
  return decodeEntities(html
    .replace(/<script\b[\s\S]*?<\/script\s*>/gi, " ")
    .replace(/<style\b[\s\S]*?<\/style\s*>/gi, " ")
    .replace(/<svg\b[\s\S]*?<\/svg\s*>/gi, " ")
    .replace(/<noscript\b[\s\S]*?<\/noscript\s*>/gi, " ")
    .replace(/<!--[\s\S]*?-->/g, " ")
    .replace(/<[^>]+>/g, " "))
    .replace(/\s+/g, " ").trim().slice(0, Math.max(0, maxChars));
}

function confidenceScore(evidence: Dict): number {
  const vals = Object.values(evidence).map((x: any) => Number(x?.confidence || 0)).filter((x) => x > 0);
  return vals.length ? Math.round(vals.reduce((a,b) => a+b,0) / vals.length * 10000) / 10000 : 0;
}

async function dbFetch(path: string, options: RequestInit = {}): Promise<Response> {
  const base = env("SUPABASE_URL");
  const key = serviceKey();
  if (!base || !key) throw new Error("supabase_service_key_missing");
  const headers = new Headers(options.headers || {});
  headers.set("apikey", key);
  headers.set("Authorization", "Bearer " + key);
  headers.set("Content-Type", "application/json");
  return await fetch(base + "/rest/v1/" + path, { ...options, headers });
}

async function loadSiteProfile(domain: string): Promise<Dict | null> {
  try {
    const response = await dbFetch("site_profiles?domain=eq." + encodeURIComponent(domain) + "&select=platform,hints,ean_locations&limit=1");
    if (!response.ok) return null;
    const rows = await response.json();
    return Array.isArray(rows) && rows.length ? rows[0] : null;
  } catch { return null; }
}

async function loadCatalogCategoryContext(categoryId: string | null | undefined): Promise<Dict | null> {
  const id = String(categoryId || "").trim();
  if (!id) return null;
  try {
    const response = await dbFetch("site_categories?id=eq." + encodeURIComponent(id) +
      "&select=id,name,canonical_url,signals&limit=1");
    if (!response.ok) return null;
    const rows = await response.json();
    if (!Array.isArray(rows) || !rows.length) return null;
    const row = rows[0] as Dict;
    const signals = row.signals && typeof row.signals === "object" ? row.signals : {};
    const breadcrumbPath = Array.isArray(signals.breadcrumb_path)
      ? signals.breadcrumb_path.map((value: unknown) => cleanText(value)).filter(Boolean).slice(-6)
      : [];
    return {
      category_id: String(row.id || id),
      category_name: cleanText(row.name),
      category_url: String(row.canonical_url || ""),
      breadcrumb_path: breadcrumbPath,
      breadcrumb_source: String(signals.breadcrumb_source || "validated_catalog_listing"),
    };
  } catch { return null; }
}


async function reserveGeminiBudget(): Promise<boolean> {
  const inputBudget = Math.max(2_400, Number(env("GEMINI_DAILY_INPUT_TOKEN_BUDGET") || 80_000));
  const outputBudget = Math.max(180, Number(env("GEMINI_DAILY_OUTPUT_TOKEN_BUDGET") || 10_000));
  try {
    const response = await dbFetch("rpc/reserve_gemini_daily_budget", {
      method: "POST",
      body: JSON.stringify({
        p_input_tokens: 2_400,
        p_output_tokens: 180,
        p_daily_input_budget: inputBudget,
        p_daily_output_budget: outputBudget,
      }),
    });
    if (!response.ok) return false;
    return (await response.json()) === true;
  } catch { return false; }
}

async function geminiFallback(url: string, fields: Dict, pageExcerpt: string): Promise<Dict> {
  const apiKey = env("GEMINI_API_KEY");
  if (!apiKey) return { used: false, error: "gemini_api_key_not_configured", input_tokens: 0, output_tokens: 0 };
  if (!(await reserveGeminiBudget())) return { used: false, error: "gemini_daily_budget_exhausted_or_unavailable", input_tokens: 0, output_tokens: 0 };
  const missing = ["ean","name","brand","category","subcategory"].filter((key) => !fields[key]);
  if (!missing.length) return { used: false, error: null, input_tokens: 0, output_tokens: 0 };

  const model = env("GEMINI_MODEL") || MODEL_DEFAULT;
  const prompt = [
    "Extract product fields from this product page excerpt.",
    "Only use evidence explicitly present in the page. Never invent a barcode or EAN.",
    "For EAN, return only a visible 8/12/13/14 digit GTIN with a valid check digit; otherwise return an empty string.",
    "Do not overwrite the provided values. Fill only missing fields.",
    "Category is the parent category; subcategory is the most specific child category.",
    "Return exactly the JSON schema. Unknown values must be empty strings.",
    "URL: " + url,
    "Existing: " + JSON.stringify(fields),
    "Missing: " + missing.join(","),
    "Page excerpt: " + pageExcerpt,
  ].join("\n");

  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), 10_000);
  try {
    const response = await fetch("https://generativelanguage.googleapis.com/v1beta/models/" + encodeURIComponent(model) + ":generateContent", {
      method: "POST",
      signal: controller.signal,
      headers: { "Content-Type": "application/json", "x-goog-api-key": apiKey },
      body: JSON.stringify({
        contents: [{ role: "user", parts: [{ text: prompt }] }],
        generationConfig: {
          temperature: 0,
          maxOutputTokens: 180,
          responseMimeType: "application/json",
          responseSchema: {
            type: "OBJECT",
            properties: {
              ean: { type: "STRING" },
              name: { type: "STRING" },
              brand: { type: "STRING" },
              category: { type: "STRING" },
              subcategory: { type: "STRING" },
            },
            required: ["ean","name","brand","category","subcategory"],
          },
        },
      }),
    });
    if (!response.ok) {
      const code = response.status === 429 ? "gemini_rate_limited" :
        response.status === 403 ? "gemini_permission_denied" :
        response.status === 404 ? "gemini_model_not_found" : "gemini_http_" + response.status;
      return { used: true, error: code, model, input_tokens: 0, output_tokens: 0 };
    }
    const body = await response.json();
    const text = body?.candidates?.[0]?.content?.parts?.map((p: Dict) => p.text || "").join("") || "";
    let parsed: Dict = {};
    try { parsed = JSON.parse(text); } catch {
      const candidate = text.match(/\{[\s\S]*\}/);
      if (candidate) { try { parsed = JSON.parse(candidate[0]); } catch { parsed = {}; } }
    }
    const usage = body?.usageMetadata || {};
    const inputTokens = Number(usage.promptTokenCount || 0);
    const outputTokens = Number(usage.candidatesTokenCount || 0);
    const enriched: Dict = {};
    for (const key of ["ean","name","brand","category","subcategory"]) {
      const value = cleanText(parsed[key]);
      if (fields[key]) continue;
      if (key === "ean") {
        const valid = validGtin(value);
        if (valid && pageExcerpt.includes(valid)) enriched.ean = valid;
      } else if (value) enriched[key] = value;
    }
    return { used: true, error: null, model, input_tokens: inputTokens, output_tokens: outputTokens, fields: enriched };
  } catch (error) {
    return { used: true, error: error instanceof Error && error.name === "AbortError" ? "gemini_timeout" : "gemini_request_failed",
      model, input_tokens: 0, output_tokens: 0 };
  } finally {
    clearTimeout(timer);
  }
}

async function verifyUserOrWorker(req: Request): Promise<"user" | "worker" | null> {
  const token = req.headers.get("x-worker-token") || "";
  if (token) {
    try {
      const response = await dbFetch("rpc/verify_extractor_worker_token", {
        method: "POST",
        body: JSON.stringify({ p_token: token }),
      });
      if (response.ok && (await response.json()) === true) return "worker";
    } catch { /* fall through to user auth */ }
  }

  const auth = req.headers.get("authorization") || "";
  const match = auth.match(/^Bearer\s+(.+)$/i);
  const anon = publishableKey();
  const base = env("SUPABASE_URL");
  if (!match || !anon || !base) return null;
  try {
    const response = await fetch(base + "/auth/v1/user", {
      headers: { "apikey": anon, "Authorization": "Bearer " + match[1] },
    });
    return response.ok ? "user" : null;
  } catch { return null; }
}

async function saveExtraction(record: Dict, run: Dict): Promise<boolean> {
  const response = await dbFetch(
    "product_extractions?on_conflict=url&select=price,currency,price_observed_at,price_observation_status",
    {
      method: "POST",
      headers: { "Prefer": "resolution=merge-duplicates,return=representation" },
      body: JSON.stringify(record),
    },
  );
  if (!response.ok) {
    let detailCode = "unknown";
    try {
      const payload = await response.json();
      if (typeof payload?.code === "string" && /^[0-9A-Z_]{3,20}$/i.test(payload.code)) {
        detailCode = payload.code;
      }
    } catch { /* status remains sufficient when response body is not JSON */ }
    throw new Error("persist_product_failed_" + response.status + "_" + detailCode);
  }
  try {
    const saved = await response.json();
    if (Array.isArray(saved) && saved[0]) {
      record.price = saved[0].price;
      record.currency = saved[0].currency;
      record.price_observed_at = saved[0].price_observed_at;
      record.price_observation_status = saved[0].price_observation_status;
    }
  } catch { /* the persisted database row remains the source of truth */ }
  try {
    await dbFetch("product_extraction_runs", {
      method: "POST",
      headers: { "Prefer": "return=minimal" },
      body: JSON.stringify(run),
    });
  } catch { /* extraction data is already saved */ }
  return true;
}


async function persistUrlFallback(inputUrl: string, errorCode: string): Promise<boolean> {
  const url = validateUrl(inputUrl);
  const domain = url.hostname.toLowerCase().replace(/^www\./, "");
  const fallback = deriveUrlFallbackData(url.toString());
  if (!fallback.name && !fallback.ean) return false;
  const existingResponse = await dbFetch(
    "product_extractions?url=eq." + encodeURIComponent(url.toString()) + "&select=ean,name,status,evidence&limit=1"
  );
  if (!existingResponse.ok) throw new Error("url_fallback_read_" + existingResponse.status);
  const existingRows = await existingResponse.json();
  const now = new Date().toISOString();
  if (Array.isArray(existingRows) && existingRows[0]) {
    const existing = existingRows[0] as Dict;
    const evidence = existing.evidence && typeof existing.evidence === "object" ? { ...existing.evidence } : {};
    const patch: Dict = { evidence, updated_at: now };
    let changed = false;
    if (!existing.name && fallback.name) {
      patch.name = fallback.name;
      evidence.name = { method: "product_url_slug", confidence: 0.62 };
      changed = true;
    }
    if (!existing.ean && fallback.ean) {
      patch.ean = fallback.ean;
      patch.ean_verified = true;
      evidence.ean = { method: "product_url_gtin", confidence: 0.93 };
      changed = true;
    }
    if (changed) {
      evidence.page_fetch_failure = { method: errorCode, source: "url_only_fallback" };
      patch.confidence = confidenceScore(evidence);
      patch.status = existing.status === "complete" ? "complete" : "partial";
      const update = await dbFetch("product_extractions?url=eq." + encodeURIComponent(url.toString()), {
        method: "PATCH", body: JSON.stringify(patch),
      });
      if (!update.ok) throw new Error("url_fallback_update_" + update.status);
    }
    return changed;
  }
  const evidence: Dict = { page_fetch_failure: { method: errorCode, source: "url_only_fallback" } };
  if (fallback.name) evidence.name = { method: "product_url_slug", confidence: 0.62 };
  if (fallback.ean) evidence.ean = { method: "product_url_gtin", confidence: 0.93 };
  const record = {
    url: url.toString(), domain, platform: null,
    ean: fallback.ean || null, ean_verified: Boolean(fallback.ean),
    name: fallback.name || null, brand: null, category: null, subcategory: null,
    image_url: null, price: null, price_observed_at: null,
    price_observation_status: "missing", currency: null, status: "partial",
    confidence: confidenceScore(evidence), evidence, ai_used: false, ai_model: null,
    ai_input_tokens: 0, ai_output_tokens: 0, last_error: errorCode,
    fetched_at: now, updated_at: now,
  };
  const run = {
    url: url.toString(), domain, status: "partial", platform: null, ai_used: false,
    ai_input_tokens: 0, ai_output_tokens: 0, duration_ms: 0, error_code: errorCode,
  };
  return await saveExtraction(record, run);
}

async function extractOne(inputUrl: string, useAi = true, includeEnrichmentExcerpt = false, catalogContext: Dict | null = null): Promise<Dict> {
  const started = Date.now();
  const startUrl = validateUrl(inputUrl);
  const fetched = await fetchHtml(startUrl);
  const finalUrl = fetched.finalUrl;
  const host = finalUrl.hostname.toLowerCase().replace(/^www\./, "");
  const profile = await loadSiteProfile(host);
  const extracted = extractData(fetched.html, finalUrl);
  const fields = extracted.fields;
  const platform = detectPlatform(fetched.html, new Headers(), profile?.platform);
  const evidence = extracted.evidence;
  const urlFallback = deriveUrlFallbackData(finalUrl.toString());
  if (!fields.name && urlFallback.name) {
    fields.name = urlFallback.name;
    evidence.name = { method: "product_url_slug", confidence: 0.62 };
  }
  if (!fields.ean && urlFallback.ean) {
    fields.ean = urlFallback.ean;
    evidence.ean = { method: "product_url_gtin", confidence: 0.93 };
  }

  if (catalogContext) {
    const path = Array.isArray(catalogContext.breadcrumb_path)
      ? catalogContext.breadcrumb_path.map((value: unknown) => cleanText(value)).filter(Boolean).slice(-6)
      : [];
    const contextName = cleanText(catalogContext.category_name);
    const categoryFromPath = path.length >= 2 ? path[path.length - 2] : (path[0] || contextName);
    const subcategoryFromPath = path.length >= 2 ? path[path.length - 1] : "";
    const pathSource = String(catalogContext.breadcrumb_source || "validated_catalog_listing");
    const isHtmlBreadcrumb = pathSource === "html_breadcrumbs";
    const pathMethod = isHtmlBreadcrumb ? "discovered_catalog_breadcrumbs" : "discovered_catalog_url_path";
    const pathConfidence = isHtmlBreadcrumb ? 0.78 : 0.70;
    const provenance = {
      category_id: String(catalogContext.category_id || ""),
      category_url: String(catalogContext.category_url || ""),
      source: pathSource,
    };
    if (!fields.category && categoryFromPath) {
      fields.category = categoryFromPath;
      evidence.category = {
        method: path.length >= 2 ? pathMethod : "discovered_catalog_category",
        confidence: path.length >= 2 ? pathConfidence : 0.68,
        ...provenance,
      };
    }
    const normalizeLabel = (value: unknown) => String(value || "").normalize("NFD")
      .replace(/[\u0300-\u036f]/g, "").toLowerCase().trim();
    const existingCategoryMatchesPath = path.length >= 2 && fields.category &&
      normalizeLabel(fields.category) === normalizeLabel(path[path.length - 2]);
    if (!fields.subcategory && subcategoryFromPath && (!fields.category || existingCategoryMatchesPath)) {
      fields.subcategory = subcategoryFromPath;
      evidence.subcategory = {
        method: pathMethod,
        confidence: pathConfidence,
        ...provenance,
      };
    }
  }

  const excerpt = visibleText(fetched.html);
  const needsAi = ["ean","name","brand","category","subcategory"].some((key) => !fields[key]);
  const ai = useAi && needsAi
    ? await geminiFallback(finalUrl.toString(), fields, excerpt)
    : { used: false, error: null, input_tokens: 0, output_tokens: 0 };

  if (ai.fields) {
    for (const [key, value] of Object.entries(ai.fields)) {
      if (!fields[key] && value) {
        fields[key] = value;
        evidence[key] = { method: "gemini_evidence_limited_fallback", confidence: 0.62 };
      }
    }
  }

  const required = ["ean","name","brand","category","subcategory"];
  const missing = required.filter((key) => !fields[key]);
  const status = missing.length === 0 ? "complete" : "partial";
  const confidence = confidenceScore(evidence);
  const fetchedAt = new Date().toISOString();
  const record = {
    url: finalUrl.toString(),
    domain: host,
    platform,
    ean: fields.ean || null,
    ean_verified: Boolean(validGtin(fields.ean)),
    name: fields.name || null,
    brand: fields.brand || null,
    category: fields.category || null,
    subcategory: fields.subcategory || null,
    image_url: fields.image_url || null,
    price: fields.price ?? null,
    price_observed_at: fields.price != null && Number(fields.price) > 0 ? fetchedAt : null,
    price_observation_status: fields.price != null && Number(fields.price) > 0
      ? "observed"
      : evidence.price?.method === "out_of_stock" ? "out_of_stock"
      : evidence.price?.method === "quote_required" ? "quote_required"
      : evidence.price?.method === "price_unpublished" ? "price_unpublished"
      : fields.price == null ? "missing" : "nonpositive",
    currency: fields.currency || null,
    status,
    confidence,
    evidence,
    ai_used: Boolean(ai.used),
    ai_model: ai.model || null,
    ai_input_tokens: Number(ai.input_tokens || 0),
    ai_output_tokens: Number(ai.output_tokens || 0),
    last_error: ai.error || null,
    fetched_at: fetchedAt,
    updated_at: fetchedAt,
  };
  const run = {
    url: finalUrl.toString(),
    domain: host,
    status,
    platform,
    ai_used: Boolean(ai.used),
    ai_model: ai.model || null,
    ai_input_tokens: Number(ai.input_tokens || 0),
    ai_output_tokens: Number(ai.output_tokens || 0),
    duration_ms: Date.now() - started,
    error_code: ai.error || null,
  };
  try {
    await dbFetch("rpc/record_site_profile_observation", {
      method: "POST",
      body: JSON.stringify({
        p_domain: host,
        p_platform: platform,
        p_evidence: evidence,
      }),
    });
  } catch { /* extraction remains valid if profile learning fails */ }

  const persisted = await saveExtraction(record, run);
  return {
    ...record,
    missing_fields: missing,
    ai_error: ai.error || null,
    persisted,
    diagnostics: extracted.platformHints,
    ...(includeEnrichmentExcerpt ? { enrichment_excerpt: excerpt } : {}),
  };
}

async function enqueue(urls: string[]): Promise<Dict> {
  const normalized = [...new Set(urls.map((raw) => validateUrl(raw).toString()))];
  if (!normalized.length) throw new Error("no_valid_urls");
  if (normalized.length > 100) throw new Error("maximum_100_urls_per_enqueue");
  const rows = normalized.map((url) => ({
    url, status: "pending", attempts: 0, max_attempts: 5,
    next_attempt_at: new Date().toISOString(), locked_at: null,
    last_error: null, updated_at: new Date().toISOString(),
  }));
  const response = await dbFetch("product_extraction_queue?on_conflict=url", {
    method: "POST",
    headers: { "Prefer": "resolution=merge-duplicates,return=representation" },
    body: JSON.stringify(rows),
  });
  if (!response.ok) throw new Error("enqueue_failed_" + response.status);
  const saved = await response.json();
  return { queued: Array.isArray(saved) ? saved.length : normalized.length, urls: normalized };
}

function nextGeminiBudgetReset(): string {
  const retryAt=new Date();
  retryAt.setUTCDate(retryAt.getUTCDate()+1);
  retryAt.setUTCHours(0,5,0,0);
  return retryAt.toISOString();
}
async function enqueueProductEnrichment(url:string,domain:string,pageExcerpt:string,missingFields:string[]):Promise<boolean>{
  const missing=[...new Set(missingFields)].filter((key)=>["ean","name","brand","category","subcategory"].includes(key));
  const excerpt=String(pageExcerpt||"").slice(0,MAX_AI_CHARS);
  if(!url||!domain||!missing.length||!excerpt)return false;
  const now=new Date().toISOString();
  const response=await dbFetch("product_enrichment_queue?on_conflict=url",{
    method:"POST",headers:{"Prefer":"resolution=merge-duplicates,return=minimal"},
    body:JSON.stringify([{url,domain,page_excerpt:excerpt,missing_fields:missing,status:"pending",
      attempts:0,max_attempts:8,next_attempt_at:now,locked_at:null,last_error:null,updated_at:now}]),
  });
  if(!response.ok)throw new Error("enqueue_product_enrichment_"+response.status);
  return true;
}
async function processEnrichmentQueue(batchSize:number):Promise<Dict>{
  const size=Math.max(1,Math.min(2,Math.trunc(batchSize||1)));
  const claimedResponse=await dbFetch("rpc/claim_product_enrichment_jobs",{
    method:"POST",body:JSON.stringify({p_limit:size}),
  });
  if(!claimedResponse.ok)throw new Error("enrichment_claim_failed_"+claimedResponse.status);
  const claimed=await claimedResponse.json();
  const jobs=Array.isArray(claimed)?claimed:[];
  const results:Dict[]=[];
  for(const job of jobs){
    const startedAt=Date.now();
    try{
      const productResponse=await dbFetch("product_extractions?url=eq."+encodeURIComponent(job.url)+"&select=*&limit=1");
      if(!productResponse.ok)throw new Error("enrichment_product_read_"+productResponse.status);
      const products=await productResponse.json();
      if(!Array.isArray(products)||!products.length){
        await dbFetch("product_enrichment_queue?id=eq."+encodeURIComponent(job.id),{
          method:"PATCH",body:JSON.stringify({status:"failed",locked_at:null,last_error:"product_record_not_found",
            page_excerpt:"",updated_at:new Date().toISOString()}),
        });
        results.push({id:job.id,url:job.url,status:"failed",error:"product_record_not_found"});
        continue;
      }
      const record=products[0] as Dict;
      const fields:Dict={ean:record.ean||"",name:record.name||"",brand:record.brand||"",
        category:record.category||"",subcategory:record.subcategory||""};
      const missingBefore=["ean","name","brand","category","subcategory"].filter((key)=>!fields[key]);
      if(!missingBefore.length){
        await dbFetch("product_enrichment_queue?id=eq."+encodeURIComponent(job.id),{
          method:"PATCH",body:JSON.stringify({status:"completed",locked_at:null,last_error:null,page_excerpt:"",
            missing_fields:[],updated_at:new Date().toISOString()}),
        });
        results.push({id:job.id,url:job.url,status:"already_complete"});
        continue;
      }
      const ai=await geminiFallback(String(job.url),fields,String(job.page_excerpt||""));
      const aiError=String(ai.error||"");
      if(aiError==="gemini_daily_budget_exhausted_or_unavailable"||aiError==="gemini_api_key_not_configured"){
        const retryAt=nextGeminiBudgetReset();
        await dbFetch("product_enrichment_queue?id=eq."+encodeURIComponent(job.id),{
          method:"PATCH",body:JSON.stringify({status:"pending",attempts:Math.max(0,Number(job.attempts||1)-1),
            locked_at:null,last_error:aiError,next_attempt_at:retryAt,updated_at:new Date().toISOString()}),
        });
        results.push({id:job.id,url:job.url,status:"deferred_until_budget_reset",retry_at:retryAt,error:aiError});
        continue;
      }
      const retryable=/^(gemini_rate_limited|gemini_timeout|gemini_request_failed|gemini_http_(408|429|500|502|503|504))$/.test(aiError);
      if(retryable){
        const attempts=Number(job.attempts||1),maxAttempts=Number(job.max_attempts||8);
        const nextStatus=attempts>=maxAttempts?"failed":"pending";
        const delayMinutes=Math.min(360,Math.pow(2,Math.max(0,attempts-1)));
        await dbFetch("product_enrichment_queue?id=eq."+encodeURIComponent(job.id),{
          method:"PATCH",body:JSON.stringify({status:nextStatus,locked_at:null,last_error:aiError,
            next_attempt_at:new Date(Date.now()+delayMinutes*60_000).toISOString(),updated_at:new Date().toISOString()}),
        });
        results.push({id:job.id,url:job.url,status:nextStatus,error:aiError});
        continue;
      }
      if(aiError){
        await dbFetch("product_extractions?url=eq."+encodeURIComponent(job.url),{
          method:"PATCH",body:JSON.stringify({last_error:aiError,updated_at:new Date().toISOString()}),
        });
        await dbFetch("product_enrichment_queue?id=eq."+encodeURIComponent(job.id),{
          method:"PATCH",body:JSON.stringify({status:"failed",locked_at:null,last_error:aiError,page_excerpt:"",
            updated_at:new Date().toISOString()}),
        });
        results.push({id:job.id,url:job.url,status:"failed",error:aiError});
        continue;
      }
      const evidence=record.evidence&&typeof record.evidence==="object"?{...record.evidence}:{};
      for(const [key,value] of Object.entries(ai.fields||{})){
        if(!fields[key]&&value){
          fields[key]=value;
          evidence[key]={method:"gemini_evidence_limited_fallback",confidence:0.62};
        }
      }
      const missing=["ean","name","brand","category","subcategory"].filter((key)=>!fields[key]);
      const status=missing.length?"partial":"complete";
      const now=new Date().toISOString();
      const update={
        ean:fields.ean||null,ean_verified:Boolean(validGtin(fields.ean)),
        name:fields.name||null,brand:fields.brand||null,category:fields.category||null,
        subcategory:fields.subcategory||null,status,confidence:confidenceScore(evidence),evidence,
        ai_used:Boolean(ai.used)||Boolean(record.ai_used),ai_model:ai.model||record.ai_model||null,
        ai_input_tokens:Number(record.ai_input_tokens||0)+Number(ai.input_tokens||0),
        ai_output_tokens:Number(record.ai_output_tokens||0)+Number(ai.output_tokens||0),
        last_error:missing.length?"ai_returned_no_new_evidence":null,updated_at:now,fetched_at:now,
      };
      const updateResponse=await dbFetch("product_extractions?url=eq."+encodeURIComponent(job.url),{
        method:"PATCH",body:JSON.stringify(update),
      });
      if(!updateResponse.ok)throw new Error("enrichment_product_update_"+updateResponse.status);
      try{
        await dbFetch("product_extraction_runs",{
          method:"POST",headers:{"Prefer":"return=minimal"},
          body:JSON.stringify({url:job.url,domain:job.domain,status,platform:record.platform,ai_used:Boolean(ai.used),
            ai_model:ai.model||null,ai_input_tokens:Number(ai.input_tokens||0),ai_output_tokens:Number(ai.output_tokens||0),
            duration_ms:Date.now()-startedAt,error_code:missing.length?"ai_returned_no_new_evidence":null}),
        });
      }catch{/* persisted product fields remain the source of truth */}
      const queueResponse=await dbFetch("product_enrichment_queue?id=eq."+encodeURIComponent(job.id),{
        method:"PATCH",body:JSON.stringify({status:"completed",locked_at:null,last_error:null,page_excerpt:"",
          missing_fields:missing,updated_at:now}),
      });
      if(!queueResponse.ok)throw new Error("enrichment_queue_update_"+queueResponse.status);
      results.push({id:job.id,url:job.url,status:"completed",product_status:status,fields_missing:missing,
        ai_used:Boolean(ai.used),duration_ms:Date.now()-startedAt});
    }catch(error){
      const code=error instanceof Error?error.message.slice(0,120):"unknown_error";
      const attempts=Number(job.attempts||1),maxAttempts=Number(job.max_attempts||8);
      const nextStatus=attempts>=maxAttempts?"failed":"pending";
      const delayMinutes=Math.min(360,Math.pow(2,Math.max(0,attempts-1)));
      await dbFetch("product_enrichment_queue?id=eq."+encodeURIComponent(job.id),{
        method:"PATCH",body:JSON.stringify({status:nextStatus,locked_at:null,last_error:code,
          next_attempt_at:new Date(Date.now()+delayMinutes*60_000).toISOString(),updated_at:new Date().toISOString()}),
      });
      results.push({id:job.id,url:job.url,status:nextStatus,error:code});
    }
  }
  return {claimed:jobs.length,results};
}
async function processQueue(batchSize: number, enrichmentBatchSize = 1): Promise<Dict> {
  const size = Math.max(1, Math.min(5, Math.trunc(batchSize || 2)));
  const admissionResponse = await dbFetch("rpc/admit_site_product_candidates", {
    method: "POST",
    body: JSON.stringify({ p_limit: size, p_backlog_limit: 10_000 }),
  });
  if (!admissionResponse.ok) throw new Error("product_candidate_admission_failed_" + admissionResponse.status);
  const admitted = Number(await admissionResponse.json()) || 0;
  const claimedResponse = await dbFetch("rpc/claim_product_extraction_jobs", {
    method: "POST",
    body: JSON.stringify({ p_limit: size }),
  });
  if (!claimedResponse.ok) throw new Error("queue_claim_failed_" + claimedResponse.status);
  const claimed = await claimedResponse.json();
  const jobs = Array.isArray(claimed) ? claimed : [];
  const results: Dict[] = [];
  for (const job of jobs) {
    const startedAt = Date.now();
    try {
      // Catalog labels come from a previously validated listing page.
      // Deterministic extraction never waits on the AI budget.
      const catalogContext = await loadCatalogCategoryContext(job.category_id ? String(job.category_id) : null);
      const data = await extractOne(job.url, false, true, catalogContext);
      let enrichmentQueued = false;
      const missingFields = Array.isArray(data.missing_fields) ? data.missing_fields.map(String) : [];
      if (data.persisted && missingFields.length) {
        enrichmentQueued = await enqueueProductEnrichment(
          String(data.url || job.url), String(data.domain || new URL(job.url).hostname),
          String(data.enrichment_excerpt || ""), missingFields,
        );
      }
      const queueResponse = await dbFetch("product_extraction_queue?id=eq." + encodeURIComponent(job.id), {
        method: "PATCH",
        body: JSON.stringify({ status:"completed",locked_at:null,last_error:null,updated_at:new Date().toISOString() }),
      });
      if (!queueResponse.ok) throw new Error("product_queue_complete_" + queueResponse.status);
      results.push({id:job.id,status:"completed",url:job.url,product_status:data.status,
        fields_missing:missingFields,enrichment_queued:enrichmentQueued,
        diagnostics:data.diagnostics||{}});
    } catch (error) {
      const code = error instanceof Error ? error.message.slice(0,120) : "unknown_error";
      // Persist only product identifiers/name explicitly encoded in the URL when fetching fails.
      try { await persistUrlFallback(job.url, code); } catch { /* preserve the worker retry path */ }
      let failedDomain = "";
      try { failedDomain = new URL(job.url).hostname.toLowerCase().replace(/^www\\./, ""); } catch { /* invalid URL already logged below */ }
      try {
        await dbFetch("product_extraction_runs", {
          method:"POST",headers:{"Prefer":"return=minimal"},
          body:JSON.stringify({url:job.url,domain:failedDomain||"unknown",status:"failed",
            platform:null,ai_used:false,ai_input_tokens:0,ai_output_tokens:0,
            duration_ms:Date.now()-startedAt,error_code:code}),
        });
      } catch { /* queue state remains the source of truth */ }
      const attempts=Number(job.attempts||1);
      // Access-denied and not-found responses are terminal; do not repeatedly
      // hit stores that block scraping or product URLs that no longer exist.
      const permanentHttpFailure=/^http_(401|403|404)(?:$|_)/i.test(code);
      // Empty HTTP 200 bodies are retried once, then stopped to avoid
      // repeatedly requesting a store that consistently returns no content.
      const repeatedEmptyResponse=code==="empty_response" && attempts>=2;
      const nextStatus=(permanentHttpFailure||repeatedEmptyResponse||attempts>=Number(job.max_attempts||5))?"failed":"pending";
      const delayMinutes=Math.min(60,Math.pow(2,Math.max(0,attempts-1)));
      await dbFetch("product_extraction_queue?id=eq."+encodeURIComponent(job.id),{
        method:"PATCH",body:JSON.stringify({status:nextStatus,locked_at:null,last_error:code,
          next_attempt_at:new Date(Date.now()+delayMinutes*60_000).toISOString(),updated_at:new Date().toISOString()}),
      });
      results.push({id:job.id,status:nextStatus,url:job.url,error:code});
    }
  }
  const enrichmentLimit=Math.max(0,Math.min(2,Math.trunc(enrichmentBatchSize)));
  const enrichment=enrichmentLimit?await processEnrichmentQueue(enrichmentLimit):{claimed:0,results:[]};
  return {admitted,claimed:jobs.length,results,enrichment};
}
Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS_HEADERS });
  if (req.method === "GET") {
    return json({ service: "universal-product-extractor", version: "1.0.0", actions: ["extract","enqueue"], worker: "scheduled" });
  }
  if (req.method !== "POST") return json({ error: "method_not_allowed" }, 405);

  const actor = await verifyUserOrWorker(req);
  if (!actor) return json({ error: "unauthorized" }, 401);

  let body: Dict;
  try {
    const raw = await req.text();
    if (raw.length > 60_000) return json({ error: "request_too_large" }, 413);
    body = JSON.parse(raw);
  } catch { return json({ error: "invalid_json" }, 400); }

  const action = String(body.action || "extract");
  try {
    if (action === "process") {
      if (actor !== "worker") return json({ error: "worker_only" }, 403);
      return json(await processQueue(Number(body.batch_size || 2), Number(body.enrichment_batch_size ?? 1)));
    }
    if (actor !== "user") return json({ error: "user_auth_required" }, 403);
    if (action === "enqueue") {
      if (!Array.isArray(body.urls)) return json({ error: "urls_array_required" }, 400);
      return json(await enqueue(body.urls.map(String)));
    }
    if (action === "extract") {
      if (typeof body.url !== "string") return json({ error: "url_required" }, 400);
      const useAi = body.use_ai !== false;
      return json(await extractOne(body.url, useAi));
    }
    return json({ error: "unknown_action" }, 400);
  } catch (error) {
    const code = error instanceof Error ? error.message : "unexpected_error";
    const clientError = /invalid_url|unsupported_protocol|credentials|private_host|ipv6_literal|nonstandard_port|maximum_100|no_valid_urls|url_required/.test(code);
    return json({ error: code }, clientError ? 400 : 502);
  }
});
