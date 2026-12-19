// Site Catalog Discovery Worker
// Discovers real catalog categories, pagination and product URLs.
// Deterministic only: no Gemini calls, no CAPTCHA/access-control bypass.
type Dict = Record<string, any>;

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "content-type, x-worker-token",
  "Access-Control-Allow-Methods": "GET, POST, OPTIONS",
};
const MAX_BYTES = 4_000_000;
const USER_AGENT = "UniversalProductDiscovery/1.0";
const robotsCache = new Map<string, { allowed: boolean; rules: Array<{path:string; allow:boolean}> }>();

function json(data: unknown, status = 200) {
  return new Response(JSON.stringify(data), {
    status,
    headers: { ...CORS, "Content-Type": "application/json; charset=utf-8" },
  });
}
function env(name: string): string { return (Deno.env.get(name) || "").trim(); }
function getServiceKey(): string {
  const direct = env("SUPABASE_SERVICE_ROLE_KEY") || env("SUPABASE_SECRET_KEY");
  if (direct) return direct;
  for (const keyName of ["SUPABASE_SECRET_KEYS"]) {
    try {
      const parsed = JSON.parse(env(keyName));
      if (parsed && typeof parsed.default === "string") return parsed.default;
      if (typeof parsed === "string") return parsed;
    } catch { /* old key format is handled above */ }
  }
  return "";
}
function normalizeDomain(value: string): string {
  return value.toLowerCase().trim().replace(/^www\./, "").replace(/\.$/, "");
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
function safeUrl(input: string, base: URL, domain: string): URL {
  let url: URL;
  try { url = new URL(input, base); } catch { throw new Error("invalid_url"); }
  if (!["https:", "http:"].includes(url.protocol)) throw new Error("unsupported_protocol");
  if (url.username || url.password) throw new Error("url_credentials_not_allowed");
  if (url.port && url.port !== "80" && url.port !== "443") throw new Error("nonstandard_port_not_allowed");
  const host = url.hostname.toLowerCase().replace(/^\[|\]$/g, "");
  if (!host || host === "localhost" || host.endsWith(".localhost") || host.endsWith(".local") ||
      host.endsWith(".internal") || host.endsWith(".test") || host.endsWith(".invalid") ||
      host === "metadata.google.internal" || host === "169.254.169.254" ||
      host.includes(":") || isPrivateIPv4(host)) throw new Error("private_host_not_allowed");
  const root = normalizeDomain(domain);
  if (host !== root && !host.endsWith("." + root) && root !== host.replace(/^www\./, "")) {
    throw new Error("offsite_url_rejected");
  }
  url.hash = "";
  return url;
}
function decode(value: string): string {
  return value.replace(/&nbsp;|&#160;/gi, " ").replace(/&amp;/gi, "&")
    .replace(/&quot;/gi, '"').replace(/&#39;|&apos;/gi, "'")
    .replace(/&lt;/gi, "<").replace(/&gt;/gi, ">")
    .replace(/&#x([0-9a-f]+);/gi, (_m, h) => String.fromCharCode(parseInt(h, 16)))
    .replace(/&#(\d+);/g, (_m, n) => String.fromCharCode(parseInt(n, 10)));
}
function textOf(html: string): string {
  return decode(html.replace(/<script\b[\s\S]*?<\/script\s*>/gi, " ")
    .replace(/<style\b[\s\S]*?<\/style\s*>/gi, " ")
    .replace(/<[^>]*>/g, " ").replace(/\s+/g, " ")).trim().slice(0, 240);
}
function attrs(raw: string): Dict {
  const out: Dict = {};
  const re = /([a-zA-Z_:][a-zA-Z0-9_:.-]*)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))/g;
  let m: RegExpExecArray | null;
  while ((m = re.exec(raw))) out[m[1].toLowerCase()] = decode(m[2] ?? m[3] ?? m[4] ?? "");
  return out;
}
function normalizeUrl(input: URL): string {
  const url = new URL(input.toString());
  url.hash = "";
  url.hostname = url.hostname.toLowerCase().replace(/^www\./, "");
  if ((url.protocol === "https:" && url.port === "443") || (url.protocol === "http:" && url.port === "80")) url.port = "";
  for (const key of [...url.searchParams.keys()]) {
    const k = key.toLowerCase();
    if (k.startsWith("utm_") || ["gclid","fbclid","yclid","mc_cid","mc_eid","ref","referrer",
      "sort","sort_by","order","view","filter","filters"].includes(k) || k.startsWith("filter.")) {
      url.searchParams.delete(key);
    }
  }
  url.pathname = url.pathname.replace(/\/{2,}/g, "/").replace(/\/+$/, "") || "/";
  url.searchParams.sort();
  return url.toString();
}
function productFingerprintUrl(input: URL | string): string {
  const url = new URL(input instanceof URL ? input.toString() : input);
  // Seller/SKU/variant parameters often identify an offer or variant of the same
  // product detail page, not a different product listing.
  const variantKeys = new Set([
    "seller", "skuid", "sku_id", "sc", "affiliateid", "affiliate_id",
    "variant", "variant_id", "store", "store_id", "entry_category_id", "entry_path",
  ]);
  for (const key of [...url.searchParams.keys()]) {
    if (variantKeys.has(key.toLowerCase())) url.searchParams.delete(key);
  }
  return normalizeUrl(url);
}
function normalizeProductFingerprint(value: unknown): string {
  const raw = String(value || "").trim();
  if (!raw) return "";
  try { return productFingerprintUrl(new URL(raw)); }
  catch { return raw; }
}
function pageNumber(url: URL): number {
  const path = url.pathname.match(/\/(?:page|pagina|p)\/(\d+)(?:\/|$)/i);
  if (path) return Number(path[1]);
  for (const key of ["page","pagina","p","page_number","pageNumber","product-page"]) {
    const value = url.searchParams.get(key);
    if (value && /^\d+$/.test(value)) return Number(value);
  }
  const start = Number(url.searchParams.get("start") || url.searchParams.get("offset"));
  const limit = Number(url.searchParams.get("limit"));
  if (Number.isFinite(start) && start > 0 && Number.isFinite(limit) && limit > 0) return Math.floor(start / limit) + 1;
  return 1;
}
function categoryRoot(url: URL): string {
  const root = new URL(url.toString());
  root.hash = "";
  root.pathname = root.pathname.replace(/\/(?:page|pagina|p)\/\d+\/?$/i, "/").replace(/\/+$/, "") || "/";
  for (const key of [...root.searchParams.keys()]) {
    if (/^(page|pagina|p|page_number|pagenumber|product-page|start|offset|limit)$/i.test(key)) root.searchParams.delete(key);
  }
  return normalizeUrl(root);
}
function isPromo(url: URL, title: string): boolean {
  const value = decode(url.pathname + " " + title).toLowerCase().replace(/[_-]+/g, " ");
  return /(^|[\s/])(navidad|christmas|promociones?|promos?|ofertas?|rebajas|liquidaci[oó]n|outlet|cyber(?:monday)?|black friday|hot sale|temporada|regalos?|gift cards?|sale|landing|banners?|folletos?)(?=$|[\s/])/i.test(value);
}
function isUtility(url: URL, title = ""): boolean {
  const pathMatch = /(^|\/)(carrito|cart|checkout|login|logout|account|cuenta|contacto?|blog|search|buscar|faq|ayuda|politicas?|envios?|devoluciones?|wishlist|favoritos|marcas?|brands?|descargas?|downloads?|app-download|medios?-pago|medios?-de-pago|metodos?-de-pago|pagos?|institucional|nosotros|about|company|preguntas-frecuentes|como-comprar|formas-de-entrega|formas-de-pago|sucursales|terminos|privacidad|legales)(\/|$)/i.test(url.pathname);
  const titleText = decode(title).toLowerCase().replace(/[^\p{L}\p{N}\s]/gu," ").replace(/\s+/g," ").trim();
  const titleMatch = /^(mi carrito|carrito|descargar app(?: .*)?|descargas?|download(?: the)? app|medios de pago|formas de pago|mi cuenta|iniciar sesion|iniciar sesión)$/.test(titleText);
  const utilityQuery = ["carrito","cart","checkout","logout","login"].some((key)=>url.searchParams.has(key));
  return pathMatch || titleMatch || utilityQuery;
}
function pathDepth(url: URL): number { return url.pathname.split("/").filter(Boolean).length; }
function categoryPathHint(url: URL): boolean {
  if (/productclusterids/i.test(url.search)) return true;
  return /(^|\/)(categorias?|categoria-producto|category|categories|collections?|departamentos?|department|rubros?|familias?|catalogo|catalog)(\/|$)/i.test(url.pathname);
}
function productScore(url: URL, classHints = "", title = ""): number {
  let score = 0;
  if (/\/(producto|productos|product|products|item|articulo|articulos|p|dp|sku)\/[^/]+/i.test(url.pathname)) score += 3;
  // VTEX product details commonly end in /<slug>/p; Magento exposes catalog/product/view.
  if (/\/[^/]+\/p\/?$/i.test(url.pathname) || /\/(?:catalog\/)?product\/view(?:\/|$)/i.test(url.pathname)) score += 3;
  if (/\/[^/]+-\d+\.html$/i.test(url.pathname)) score += 3;
  if (/[?&](sku|ean|gtin|product_id|id_product)=/i.test(url.search)) score += 2;
  if (/\b(product-card|product-item|product__|productbox|product_box|item-product|js-product|vtex-product-summary)\b/i.test(classHints)) score += 2;
  if (title.trim().length >= 8 && title.trim().length <= 120) score += 1;
  return score;
}
function categoryScore(url: URL, title: string, classHints = ""): number {
  if (isPromo(url, title) || isUtility(url)) return -10;
  if (categoryPathHint(url)) return 5;
  const navigationEvidence = /\b(nav|menu|category|categor|depart|collection|rubro|mega-menu|sidebar-category)\b/i.test(classHints);
  if (navigationEvidence && pathDepth(url) >= 1 && pathDepth(url) <= 4 &&
      title.trim().length >= 2 && title.trim().length <= 70) return 3;
  return -10;
}
type Anchor = { url: URL; title: string; rel: string; classHints: string; parentHints: string };
function anchors(html: string, base: URL, domain: string): Anchor[] {
  const out: Anchor[] = [];
  const re = /<a\b([^>]*)>([\s\S]*?)<\/a\s*>/gi;
  let m: RegExpExecArray | null;
  while ((m = re.exec(html)) && out.length < 450) {
    const a = attrs(m[1]);
    if (!a.href || /^(javascript:|mailto:|tel:|data:)/i.test(a.href)) continue;
    let url: URL;
    try { url = safeUrl(a.href, base, domain); } catch { continue; }
    const title = textOf(m[2]) || String(a.title || a["aria-label"] || "").trim().slice(0, 160);
    const parent = html.slice(Math.max(0, m.index - 420), m.index);
    const parentHints = ((parent.match(/class\s*=\s*["'][^"']+["']/gi) || []).slice(-5).join(" ")).slice(-500);
    out.push({ url, title, rel: String(a.rel || "").toLowerCase(), classHints: String(a.class || ""), parentHints });
  }
  return out;
}
async function fetchPage(input: URL, domain: string): Promise<{html:string; url:URL; status:number; contentType:string; headers:Headers}> {
  let current = input;
  for (let hop = 0; hop <= 4; hop++) {
    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), 10_000);
    let response: Response;
    try {
      response = await fetch(current.toString(), {
        method: "GET", redirect: "manual", signal: controller.signal,
        headers: { "Accept": "text/html,application/xhtml+xml,application/xml,text/xml,application/json;q=0.9,*/*;q=0.5",
          "Accept-Language": "es-AR,es;q=0.9,en;q=0.7", "User-Agent": USER_AGENT },
      });
    } catch (e) {
      clearTimeout(timer);
      throw new Error(e instanceof Error && e.name === "AbortError" ? "fetch_timeout" : "fetch_failed");
    }
    clearTimeout(timer);
    if ([301,302,303,307,308].includes(response.status)) {
      const location = response.headers.get("location");
      if (!location || hop === 4) throw new Error("redirect_limit");
      current = safeUrl(location, current, domain);
      continue;
    }
    if (!response.ok) throw new Error("http_" + response.status);
    const contentType = response.headers.get("content-type") || "";
    if (!/(text\/html|xhtml|xml|text\/plain|application\/json|\+json)/i.test(contentType)) throw new Error("not_html_content");
    const reader = response.body?.getReader();
    if (!reader) throw new Error("empty_response");
    const chunks: Uint8Array[] = [];
    let total = 0;
    try {
      while (true) {
        const part = await reader.read();
        if (part.done) break;
        total += part.value.byteLength;
        if (total > MAX_BYTES) { await reader.cancel(); throw new Error("page_too_large"); }
        chunks.push(part.value);
      }
    } finally { try { reader.releaseLock(); } catch { /* ignored */ } }
    const merged = new Uint8Array(total);
    let offset = 0;
    for (const chunk of chunks) { merged.set(chunk, offset); offset += chunk.byteLength; }
    return { html: new TextDecoder().decode(merged), url: current, status: response.status, contentType, headers: response.headers };
  }
  throw new Error("redirect_limit");
}
function robotsPatternMatches(path: string, pattern: string): boolean {
  const clean = pattern.replace(/\*+/g, ".*").replace(/\$/g, "$");
  try { return new RegExp("^" + clean, "i").test(path); } catch { return path.startsWith(pattern.replace(/\*/g, "")); }
}
async function robotsAllowed(url: URL): Promise<boolean> {
  const key = url.origin;
  const cached = robotsCache.get(key);
  if (cached) {
    const matching = cached.rules.filter((r) => robotsPatternMatches(url.pathname + url.search, r.path))
      .sort((a,b) => b.path.length - a.path.length);
    return matching.length ? matching[0].allow : cached.allowed;
  }
  const rules: Array<{path:string;allow:boolean}> = [];
  let allowed = true;
  try {
    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), 4_000);
    const response = await fetch(new URL("/robots.txt", url.origin), {
      redirect: "manual", signal: controller.signal, headers: { "User-Agent": USER_AGENT },
    });
    clearTimeout(timer);
    if (response.status === 401 || response.status === 403) allowed = false;
    else if (response.ok) {
      const raw = (await response.text()).slice(0, 100_000);
      let agents: string[] = [];
      let groupRules: Array<{path:string;allow:boolean}> = [];
      const groups: Array<{agents:string[];rules:Array<{path:string;allow:boolean}>}> = [];
      for (const line of raw.split(/\r?\n/)) {
        const row = line.split("#")[0].trim();
        if (!row) continue;
        const sep = row.indexOf(":");
        if (sep < 0) continue;
        const keyName = row.slice(0,sep).trim().toLowerCase();
        const value = row.slice(sep+1).trim();
        if (keyName === "user-agent") {
          if (groupRules.length) { groups.push({agents, rules:groupRules}); agents=[]; groupRules=[]; }
          agents.push(value.toLowerCase());
        } else if ((keyName === "disallow" || keyName === "allow") && agents.length && value) {
          groupRules.push({ path:value, allow:keyName === "allow" });
        }
      }
      if (agents.length) groups.push({agents, rules:groupRules});
      const applicable = groups.filter((g) => g.agents.includes("*") ||
        g.agents.some((a) => USER_AGENT.toLowerCase().includes(a)));
      for (const group of applicable) rules.push(...group.rules);
    }
  } catch { /* temporary robots fetch errors do not trigger retries or bypass page-level blocks */ }
  robotsCache.set(key, { allowed, rules });
  const matching = rules.filter((r) => robotsPatternMatches(url.pathname + url.search, r.path))
    .sort((a,b) => b.path.length - a.path.length);
  return matching.length ? matching[0].allow : allowed;
}
async function dbFetch(path: string, options: RequestInit = {}): Promise<Response> {
  const base = env("SUPABASE_URL");
  const key = getServiceKey();
  if (!base || !key) throw new Error("supabase_service_key_missing");
  const headers = new Headers(options.headers || {});
  headers.set("apikey", key);
  headers.set("Authorization", "Bearer " + key);
  headers.set("Content-Type", "application/json");
  return await fetch(base + "/rest/v1/" + path, { ...options, headers });
}
async function dbRows(path: string): Promise<Dict[]> {
  const response = await dbFetch(path);
  if (!response.ok) throw new Error("database_read_" + response.status);
  const data = await response.json();
  return Array.isArray(data) ? data : [];
}
async function insertRows(path: string, rows: Dict[], conflict: string): Promise<void> {
  if (!rows.length) return;
  const response = await dbFetch(path + "?on_conflict=" + encodeURIComponent(conflict), {
    method:"POST", headers:{"Prefer":"resolution=ignore-duplicates,return=minimal"}, body:JSON.stringify(rows),
  });
  if (!response.ok) throw new Error("database_insert_" + response.status);
}
async function verifyWorker(req: Request): Promise<boolean> {
  const token = req.headers.get("x-worker-token") || "";
  if (!token) return false;
  try {
    const response = await dbFetch("rpc/verify_extractor_worker_token", {
      method:"POST", body:JSON.stringify({p_token:token}),
    });
    return response.ok && (await response.json()) === true;
  } catch { return false; }
}
function pageTitle(html: string): string {
  const h1 = /<h1\b[^>]*>([\s\S]*?)<\/h1\s*>/i.exec(html);
  const title = h1?.[1] || /<title\b[^>]*>([\s\S]*?)<\/title\s*>/i.exec(html)?.[1] || "";
  return textOf(title).slice(0,160);
}
function breadcrumbCount(html: string): number {
  const m = /<(?:nav|ol|ul)\b[^>]*(?:breadcrumb|breadcrumbs)[^>]*>([\s\S]*?)<\/(?:nav|ol|ul)>/i.exec(html);
  return m ? (m[1].match(/<li\b/gi) || []).length : 0;
}
function breadcrumbPath(html: string): string[] {
  const container = /<(?:nav|ol|ul)\b[^>]*(?:breadcrumb|breadcrumbs)[^>]*>([\s\S]*?)<\/(?:nav|ol|ul)>/i.exec(html);
  if (!container) return [];
  const body = container[1];
  const items = [...body.matchAll(/<li\b[^>]*>([\s\S]*?)<\/li\s*>/gi)].map((match) => match[1]);
  const source = items.length ? items : [...body.matchAll(/<a\b[^>]*>([\s\S]*?)<\/a\s*>/gi)].map((match) => match[1]);
  const ignored = /^(home|inicio|principal|portada|pagina principal|p[aá]gina principal)$/i;
  const result: string[] = [];
  for (const item of source) {
    const name = textOf(item).replace(/[›»→]/g, " ").replace(/\s+/g, " ").trim().slice(0, 120);
    if (!name || ignored.test(name) || result.some((value) => value.toLocaleLowerCase("es-AR") === name.toLocaleLowerCase("es-AR"))) continue;
    result.push(name);
  }
  return result.slice(-6);
}
function categoryPathFromUrl(url: URL): string[] {
  let segments = decode(url.pathname).split("/").filter(Boolean);
  const prefix = segments.findIndex((segment) =>
    /^(categorias?|categories?|category|category-producto|categoria-producto|collections?|departamentos?|departments?|rubros?|familias?|catalogo|catalog)$/i.test(segment)
  );
  segments = prefix >= 0 ? segments.slice(prefix + 1) : segments.slice(-3);
  const ignored = /^(page|pagina|p|index|default|home|inicio|productos?|products?|search|buscar|[0-9]+)$/i;
  const result: string[] = [];
  for (const raw of segments) {
    const value = raw.replace(/\.(?:html?|php|aspx?)$/i, "").trim();
    if (!value || ignored.test(value) || /^\d+$/.test(value)) continue;
    const label = humanize(value);
    if (!label || result.some((item) => item.toLocaleLowerCase("es-AR") === label.toLocaleLowerCase("es-AR"))) continue;
    result.push(label);
  }
  return result.slice(-6);
}
function hasProductCardMarkup(html: string): boolean {
  return /\b(product-card|product-item|product__|productbox|product_box|item-product|vtex-product-summary|woocommerce-loop-product|grid-product)\b/i.test(html);
}
function isLikelyProduct(url: URL, title: string, hints = ""): boolean {
  return !isPromo(url,title) && !isUtility(url) && productScore(url,hints,title) >= 3;
}
type CatalogAdapter = "woocommerce_store_api" | "shopify_collection_json" | "vtex_legacy_search" | "html";
type ApiProductPage = { adapter:CatalogAdapter; products:Anchor[]; hasMore:boolean; pageSize:number; page:number; strategy:Dict; totalPages:number|null };
function detectCatalogAdapter(html:string,knownPlatform=""):{platform:string;adapter:CatalogAdapter;evidence:string[]} {
 const source=(knownPlatform+" "+html.slice(0,1_500_000)).toLowerCase();
 if(/woocommerce|wp-content\/plugins\/woocommerce|wc-block/.test(source)) return {platform:"WooCommerce",adapter:"woocommerce_store_api",evidence:["woocommerce_html_signature"]};
 if(/shopify|myshopify\.com|cdn\.shopify\.com/.test(source)) return {platform:"Shopify",adapter:"shopify_collection_json",evidence:["shopify_html_signature"]};
 if(/vtex|productclusterids|vtexassets|__runtime__/.test(source)) return {platform:"VTEX",adapter:"vtex_legacy_search",evidence:["vtex_html_signature"]};
 if(/prestashop|prestashop_static/.test(source)) return {platform:"PrestaShop",adapter:"html",evidence:["prestashop_html_signature"]};
 if(/magento|mage\/|data-mage-init/.test(source)) return {platform:"Magento",adapter:"html",evidence:["magento_html_signature"]};
 if(/tiendanube|nuvemshop/.test(source)) return {platform:"Tienda Nube",adapter:"html",evidence:["tiendanube_html_signature"]};
 return {platform:knownPlatform||"A medida / Otro",adapter:"html",evidence:[]};
}
function adapterPlatform(adapter:CatalogAdapter):string {
 if(adapter==="woocommerce_store_api") return "WooCommerce";
 if(adapter==="shopify_collection_json") return "Shopify";
 if(adapter==="vtex_legacy_search") return "VTEX";
 return "A medida / Otro";
}
async function getKnownPlatform(domain:string):Promise<string> {
 try { const rows=await dbRows("site_profiles?domain=eq."+encodeURIComponent(domain)+"&select=platform&limit=1"); return String(rows[0]?.platform||""); }
 catch { return ""; }
}
async function saveCatalogProfile(domain:string,platform:string,adapter:CatalogAdapter,verified=false,strategy:Dict={},evidence:Dict={}):Promise<void> {
 const now=new Date().toISOString();
 const existingRows=await dbRows("site_catalog_profiles?domain=eq."+encodeURIComponent(domain)+
  "&select=api_verified,api_strategy,confidence,evidence,last_tested_at,adapter&limit=1");
 const existing=existingRows[0]||{};
 const oldEvidence=existing.evidence&&typeof existing.evidence==="object"?existing.evidence:{};
 const observations=Array.isArray(oldEvidence.api_observations)?oldEvidence.api_observations.slice():[];
 if(!observations.length&&existing.api_verified&&existing.api_strategy&&oldEvidence.category_url){
  observations.push({category_url:String(oldEvidence.category_url),adapter:String(existing.adapter||adapter),
   platform:String(platform||"unknown"),last_observed_at:String(existing.last_tested_at||now),
   last_success:{strategy:existing.api_strategy,observed_at:String(existing.last_tested_at||now),
    products_found:Number(oldEvidence.products_found||0)}});
 }
 const categoryUrl=String(evidence.category_url||"");
 if(categoryUrl){
  const index=observations.findIndex((item:Dict)=>String(item?.category_url||"")===categoryUrl&&
   String(item?.adapter||adapter)===adapter);
  const previous=index>=0?observations[index]:{};
  const observation:Dict={...previous,category_url:categoryUrl,adapter,
   platform:platform||"unknown",last_observed_at:now};
  if(verified){
   observation.last_success={strategy,observed_at:now,products_found:Number(evidence.products_found||0)};
   observation.last_status="verified";
  }else{
   const diagnostic=evidence.failure&&typeof evidence.failure==="object"?evidence.failure:{};
   observation.last_failure={observed_at:now,stage:String(diagnostic.stage||"adapter"),
    reason:String(diagnostic.reason||"adapter_returned_no_products").slice(0,120),
    status:diagnostic.status==null?null:Number(diagnostic.status)||null,
    content_type:String(diagnostic.content_type||"").slice(0,100)};
   observation.last_status="failed";
  }
  if(index>=0)observations[index]=observation;else observations.push(observation);
 }
 observations.sort((a:Dict,b:Dict)=>String(b.last_observed_at||"").localeCompare(String(a.last_observed_at||"")));
 const retained=observations.slice(0,50);
 const mergedEvidence:Dict={...oldEvidence,...evidence,last_observed_at:now,
  api_observations:retained,api_observation_count:retained.length,
  api_success_count:retained.filter((item:Dict)=>Boolean(item?.last_success)).length,
  api_failure_count:retained.filter((item:Dict)=>Boolean(item?.last_failure)).length};
 const wasVerified=Boolean(existing.api_verified);
 const row:Dict={domain,platform:platform||"unknown",adapter,
  confidence:verified?0.98:(wasVerified?Number(existing.confidence||0.98):0.35),
  evidence:mergedEvidence,updated_at:now,last_tested_at:now,
  api_verified:verified||wasVerified};
 if(verified)row.api_strategy=strategy;
 const response=await dbFetch("site_catalog_profiles?on_conflict=domain",{
  method:"POST",headers:{"Prefer":"resolution=merge-duplicates,return=minimal"},body:JSON.stringify([row])});
 if(!response.ok) throw new Error("catalog_profile_upsert_"+response.status);
}
async function getLearnedApiStrategy(domain:string,categoryUrl:string,adapter:CatalogAdapter):Promise<Dict|null>{
 try{
  const rows=await dbRows("site_catalog_profiles?domain=eq."+encodeURIComponent(domain)+
   "&select=api_verified,api_strategy,evidence&limit=1");
  const profile=rows[0];if(!profile)return null;
  const observations=Array.isArray(profile.evidence?.api_observations)?profile.evidence.api_observations:[];
  const match=observations.filter((item:Dict)=>String(item?.category_url||"")===categoryUrl&&
   String(item?.adapter||"")===adapter&&item?.last_success?.strategy)
   .sort((a:Dict,b:Dict)=>String(b.last_success?.observed_at||"").localeCompare(String(a.last_success?.observed_at||"")))[0];
  if(match?.last_success?.strategy)return match.last_success.strategy as Dict;
  if(profile.api_verified&&profile.api_strategy&&String(profile.evidence?.category_url||"")===categoryUrl)
   return profile.api_strategy as Dict;
 }catch{/* the category-local strategy remains the primary source */}
 return null;
}
async function fetchPublicJsonDetailed(input:URL,domain:string):Promise<
 {ok:true;data:any;headers:Headers;url:URL} |
 {ok:false;reason:string;status?:number;content_type?:string}
>{
 if(!(await robotsAllowed(input)))return{ok:false,reason:"robots_disallow"};
 try{
  const result=await fetchPage(input,domain);
  if(!/(application\/json|\+json)/i.test(result.contentType))
   return{ok:false,reason:"public_api_unexpected_content_type",status:result.status,content_type:result.contentType};
  try{
   return{ok:true,data:JSON.parse(result.html),headers:result.headers,url:result.url};
  }catch{
   return{ok:false,reason:"public_api_invalid_json",status:result.status,content_type:result.contentType};
  }
 }catch(error){
  return{ok:false,reason:error instanceof Error?error.message.slice(0,100):"public_api_fetch_failed"};
 }
}
async function fetchPublicJson(input:URL,domain:string):Promise<{data:any;headers:Headers;url:URL}|null>{
 const result=await fetchPublicJsonDetailed(input,domain);
 return result.ok?{data:result.data,headers:result.headers,url:result.url}:null;
}
function normalizeVtexLabel(value:string):string {
 return decode(value||"").normalize("NFD").replace(/[\u0300-\u036f]/g,"")
  .toLowerCase().replace(/[^a-z0-9]+/g," ").replace(/\s+/g," ").trim();
}
function findVtexCategoryPath(data:any,target:string):{ids:string[];name:string}|null {
 const wanted=normalizeVtexLabel(target);
 if(!wanted)return null;
 const roots=unwrapArray(data);
 const visit=(nodes:any[],parents:string[]=[]):{ids:string[];name:string}|null=>{
  for(const node of nodes||[]){
   if(!node||typeof node!=="object")continue;
   const id=String(node.id??"").trim();
   const path=id?[...parents,id]:parents;
   const name=String(node.name||node.title||"");
   const candidates=[name,String(node.url||""),String(node.slug||"")].map(normalizeVtexLabel);
   if(candidates.includes(wanted)&&path.length)return {ids:path,name:name||target};
   const children=Array.isArray(node.children)?node.children:[];
   const found=visit(children,path);
   if(found)return found;
  }
  return null;
 };
 return visit(roots);
}
function categorySlugFromUrl(url:URL):string {
  return (new URL(categoryRoot(url)).pathname.split("/").filter(Boolean).at(-1)||"").toLowerCase();
}
function pageUrlForNumber(input:URL,number:number):URL {
  const url=new URL(input.toString());
  const match=url.pathname.match(/^(.*\/(?:page|pagina|p)\/)\d+(\/?)$/i);
  if(match) url.pathname=match[1]+number+match[2];
  else url.searchParams.set("page",String(number));
  return url;
}
function productAnchor(url:URL,title:string,adapter:string):Anchor{return{url,title,rel:"",classHints:"product-card "+adapter,parentHints:""};}
function unwrapArray(data:any):any[]{if(Array.isArray(data))return data;if(Array.isArray(data?.products))return data.products;if(Array.isArray(data?.items))return data.items;return[];}
async function fetchAdapterProductPage(pageUrl:URL,html:string,domain:string,pageJob:Dict,adapter:CatalogAdapter):Promise<ApiProductPage|null>{
 const page=pageNumber(pageUrl);
 if(adapter==="shopify_collection_json"){
  const match=pageUrl.pathname.match(/^(.*\/)collections\/([^/]+)(?:\/|$)/i);if(!match)return null;
  const prefix=match[1]==="/"?"":match[1].replace(/\/$/,"");
  const apiUrl=new URL(prefix+"/collections/"+encodeURIComponent(match[2])+"/products.json",pageUrl.origin);
  apiUrl.searchParams.set("limit","250");apiUrl.searchParams.set("page",String(page));
  const apiResult=await fetchPublicJsonDetailed(apiUrl,domain);
  if(!apiResult.ok){
   pageJob.adapter_diagnostic={adapter,stage:"shopify_collection_json",...apiResult,
    request_url:apiUrl.toString(),collection_handle:match[2]};
   return null;
  }
  const response=apiResult;
  const raw=unwrapArray(response.data),products:Anchor[]=[];
  for(const item of raw){const handle=String(item?.handle||"").trim();if(!handle)continue;
   const productUrl=safeUrl(prefix+"/products/"+encodeURIComponent(handle),pageUrl,domain);
   products.push(productAnchor(productUrl,String(item?.title||handle),adapter));}
  return{adapter,products,hasMore:raw.length>=250&&page<50,pageSize:250,page,
   strategy:{endpoint:"/collections/{handle}/products.json",collection_handle:match[2],page_parameter:"page",page_size:250},totalPages:null};
 }
 if(adapter==="woocommerce_store_api"){
  const slug=categorySlugFromUrl(pageUrl);if(!slug)return null;
  let categoryId="";
  try{
   const saved=await dbRows("site_categories?domain=eq."+encodeURIComponent(domain)+"&canonical_url=eq."+
    encodeURIComponent(categoryRoot(pageUrl))+"&select=pagination_strategy&limit=1");
   categoryId=String(saved[0]?.pagination_strategy?.api?.category_id||"");
   if(!categoryId){
    const learned=await getLearnedApiStrategy(domain,categoryRoot(pageUrl),adapter);
    categoryId=String(learned?.category_id||"");
   }
  }catch{/* public category endpoint remains the fallback */}
  if(!categoryId){
   const categoryUrl=new URL("/wp-json/wc/store/v1/products/categories",pageUrl.origin);
   categoryUrl.searchParams.set("per_page","100");categoryUrl.searchParams.set("page","1");
   const categoryResponse=await fetchPublicJson(categoryUrl,domain);if(!categoryResponse)return null;
   const category=unwrapArray(categoryResponse.data).find((item)=>String(item?.slug||"").toLowerCase()===slug);
   if(!category?.id)return null;categoryId=String(category.id);
  }
  const apiUrl=new URL("/wp-json/wc/store/v1/products",pageUrl.origin);
  apiUrl.searchParams.set("category",categoryId);apiUrl.searchParams.set("per_page","100");apiUrl.searchParams.set("page",String(page));
  const response=await fetchPublicJson(apiUrl,domain);if(!response)return null;
  const raw=unwrapArray(response.data),products:Anchor[]=[];
  for(const item of raw){
   let productUrl:URL|null=null;
   try{const permalink=String(item?.permalink||item?.url||"");if(permalink)productUrl=safeUrl(permalink,pageUrl,domain);
    else if(item?.slug)productUrl=safeUrl("/product/"+encodeURIComponent(String(item.slug)),pageUrl,domain);}catch{productUrl=null;}
   if(productUrl)products.push(productAnchor(productUrl,String(item?.name||item?.slug||""),adapter));
  }
  const totalPages=Number(response.headers.get("X-WP-TotalPages")||0)||null;
  return{adapter,products,hasMore:totalPages?page<totalPages:raw.length>=100&&page<50,pageSize:100,page,
   strategy:{endpoint:"/wp-json/wc/store/v1/products",category_id:categoryId,category_slug:slug,page_parameter:"page",page_size:100,total_pages:totalPages},totalPages};
 }
 if(adapter==="vtex_legacy_search"){
  const mapValue=String(pageUrl.searchParams.get("map")||"");
  const pathId=pageUrl.pathname.split("/").filter(Boolean).at(-1)||"";
  const clusterId=/^\d+$/.test(pathId)&&/productclusterids/i.test(mapValue)?pathId:String(pageUrl.searchParams.get("productClusterIds")||"");
  let filter="";
  let vtexStrategy:Dict={};
  const pathSegments=pageUrl.pathname.split("/").filter(Boolean).map((segment)=>{
   try{return decodeURIComponent(segment);}catch{return segment;}
  });
  const categoryLabel=String(pageUrl.searchParams.get("categoria")||pageUrl.searchParams.get("category")||
    pathSegments.at(-1)||"").trim();
  if(!/^\d+$/.test(clusterId)&&!categoryLabel){
   pageJob.adapter_diagnostic={adapter,stage:"category_identification",reason:"collection_or_category_identifier_missing",
    path:pageUrl.pathname,query:Object.fromEntries(pageUrl.searchParams.entries()),path_id:pathId,map:mapValue};
   return null;
  }
  if(/^\d+$/.test(clusterId)){
   filter="H:"+clusterId;
   vtexStrategy={filter,collection_id:clusterId,filter_type:"collection"};
  }else{
   if(!categoryLabel)return null;
   let categoryPath:string[]=[];
   let categoryName=categoryLabel;
   try{
    const saved=await dbRows("site_categories?domain=eq."+encodeURIComponent(domain)+
     "&canonical_url=eq."+encodeURIComponent(categoryRoot(pageUrl))+"&select=pagination_strategy&limit=1");
    const savedPath=saved[0]?.pagination_strategy?.api?.category_path;
    if(Array.isArray(savedPath)&&savedPath.length)categoryPath=savedPath.map(String);
    if(!categoryPath.length){
     const learned=await getLearnedApiStrategy(domain,categoryRoot(pageUrl),adapter);
     const learnedPath=learned?.category_path;
     if(Array.isArray(learnedPath)&&learnedPath.length)categoryPath=learnedPath.map(String);
    }
   }catch{/* public category tree remains the fallback */}
   if(!categoryPath.length){
    const treeUrl=new URL("/api/catalog_system/pub/category/tree/3",pageUrl.origin);
    const tree=await fetchPublicJsonDetailed(treeUrl,domain);
    if(!tree.ok){
     pageJob.adapter_diagnostic={adapter,stage:"category_tree_fetch",...tree,request_url:treeUrl.toString()};
     return null;
    }
    const match=findVtexCategoryPath(tree.data,categoryLabel);
    if(!match){
     const rootNodes=unwrapArray(tree.data);
     const topLevelNames=rootNodes.slice(0,12).map((node)=>String(node?.name||node?.title||"")).filter(Boolean);
     pageJob.adapter_diagnostic={adapter,stage:"category_tree_match",reason:"category_name_not_found",
      category_label:categoryLabel,top_level_categories:topLevelNames,tree_nodes:rootNodes.length,
      request_url:treeUrl.toString()};
     return null;
    }
    categoryPath=match.ids;
    categoryName=match.name;
   }
   filter="C:/"+categoryPath.join("/")+"/";
   vtexStrategy={filter,category_path:categoryPath,category_name:categoryName,filter_type:"category",
    category_tree_endpoint:"/api/catalog_system/pub/category/tree/3"};
  }
  const from=(page-1)*50,to=from+49;
  const apiUrl=new URL("/api/catalog_system/pub/products/search",pageUrl.origin);
  apiUrl.searchParams.set("fq",filter);
  apiUrl.searchParams.set("_from",String(from));apiUrl.searchParams.set("_to",String(to));
  const apiResult=await fetchPublicJsonDetailed(apiUrl,domain);
  if(!apiResult.ok){
   pageJob.adapter_diagnostic={adapter,stage:"category_product_search",...apiResult,
    filter,request_url:apiUrl.toString(),vtex_strategy:vtexStrategy};
   return null;
  }
  const response=apiResult;
  const raw=unwrapArray(response.data),products:Anchor[]=[];
  for(const item of raw){const link=String(item?.link||item?.linkText||"").trim();if(!link)continue;
   try{products.push(productAnchor(safeUrl(link,pageUrl,domain),String(item?.productName||item?.name||""),adapter));}catch{/* skip external links */}}
  const resources=response.headers.get("resources")||response.headers.get("x-vtex-resources")||"";
  const totalProducts=Number(/\/(\d+)$/.exec(resources)?.[1]||0)||null;
  if(products.length===0){
   pageJob.adapter_diagnostic={adapter,stage:"category_product_search",reason:"zero_products_returned",
    filter,api_count:raw.length,resources,request_url:apiUrl.toString(),vtex_strategy:vtexStrategy};
  }
  const totalPages=totalProducts?Math.ceil(totalProducts/50):null;
  return{adapter,products,hasMore:totalPages?page<totalPages:raw.length>=50&&page<50,pageSize:50,page,
   strategy:{endpoint:"/api/catalog_system/pub/products/search",...vtexStrategy,from_parameter:"_from",
    to_parameter:"_to",page_size:50,total_products:totalProducts,total_pages:totalPages},totalPages};
 }
 return null;
}
function paginationInfo(list: Anchor[], current: URL, domain: string): {items:Array<{url:URL;number:number}>;method:string;parameter:string} {
  const root = categoryRoot(current);
  const items: Array<{url:URL;number:number}> = [];
  let method = "";
  let parameter = "";
  for (const item of list) {
    const n = pageNumber(item.url);
    const explicitNext = /^(next|siguiente|›|»|→|cargar m[aá]s|ver m[aá]s)$/i.test(item.title.trim()) ||
      /(^|[\s_-])(next|siguiente|pagination|pager|load-more)([\s_-]|$)/i.test(item.rel + " " + item.classHints + " " + item.parentHints);
    const hasPageSyntax = n > 1 && categoryRoot(item.url) === root;
    if (!hasPageSyntax && !explicitNext) continue;
    if (categoryRoot(item.url) !== root) continue;
    if (normalizeUrl(item.url) === normalizeUrl(current)) continue;
    const number = n > pageNumber(current) ? n : pageNumber(current) + 1;
    if (number > 50) continue;
    if (!items.some((x)=>normalizeUrl(x.url)===normalizeUrl(item.url))) {
      items.push({url:item.url, number});
      if (/\/(?:page|pagina|p)\/\d+/i.test(item.url.pathname)) method = "path_segment";
      else if ([...item.url.searchParams.keys()].some((k)=>/^(page|pagina|p|page_number|pagenumber|product-page)$/i.test(k))) {
        method = "query_parameter";
        parameter = [...item.url.searchParams.keys()].find((k)=>/^(page|pagina|p|page_number|pagenumber|product-page)$/i.test(k)) || "";
      } else if (item.rel === "next") method = "rel_next";
      else if (!method) method = "numbered_links";
    }
  }
  items.sort((a,b)=>a.number-b.number);
  return {items:items.slice(0,4),method:method||"none",parameter};
}
function humanize(value: string): string {
  const clean = decode(value.replace(/[-_]+/g, " ").replace(/\.(html?|php)$/i,""))
    .replace(/\s+/g," ").trim().toLocaleLowerCase("es-AR").slice(0,120);
  return clean.split(" ").map((word)=>word ? word.charAt(0).toLocaleUpperCase("es-AR")+word.slice(1) : "").join(" ");
}
function candidateRow(domain: string, url: URL, title: string, source: string,
  type: string, status: string, score: number, reason: string, evidence: Dict = {}): Dict {
  const now = new Date().toISOString();
  return { domain, url:url.toString(), normalized_url:normalizeUrl(url), title:title.slice(0,160)||null,
    discovered_from:source, candidate_type:type, status, score:Math.min(1,Math.max(0,score)),
    reason, evidence, first_seen_at:now, last_seen_at:now };
}
function categoryPageRow(domain: string, url: URL, source: string): Dict {
  const now = new Date().toISOString();
  return { domain, category_url:categoryRoot(url), page_url:url.toString(), normalized_url:normalizeUrl(url),
    page_number:pageNumber(url), status:"pending", attempts:0, max_attempts:4,
    next_attempt_at:now, discovered_from:source, created_at:now, updated_at:now };
}
async function saveCandidate(domain: string, url: URL, title: string, source: string,
  type: string, status: string, score: number, reason: string, evidence: Dict = {}): Promise<void> {
  const row = candidateRow(domain,url,title,source,type,status,score,reason,evidence);
  const response = await dbFetch("site_crawl_candidates?on_conflict=domain,normalized_url",{
    method:"POST",headers:{"Prefer":"resolution=merge-duplicates,return=minimal"},
    body:JSON.stringify([row]),
  });
  if (!response.ok) throw new Error("candidate_upsert_"+response.status);
}
async function addCategoryPage(domain: string, url: URL, title: string, source: string): Promise<void> {
  await insertRows("site_category_pages",[categoryPageRow(domain,url,source)],"domain,normalized_url");
}
async function enqueueProducts(domain: string, links: Array<{url:URL;title:string;hints:string}>, source: string): Promise<number> {
  const unique = new Map<string,URL>();
  for (const link of links) {
    if (!isLikelyProduct(link.url,link.title,link.hints)) continue;
    unique.set(link.url.toString(),link.url);
  }
  const urls = [...unique.values()].slice(0,120);
  if (!urls.length) return 0;
  // Stage candidates only. A dedicated admission RPC feeds the extraction
  // queue when its active backlog falls below the configured high-water mark.
  const candidates = urls.map((url)=>candidateRow(domain,url,"",source,"product","pending",0.92,
    "product_url_pattern",{source,admission:"awaiting_capacity"}));
  await insertRows("site_crawl_candidates",candidates,"domain,normalized_url");
  return urls.length;
}
async function discoverSitemap(home: URL, domain: string): Promise<{products:number;categories:number}> {
  const productLinks: Array<{url:URL;title:string;hints:string}> = [];
  const categoryRows: Dict[] = [];
  const candidateRows: Dict[] = [];
  const seen = new Set<string>();
  const sitemapUrls = [new URL("/sitemap.xml",home.origin), new URL("/sitemap_index.xml",home.origin)];
  for (const sitemapUrl of sitemapUrls) {
    let raw = "";
    try { raw = (await fetchPage(sitemapUrl,domain)).html; } catch { continue; }
    let locs = [...raw.matchAll(/<loc\b[^>]*>([\s\S]*?)<\/loc>/gi)].map((m)=>decode(m[1].trim())).slice(0,350);
    const childMaps = locs.filter((loc)=>/\.xml(?:\?|$)/i.test(loc)).slice(0,2);
    for (const child of childMaps) {
      try {
        const childUrl = safeUrl(child,sitemapUrl,domain);
        const childRaw = (await fetchPage(childUrl,domain)).html;
        locs.push(...[...childRaw.matchAll(/<loc\b[^>]*>([\s\S]*?)<\/loc>/gi)].map((m)=>decode(m[1].trim())).slice(0,250));
      } catch { /* inaccessible child sitemap is skipped */ }
    }
    for (const loc of locs) {
      let url: URL;
      try { url = safeUrl(loc,sitemapUrl,domain); } catch { continue; }
      const key = normalizeUrl(url);
      if (seen.has(key)) continue;
      seen.add(key);
      const label = humanize(url.pathname.split("/").filter(Boolean).at(-1)||"");
      if (isPromo(url,"")) {
        candidateRows.push(candidateRow(domain,url,label,sitemapUrl.toString(),"promo","rejected",0,
          "seasonal_or_promotional",{source:"sitemap"}));
      } else if (isLikelyProduct(url,"")) {
        productLinks.push({url,title:"",hints:""});
      } else if (categoryPathHint(url) && !isUtility(url) && categoryRows.length < 120) {
        categoryRows.push(categoryPageRow(domain,url,sitemapUrl.toString()));
        candidateRows.push(candidateRow(domain,url,label,sitemapUrl.toString(),"category","pending",0.7,
          "category_path_in_sitemap",{source:"sitemap"}));
      }
    }
    if (seen.size) break;
  }
  const products = await enqueueProducts(domain,productLinks,home.toString());
  await insertRows("site_category_pages",categoryRows,"domain,normalized_url");
  await insertRows("site_crawl_candidates",candidateRows,"domain,normalized_url");
  return {products,categories:categoryRows.length};
}
async function processHome(job: Dict): Promise<Dict> {
  const domain = normalizeDomain(String(job.domain || ""));
  const started = Date.now();
  const base = new URL(String(job.start_url));
  try {
    if (!(await robotsAllowed(base))) {
      await dbFetch("site_crawl_jobs?domain=eq."+encodeURIComponent(domain),{
        method:"PATCH",body:JSON.stringify({status:"blocked",locked_at:null,last_error:"robots_disallow",
          updated_at:new Date().toISOString(),last_scanned_at:new Date().toISOString()}),
      });
      return {domain,status:"blocked",reason:"robots_disallow"};
    }
    const page = await fetchPage(base,domain);
    const knownPlatform = await getKnownPlatform(domain);
    const detected = detectCatalogAdapter(page.html,knownPlatform);
    await saveCatalogProfile(domain,detected.platform,detected.adapter,false,{},{
      source:"homepage",signals:detected.evidence,
    });
    const list = anchors(page.html,page.url,domain);
    const productLinks: Array<{url:URL;title:string;hints:string}> = [];
    const categoryRows: Dict[] = [];
    const candidateRows: Dict[] = [];
    const promoRows: Dict[] = [];
    const utilityRows: Dict[] = [];
    for (const link of list) {
      if (link.url.pathname === page.url.pathname && link.url.search === page.url.search) continue;
      const hints = link.classHints + " " + link.parentHints;
      if (isPromo(link.url,link.title)) {
        promoRows.push(candidateRow(domain,link.url,link.title,page.url.toString(),"promo","rejected",0,
          "seasonal_or_promotional"));
        continue;
      }
      if (isUtility(link.url,link.title)) {
        utilityRows.push(candidateRow(domain,link.url,link.title,page.url.toString(),"utility","rejected",0,
          "utility_or_non_catalog_page"));
        continue;
      }
      if (isLikelyProduct(link.url,link.title,hints)) {
        productLinks.push({url:link.url,title:link.title,hints});
        continue;
      }
      const score = categoryScore(link.url,link.title,hints);
      if (score >= 3 && pathDepth(link.url) > 0 && categoryRows.length < 180) {
        categoryRows.push(categoryPageRow(domain,link.url,page.url.toString()));
        candidateRows.push(candidateRow(domain,link.url,link.title,page.url.toString(),"category","pending",
          Math.min(1,score/6),"category_link_candidate",
          {path_hint:categoryPathHint(link.url),navigation_hint:/nav|menu/i.test(hints)}));
      }
    }
    await insertRows("site_category_pages",categoryRows,"domain,normalized_url");
    await insertRows("site_crawl_candidates",[...candidateRows,...promoRows,...utilityRows],"domain,normalized_url");
    const productCount = await enqueueProducts(domain,productLinks,page.url.toString());
    const sitemap = await discoverSitemap(base,domain);
    await dbFetch("site_crawl_jobs?domain=eq."+encodeURIComponent(domain),{
      method:"PATCH",body:JSON.stringify({status:"completed",locked_at:null,last_error:null,pages_scanned:1,
        categories_found:categoryRows.length+sitemap.categories,product_urls_found:productCount+sitemap.products,
        last_scanned_at:new Date().toISOString(),updated_at:new Date().toISOString()}),
    });
    return {domain,status:"completed",categories:categoryRows.length+sitemap.categories,
      products:productCount+sitemap.products,promo_links_rejected:promoRows.length,duration_ms:Date.now()-started};
  } catch (error) {
    const reason = error instanceof Error ? error.message.slice(0,120) : "unknown_error";
    const attempts = Number(job.attempts || 1);
    const blocked = /^http_(401|403)$/.test(reason);
    const terminal = blocked || attempts >= Number(job.max_attempts || 4);
    const retryAt = new Date(Date.now()+Math.min(360,Math.pow(2,attempts)*5)*60_000).toISOString();
    await dbFetch("site_crawl_jobs?domain=eq."+encodeURIComponent(domain),{
      method:"PATCH",body:JSON.stringify({status:blocked?"blocked":terminal?"failed":"pending",locked_at:null,
        last_error:reason,next_attempt_at:retryAt,updated_at:new Date().toISOString()}),
    });
    return {domain,status:blocked?"blocked":terminal?"failed":"pending",error:reason};
  }
}
function productUrlKeys(products: Anchor[]): string[] {
  return [...new Set(products.map((item)=>productFingerprintUrl(item.url)))].slice(0,80);
}
async function findCategoryRelations(domain:string,canonical:string,keys:string[]):Promise<{duplicate:Dict|null;related:Dict[]}>{
  if(keys.length<6)return{duplicate:null,related:[]};
  const rows=await dbRows("site_categories?domain=eq."+encodeURIComponent(domain)+
    "&select=id,canonical_url,name,signals&limit=250");
  const candidateSet=new Set(keys.map(normalizeProductFingerprint).filter(Boolean));
  const related:Dict[]=[];
  let duplicate:Dict|null=null;
  for(const row of rows){
    if(String(row.canonical_url)===canonical)continue;
    const stored=Array.isArray(row.signals?.product_url_keys)?row.signals.product_url_keys:[];
    const knownSet=new Set(stored.map(normalizeProductFingerprint).filter(Boolean));
    if(candidateSet.size<6||knownSet.size<6)continue;
    let overlap=0;
    for(const key of candidateSet)if(knownSet.has(key))overlap++;
    const containment=overlap/Math.min(candidateSet.size,knownSet.size);
    const jaccard=overlap/(candidateSet.size+knownSet.size-overlap);
    const match={category_id:String(row.id),canonical_url:String(row.canonical_url),
      name:String(row.name||"Categoría"),overlap,
      candidate_products:candidateSet.size,known_products:knownSet.size,
      containment:Number(containment.toFixed(3)),jaccard:Number(jaccard.toFixed(3))};
    if(containment>=0.92&&jaccard>=0.80){
      if(!duplicate||jaccard>Number(duplicate.jaccard||0))duplicate={...row,...match};
      continue;
    }
    // Partial overlap is recorded as a relationship, never rejected as a duplicate.
    if(overlap>=6&&jaccard>=0.15&&containment>=0.35){
      related.push({...match,relationship:"partial_product_overlap"});
    }
  }
  related.sort((a,b)=>Number(b.jaccard)-Number(a.jaccard)||Number(b.overlap)-Number(a.overlap));
  return{duplicate,related:related.slice(0,5)};
}
async function saveCategory(domain: string, canonical: string, name: string, score: number, signals: Dict): Promise<string> {
  const existing = await dbRows("site_categories?domain=eq."+encodeURIComponent(domain)+
    "&canonical_url=eq."+encodeURIComponent(canonical)+"&select=id,pages_seen,product_urls_discovered,signals&limit=1");
  const now = new Date().toISOString();
  if (existing.length) {
    const row = existing[0];
    const oldSignals = row.signals && typeof row.signals === "object" ? row.signals : {};
    const productKeys = [...new Set([
      ...(Array.isArray(oldSignals.product_url_keys)?oldSignals.product_url_keys:[]),
      ...(Array.isArray(signals.product_url_keys)?signals.product_url_keys:[]),
    ].map(normalizeProductFingerprint).filter(Boolean))].slice(0,120);
    const mergedSignals = { ...oldSignals, ...signals, product_url_keys:productKeys,
      product_url_keys_version:2,
      product_url_fingerprint:"product_path_without_offer_variant_and_category_entry_parameters" };
    await dbFetch("site_categories?id=eq."+encodeURIComponent(row.id),{
      method:"PATCH",body:JSON.stringify({name:name||"Categoría",pages_seen:Number(row.pages_seen||0)+1,
        product_urls_discovered:Number(row.product_urls_discovered||0)+Number(signals.product_links||0),
        confidence:score,signals:mergedSignals,last_crawled_at:now,updated_at:now}),
    });
    return String(row.id);
  }
  const initialSignals = { ...signals,
    product_url_keys:[...new Set((Array.isArray(signals.product_url_keys)?signals.product_url_keys:[])
      .map(normalizeProductFingerprint).filter(Boolean))].slice(0,120),
    product_url_keys_version:2,
    product_url_fingerprint:"product_path_without_offer_variant_and_category_entry_parameters",
  };
  const response = await dbFetch("site_categories?on_conflict=domain,canonical_url",{
    method:"POST",headers:{"Prefer":"resolution=ignore-duplicates,return=representation"},
    body:JSON.stringify({domain,canonical_url:canonical,name:name||"Categoría",pages_seen:1,
      product_urls_discovered:Number(signals.product_links||0),confidence:score,signals:initialSignals,last_crawled_at:now,
      updated_at:now,first_seen_at:now}),
  });
  if (!response.ok) throw new Error("category_persist_"+response.status);
  const saved = await response.json();
  if (Array.isArray(saved) && saved[0]?.id) return String(saved[0].id);
  const reread = await dbRows("site_categories?domain=eq."+encodeURIComponent(domain)+
    "&canonical_url=eq."+encodeURIComponent(canonical)+"&select=id&limit=1");
  if (!reread.length) throw new Error("category_id_missing");
  return String(reread[0].id);
}
async function processCategoryPage(pageJob: Dict): Promise<Dict> {
  const domain = normalizeDomain(String(pageJob.domain || ""));
  const url = new URL(String(pageJob.page_url));
  try {
    if (!(await robotsAllowed(url))) {
      await dbFetch("site_category_pages?id=eq."+encodeURIComponent(pageJob.id),{
        method:"PATCH",body:JSON.stringify({status:"ignored",locked_at:null,last_error:"robots_disallow",
          updated_at:new Date().toISOString()}),
      });
      return {domain,url:url.toString(),status:"ignored",reason:"robots_disallow"};
    }
    const page = await fetchPage(url,domain);
    const title = pageTitle(page.html) || String(pageJob.category_url).split("/").filter(Boolean).at(-1) || "";
    if (isUtility(page.url,title)) {
      await dbFetch("site_category_pages?id=eq."+encodeURIComponent(pageJob.id),{
        method:"PATCH",body:JSON.stringify({status:"ignored",locked_at:null,last_error:"utility_or_non_catalog_page",
          updated_at:new Date().toISOString()}),
      });
      await saveCandidate(domain,page.url,title,pageJob.discovered_from||"category_queue","utility","rejected",0,
        "utility_or_non_catalog_page");
      return {domain,url:page.url.toString(),status:"ignored",reason:"utility_or_non_catalog_page"};
    }
    if (isPromo(page.url,title)) {
      await dbFetch("site_category_pages?id=eq."+encodeURIComponent(pageJob.id),{
        method:"PATCH",body:JSON.stringify({status:"ignored",locked_at:null,last_error:"seasonal_or_promotional",
          updated_at:new Date().toISOString()}),
      });
      await saveCandidate(domain,page.url,title,pageJob.discovered_from||"category_queue","promo","rejected",0,
        "seasonal_or_promotional");
      return {domain,url:page.url.toString(),status:"ignored",reason:"seasonal_or_promotional"};
    }
    const list = anchors(page.html,page.url,domain);
    const knownPlatform = await getKnownPlatform(domain);
    const detected = detectCatalogAdapter(page.html,knownPlatform);
    let adapter = detected.adapter;
    if(adapter==="html"){
      try{const saved=await dbRows("site_catalog_profiles?domain=eq."+encodeURIComponent(domain)+"&select=adapter&limit=1");
       if(saved[0]?.adapter)adapter=String(saved[0].adapter) as CatalogAdapter;}catch{/* HTML fallback remains available */}
    }
    const apiPage=adapter==="html"?null:await fetchAdapterProductPage(page.url,page.html,domain,pageJob,adapter);
    if(adapter!=="html"&&(!apiPage||apiPage.products.length===0)){
      const diagnostic=pageJob.adapter_diagnostic||{stage:"adapter",reason:"adapter_returned_no_products"};
      await saveCatalogProfile(domain,adapterPlatform(adapter),adapter,false,{},{ 
        source:"category_api",category_url:categoryRoot(page.url),failure:diagnostic,
      });
    }
    const htmlProducts=list.filter((a)=>isLikelyProduct(a.url,a.title,a.classHints+" "+a.parentHints));
    const productMap=new Map<string,Anchor>();
    for(const item of htmlProducts)productMap.set(normalizeUrl(item.url),item);
    for(const item of apiPage?.products||[])productMap.set(normalizeUrl(item.url),item);
    const products=[...productMap.values()].slice(0,120);
    let pagination=paginationInfo(list,page.url,domain);
    if(apiPage?.hasMore&&apiPage.page<50){
      const nextUrl=pageUrlForNumber(page.url,apiPage.page+1);
      if(!pagination.items.some((x)=>normalizeUrl(x.url)===normalizeUrl(nextUrl)))
       pagination={...pagination,method:"api_page_parameter",parameter:"page",
        items:[...pagination.items,{url:nextUrl,number:apiPage.page+1}].sort((a,b)=>a.number-b.number).slice(0,4)};
    }
    const htmlBreadcrumbPath = breadcrumbPath(page.html);
    const urlCategoryPath = categoryPathFromUrl(page.url);
    const breadcrumb_path = htmlBreadcrumbPath.length >= 2 || !urlCategoryPath.length
      ? htmlBreadcrumbPath
      : urlCategoryPath;
    const breadcrumb_source = htmlBreadcrumbPath.length >= 2
      ? "html_breadcrumbs"
      : urlCategoryPath.length ? "category_url_path" : null;
    const crumbCount = Math.max(breadcrumbCount(page.html), breadcrumb_path.length);
    const cardMarkup = hasProductCardMarkup(page.html);
    const pathHint = categoryPathHint(page.url);
    let score = 0;
    if (products.length >= 2) score += 2;
    if (apiPage && apiPage.products.length > 0) score += 3;
    if (pagination.items.length) score += 2;
    if (cardMarkup) score += 1;
    if (crumbCount >= 2) score += 1;
    if (pathHint) score += 2;
    if (title.length >= 3 && title.length <= 100) score += 1;
    const accepted = (products.length >= 2 || Boolean(apiPage && apiPage.products.length >= 1)) && score >= 4;
    const root = categoryRoot(page.url);
    if (!accepted) {
      const adapterDiagnostic=pageJob.adapter_diagnostic||null;
      const rejectionReason=adapterDiagnostic
        ? "api_adapter_"+String(adapterDiagnostic.stage||"failure")+"_"+String(adapterDiagnostic.reason||"unavailable")
        : "not_a_product_listing_page";
      await dbFetch("site_category_pages?id=eq."+encodeURIComponent(pageJob.id),{
        method:"PATCH",body:JSON.stringify({status:"ignored",locked_at:null,last_error:rejectionReason.slice(0,120),
          updated_at:new Date().toISOString()}),
      });
      await saveCandidate(domain,page.url,title,pageJob.discovered_from||"category_queue","unknown","rejected",
        Math.min(1,score/8),rejectionReason,{
          product_links:products.length,pagination:pagination.items.length,card_markup:cardMarkup,
          adapter:adapterDiagnostic?.adapter||adapter,adapter_diagnostic:adapterDiagnostic,
        });
      return {domain,url:page.url.toString(),status:"rejected",reason:rejectionReason,
        product_links:products.length,score,adapter_diagnostic:adapterDiagnostic};
    }
    const normalizedName = humanize(title);
    const keys = productUrlKeys(products);
    const categoryRelations = await findCategoryRelations(domain,root,keys);
    const duplicate = categoryRelations.duplicate;
    if (duplicate) {
      await dbFetch("site_category_pages?id=eq."+encodeURIComponent(pageJob.id),{
        method:"PATCH",body:JSON.stringify({status:"ignored",category_id:duplicate.id,locked_at:null,
          last_error:"duplicate_category",updated_at:new Date().toISOString()}),
      });
      await saveCandidate(domain,page.url,title,pageJob.discovered_from||"category_queue","category","duplicate",
        Math.min(1,score/8),"duplicate_product_listing",{
          duplicate_of:duplicate.canonical_url,duplicate_name:duplicate.name,
          product_overlap:duplicate.overlap,jaccard:duplicate.jaccard,product_links:products.length,
        });
      return {domain,url:page.url.toString(),status:"duplicate",duplicate_of:duplicate.canonical_url,
        category:duplicate.name,product_overlap:duplicate.overlap};
    }
    const categoryId = await saveCategory(domain,root,normalizedName,Math.min(1,score/8),{
      product_links:products.length,product_url_keys:keys,pagination_method:pagination.method,
      category_path_hint:pathHint,breadcrumb_count:crumbCount,breadcrumb_path,breadcrumb_source,
      product_card_markup:cardMarkup,related_category_matches:categoryRelations.related,
    });
    const productCount = await enqueueProducts(domain,products,page.url.toString());
    await saveCandidate(domain,page.url,title,pageJob.discovered_from||"category_queue","category","accepted",
      Math.min(1,score/8),"validated_product_listing",{
        product_links:products.length,pagination:pagination.items.length,
        related_category_matches:categoryRelations.related,
      });
    await dbFetch("site_category_pages?id=eq."+encodeURIComponent(pageJob.id),{
      method:"PATCH",body:JSON.stringify({status:"completed",category_id:categoryId,locked_at:null,last_error:null,
        updated_at:new Date().toISOString()}),
    });
    for (const next of pagination.items) {
      if (next.number <= 50 && categoryRoot(next.url) === root) {
        await addCategoryPage(domain,next.url,normalizedName,page.url.toString());
        await saveCandidate(domain,next.url,normalizedName,page.url.toString(),"pagination","pending",0.96,
          "pagination_link_detected",{page_number:next.number,method:pagination.method});
      }
    }
    const strategy = {
      method:pagination.method,
      parameter:pagination.parameter || null,
      current_page:pageNumber(page.url),
      next_urls:pagination.items.map((x)=>({url:x.url.toString(),page:x.number})),
      max_page_observed:pagination.items.reduce((n,x)=>Math.max(n,x.number),pageNumber(page.url)),
      max_pages_per_category:50,
      api:apiPage ? {...apiPage.strategy,adapter:apiPage.adapter,page:apiPage.page,total_pages:apiPage.totalPages} : null,
    };
    if(apiPage&&apiPage.products.length>0){
      await saveCatalogProfile(domain,adapterPlatform(apiPage.adapter),apiPage.adapter,true,strategy.api,{
        source:"category_api",category_url:root,products_found:apiPage.products.length,
      });
    }
    await dbFetch("site_categories?id=eq."+encodeURIComponent(categoryId),{
      method:"PATCH",body:JSON.stringify({pagination_strategy:strategy,last_crawled_at:new Date().toISOString(),
        updated_at:new Date().toISOString()}),
    });
    return {domain,url:page.url.toString(),status:"accepted",category:normalizedName,
      product_urls_queued:productCount,related_category_count:categoryRelations.related.length,pagination:strategy};
  } catch (error) {
    const reason = error instanceof Error ? error.message.slice(0,120) : "unknown_error";
    const attempts = Number(pageJob.attempts || 1);
    const blocked = /^http_(401|403)$/.test(reason);
    const terminal = blocked || attempts >= Number(pageJob.max_attempts || 4);
    const retryAt = new Date(Date.now()+Math.min(180,Math.pow(2,attempts)*5)*60_000).toISOString();
    await dbFetch("site_category_pages?id=eq."+encodeURIComponent(pageJob.id),{
      method:"PATCH",body:JSON.stringify({status:blocked?"ignored":terminal?"failed":"pending",locked_at:null,
        last_error:reason,next_attempt_at:retryAt,updated_at:new Date().toISOString()}),
    });
    return {domain,url:url.toString(),status:blocked?"ignored":terminal?"failed":"pending",error:reason};
  }
}
async function processBatch(homeLimit: number, pageLimit: number): Promise<Dict> {
  const [homeResponse,pageResponse] = await Promise.all([
    dbFetch("rpc/claim_site_crawl_jobs",{method:"POST",body:JSON.stringify({p_limit:homeLimit})}),
    dbFetch("rpc/claim_site_category_pages",{method:"POST",body:JSON.stringify({p_limit:pageLimit})}),
  ]);
  if (!homeResponse.ok) throw new Error("claim_site_crawl_jobs_"+homeResponse.status);
  if (!pageResponse.ok) throw new Error("claim_site_category_pages_"+pageResponse.status);
  const homeJobs = await homeResponse.json();
  const pageJobs = await pageResponse.json();
  const homeResults: Dict[] = [];
  const pageResults: Dict[] = [];
  for (const job of Array.isArray(homeJobs)?homeJobs:[]) homeResults.push(await processHome(job));
  for (const job of Array.isArray(pageJobs)?pageJobs:[]) pageResults.push(await processCategoryPage(job));
  return {home_claimed:homeResults.length,page_claimed:pageResults.length,home_results:homeResults,page_results:pageResults};
}

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response("ok",{headers:CORS});
  if (req.method === "GET") return json({service:"site-catalog-discovery",version:"1.0.0",worker:"scheduled",actions:["process"]});
  if (req.method !== "POST") return json({error:"method_not_allowed"},405);
  if (!(await verifyWorker(req))) return json({error:"unauthorized"},401);
  let body: Dict;
  try {
    const raw = await req.text();
    if (raw.length > 10_000) return json({error:"request_too_large"},413);
    body = JSON.parse(raw);
  } catch { return json({error:"invalid_json"},400); }
  if (String(body.action||"process") !== "process") return json({error:"unknown_action"},400);
  try {
    return json(await processBatch(
      Math.max(1,Math.min(3,Number(body.home_batch)||1)),
      Math.max(1,Math.min(4,Number(body.page_batch)||2)),
    ));
  } catch (error) {
    return json({error:error instanceof Error?error.message:"unexpected_error"},502);
  }
});
