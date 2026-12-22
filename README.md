# Universal Product Extractor

A single Supabase Edge Function that extracts product identifiers and catalog fields from public product pages.

## What it does

- Accepts an individual product URL or up to 100 URLs for the background queue.
- Detects common store stacks (WooCommerce, Shopify, PrestaShop, Magento, VTEX, Tienda Nube, Next.js/React, Nuxt/Vue, BigCommerce, OpenCart and custom sites).
- Extracts GTIN/EAN, product name, brand, category, subcategory, image, price and currency from Schema.org JSON-LD, embedded JSON state, microdata, meta tags, scripts, visible HTML and validated GTINs embedded in product URLs.
- Validates GTIN-8/12/13/14 check digits before storing a barcode.
- Reads visible product-meta labels such as **Marca** and **SKU** when JSON-LD omits them; a numeric SKU is promoted to GTIN only when its GS1 check digit validates.
- Uses product URL slugs as a low-confidence name fallback only when the page provides no product name, and preserves validated GTINs from the URL. When a fetch fails, URL-only fallback records never invent brand, category, image or price and explicitly record `product_url_slug`, `product_url_gtin` and `page_fetch_failure` provenance.

- Uses Gemini only for missing required fields; it cannot invent an EAN because AI-returned EANs are accepted only when the exact valid code is also visible in the page text.
- Stores evidence and confidence for each field, and separates complete from partial extraction.
- Runs deterministic product extraction continuously with three coordinated pg_cron + pg_net workers. They claim distinct jobs with `FOR UPDATE SKIP LOCKED`; failed page fetches are retried with exponential backoff and expired worker leases are recovered. Explicitly tagged GTIN revalidation jobs are prioritized ahead of normal FIFO work, then the queue automatically returns to its usual created-time order. HTTP 401/403/404 responses are terminal on first occurrence (no repeated requests to blocked or missing pages); other transient failures keep exponential backoff. Persistence failures capture the PostgREST/PostgreSQL error code for diagnosis.
- Saves deterministic partial product records immediately and sends only missing fields plus a bounded visible-text excerpt to a separate `product_enrichment_queue`. Before spending AI budget, enrichment reads the service-only `product_extractions_enriched` view and uses only conservative, checksum-verified GTIN peer brand inference and multi-store category consensus to avoid asking Gemini for facts the global catalogue already resolves. Peer-derived values are context only: the source-store `product_extractions` columns are never overwritten by another store's consensus. Gemini input reservations are estimated from prompt length with a safety margin and a fixed output reservation; the configured daily budget and model output cap remain unchanged.
- Discovers store catalog categories, recognizes common pagination patterns, filters seasonal/promotional and utility pages, deduplicates canonical URLs, and queues product links it finds.
- Uses a daily atomic Gemini token reservation limit to bound spend.

This is deliberately deterministic-first. A site that blocks server requests, requires sign-in, serves CAPTCHA, or does not expose product information cannot be guaranteed to be extractable. The service does not attempt to bypass access controls.

## Supabase objects

- `site_profiles`: initial domain/platform profiles learned from the supplied JSON corpus; successful visits add evidence and update platform observations.
- `private.site_field_strategy_stats`: private, read-only evidence ledger grouped by domain, field and extraction method, with sample counts, non-AI observations, confidence and verified-EAN counts.
- `private.site_field_strategy_recommendations`: conservative preferred method per domain/field, requiring at least three non-AI observations (and three checksum-verified EANs for the EAN field) with average confidence >= 0.75. These are advisory only; the extractor does not yet change parser precedence from them.
- `site_crawl_jobs`: one homepage discovery job per known domain.
- `site_categories`: validated product-listing categories and learned pagination strategy;
- `site_catalog_profiles`: persistent per-store platform/API profile, with a bounded `evidence.api_observations` ledger that retains each category's last successful strategy and most recent failure so known WooCommerce/VTEX category IDs and paths can be reused without repeating discovery.
- `site_category_pages`: category pages and discovered pagination pages awaiting or completing analysis.
- `site_crawl_candidates`: auditable accepted/rejected/duplicate/product URL candidates and their reasons.
- `product_extractions`: normalized source-store product data and evidence, with links to confirmed global products or provisional identity candidates;
- `global_products`: confirmed cross-store identities keyed by checksum-valid 12–14 digit GTIN;
- `product_identity_candidates`: provisional exact normalized brand + full-name groups; these are deliberately not treated as confirmed product merges.
- `global_product_offers`: one row per store listing linked to a confirmed global GTIN identity, including raw and derived brand/category fields;
- `global_product_attribute_consensus`: per-GTIN candidate brands/categories, source-store support, conflict state and provenance;
- `product_extractions_enriched`: source rows joined to evidence-backed effective brand/category fields without changing raw extracted columns;
- `global_product_price_summary`: minimum, maximum and average observed price, absolute spread and percentage spread grouped by GTIN and currency;
- `global_product_identity_audit`: review view for cross-store GTIN groups whose brand or name fields disagree.
- `product_identity_candidate_matches`: review view for exact normalized brand+full-name candidates found in more than one store; it never promotes a candidate to a confirmed identity.
- `product_extraction_queue`: bounded deterministic URL extraction queue.
- `site_crawl_candidates`: discovered product URLs wait here until a service-only admission function moves them into the extraction queue below its 10,000-job high-water mark.
- `product_enrichment_queue`: delayed AI-only completion queue, linked to already persisted product records.
- `product_extraction_runs`: execution and token diagnostics.
- `gemini_daily_budget`: daily reserved-token ceiling.
- `universal-product-extractor`: Edge Function.
- `universal-product-extractor-worker`: one-minute pg_cron job.

## Deployment / secrets

The function expects the standard Supabase Edge runtime variables for the project's URL, service-role key and publishable/anon key.

Set Gemini's key as an Edge Function secret (never commit it):

```bash
supabase secrets set GEMINI_API_KEY=YOUR_GEMINI_API_KEY --project-ref dqbutacrhqqdlvcaheuh
```

The deployed function defaults to `gemini-3.5-flash-lite`. **Live verification found that `GEMINI_API_KEY` is not currently present in the Edge Function environment** (`gemini_api_key_not_configured`); the AI fallback will remain disabled until this secret is added. Do not paste the key into GitHub or chat. Add it in Supabase Dashboard → Edge Functions → Secrets, or with the CLI command above. Optional settings:
- `GEMINI_MODEL`
- `GEMINI_DAILY_INPUT_TOKEN_BUDGET` (default 80,000)
- `GEMINI_DAILY_OUTPUT_TOKEN_BUDGET` (default 10,000)

The code reserves input and output tokens before making a Gemini call. It sends a bounded excerpt of visible page text and caps output tokens. No Gemini call is made when all required fields are already present or the budget cannot be reserved. The key is read only from Edge Function secrets; never commit it to GitHub or paste it into chat.

Apply migrations with the Supabase CLI:

```bash
supabase link --project-ref dqbutacrhqqdlvcaheuh
supabase db push
supabase functions deploy universal-product-extractor --no-verify-jwt
```

For a fresh project, load the initial domain profiles after applying migrations (the production project is already seeded):

```bash
psql "$SUPABASE_DB_URL" -v ON_ERROR_STOP=1 -f supabase/seed.sql
```

Set `verify_jwt = false` for this function in `supabase/config.toml`; the function validates user access tokens itself and validates the scheduled worker using a private Vault token. Do not expose the worker token or the service-role key.

## Site catalog discovery

The separate `site-catalog-discovery` Edge Function runs every minute through its own pg_cron job. It processes up to three known domain homepages and up to four category pages per run, independently of product extraction.

Discovery is deterministic-first and does not spend Gemini tokens. It:
- identifies catalog links from category-specific URL patterns and navigation evidence;
- recognizes next/numbered pagination links and common page query/path parameters;
- stores the category's canonical URL and observed pagination strategy; pagination page numbers in query strings and paths remain distinct during deduplication;
- rejects seasonal/promotional pages (for example Christmas, offers, sales and brochures) and utility/institutional routes before category validation, using both link labels and URL/query signals (without blanket-rejecting category names such as “carritos”);
- identifies product links using platform and page evidence, including common VTEX `/slug/p` and Magento product routes;
- compares normalized product URL sets across categories to flag near-identical listings as duplicates, while keeping the original category; comparison fingerprints ignore seller/SKU/variant and category-entry query parameters without changing the original product URLs used for extraction, and older stored fingerprints are normalized on demand;
- records meaningful partial product overlap as `related_category_matches` in category signals and candidate evidence (at least six shared products, Jaccard ≥ 0.15 and containment ≥ 0.35); related categories are never rejected solely for sharing products, which preserves legitimate parent/child and cross-listed catalogs. Only near-identical listings (containment ≥ 0.92 and Jaccard ≥ 0.80) are classified as duplicates;
- queues product URLs only when a product URL or product-card pattern provides sufficient evidence.

It uses public catalog adapters where a store exposes them: WooCommerce Store API, Shopify storefront collection JSON and VTEX public catalog search (collection filters and category-tree resolution; verified on Pardo). API results are still verified against the store domain and are fed into the same deduplicated product queue. It checks each site's robots.txt and records disallowed or HTTP 401/403 pages as blocked/ignored. It does not bypass CAPTCHA, authentication, robots restrictions or anti-bot controls. Pagination is capped at 50 pages per category as a safety bound. Category validation and duplicate comparison are deterministic and do not call Gemini.

VTEX category pages can resolve a category name or URL slug through the public category tree and build the hierarchical `C:/.../` filter; collection pages use `H:<collectionId>`. Live validation on Pardo resolved `Televisores` to `C:/1/2/` (50 API products) and `Informática` to `C:/15/` (51 products, two pages). The second page was fetched with `_from=50` and `_to=99`. Other VTEX stores may disallow one or more public endpoints in `robots.txt`; those restrictions are recorded and never bypassed.

The initial discovery queue is seeded from known `site_profiles` domains. Progress and decisions are available in `site_crawl_jobs`, `site_categories`, `site_category_pages` and `site_crawl_candidates`.

## Global product identity

A database trigger maintains identity links whenever a product extraction is inserted or its EAN, verification flag, name or brand changes:

- A checksum-valid 12–14 digit GTIN is zero-padded to a canonical GTIN-14 identity key in `global_products`. This links equivalent GTIN-12/13/14 representations while preserving the GTIN-14 indicator digit; each store's original EAN, URL, price and other source-specific fields remain in `product_extractions`.
- When no reliable 12–14 digit GTIN is available, an exact normalized brand + full product-name match is recorded in `product_identity_candidates`. This is provisional only: numeric model, size and pack tokens are preserved, and candidate groups are never silently promoted into confirmed products.
- GTIN-8 values are still extracted and stored, but are not used as confirmed cross-store keys in this version. This guard prevents a truncated prefix of a longer barcode from merging unrelated items. The extractor's script/visible-label patterns now prefer 14/13/12 digits and require a digit boundary; when a valid 12–14 digit GTIN in the product URL starts with the same 8-digit value, the complete URL GTIN takes precedence. Legacy 8-digit records are requeued for deterministic revalidation.

The source record exposes `global_product_id`, `identity_candidate_id`, `identity_status` and `identity_confidence`. New identity tables have RLS enabled and are restricted to the service role.

For read-only catalog queries, `global_product_offers` exposes each store's URL, observed price, raw store brand, and derived effective brand/category. `global_product_price_summary` groups offers by both GTIN and currency, so ARS, USD and EUR prices are never combined. `global_product_identity_audit` surfaces source-name/brand discrepancies for review. All catalog views use `security_invoker = true` and grant SELECT only to `service_role`.

## GTIN-shared brand and category enrichment

Verified GTINs let the catalog reuse attributes learned from other stores, while preserving each store's original extraction:
- `global_product_attribute_consensus` aggregates brand/category candidates per checksum-verified 12–14 digit GTIN and shows supporting store domains, record counts and conflicts.
- `product_extractions_enriched` exposes `effective_brand`, `effective_category`, `effective_brand_source`, `effective_category_source`, candidate lists and resolution statuses. `global_product_offers` includes those derived fields for downstream offer queries.
- A brand is shared when at least two distinct stores agree on the normalized value. When source brands conflict, the catalog may resolve the brand only if exactly one candidate is corroborated by the product name and its captured brand evidence has confidence of at least 0.75. This can correct retailer or parent-company labels when the GTIN and product title support the actual product brand.
- A unique category from another store is exposed as a `gtin_single_store_hint` when category evidence confidence is at least 0.80. Conflicting categories remain unresolved. Category hints that repeat the product title or match generic placeholders are rejected because store taxonomies are not universally consistent.
- The raw `product_extractions.brand` and `product_extractions.category` values are never overwritten. Consumers can distinguish directly observed data from GTIN consensus, name-corroborated brand resolution and single-store category suggestions using the source/status columns.

The initial live verification filled 19 missing-brand rows and 24 missing-category rows in the enriched view, and corrected seven conflicting source-brand labels using name-corroborated GTIN evidence. These are derived view values, not mutations of the extracted source records.

## Price quality, anomaly review and refresh

Price tracking separates the latest successful page fetch from the last confirmed positive price:
- `product_extractions.price_observed_at` records when a positive price was actually observed.
- `product_extractions.price_observation_status` distinguishes `observed`, `missing`, `nonpositive`, `quote_required` (the store explicitly asks customers to consult), `out_of_stock` and `price_unpublished` (the product detail has a contact-only call to action and no price metadata).
- If a later fetch cannot extract a positive price, a database trigger preserves the previous positive price, currency and original observation timestamp. The current page state remains explicit, so old prices stay visibly stale instead of being silently erased.
- `global_product_quality_flags` surfaces missing names/brands/prices/currencies, quote-only or unpublished pricing, out-of-stock products, partial records, low confidence, unverified identifiers, price observations older than 24 hours, product fetches older than seven days, and extraction/enrichment errors. These flags are diagnostic and do not invent or rewrite source values.
- `global_product_price_anomalies` flags price spreads of at least 50% only when the confirmed product identity, currency and at least two stores match. Out-of-stock listings are excluded from price summaries and spread comparisons. A flagged spread is not proof of a bad price: pack sizes, wholesale units, promotions, shipping and product variants can explain large differences.
- `global_product_price_summary` includes only positive prices explicitly observed within the last seven days, plus the latest price-observation timestamp and the count observed in the last 24 hours. Quote-only, out-of-stock, unpublished and stale prices remain in the offer/quality data but are excluded from current price comparisons.

A scheduled `product-price-refresh-worker` checks every 15 minutes and can requeue up to 50 of the oldest completed product URLs whose last fetch is at least 24 hours old. It prioritizes records without a positive price. To protect new discovery work, it does nothing while the main extraction backlog is at or above 5,000 pending/processing jobs. The existing three extraction workers continue to process refreshed URLs through the normal queue and retry rules.

These views are restricted to `service_role` and use `security_invoker = true`. Identity, price-spread and quality alerts are review surfaces; the pipeline does not auto-merge conflicting product records or overwrite prices based on a comparison heuristic.

The deterministic price parser also:
- reads embedded commerce JSON when the product object has a name plus an offer, price, variant, SKU or product ID; a GTIN is not required for price parsing;
- reads Magento `data-price-amount` values and prefers an explicit `finalPrice` marker, while rejecting ambiguous sets of unrelated price boxes;
- normalizes structured locale formats such as `1.234,56` and `1,234.56`, and avoids allowing a zero-price placeholder to hide a later positive structured value;
- classifies explicit `Consultar`, `SIN STOCK` and contact-only product details with no price markup as quote-only, out-of-stock or unpublished-price states instead of treating them as zero/missing prices.

HTTP 200 responses with an empty or whitespace-only body are not successful extractions. They are retried once and then marked failed if the response remains empty. HTTP 401/403/404 responses are terminal. These rules prevent empty or blocked pages from creating misleading partial products or being fetched repeatedly.

Example of why an anomaly needs review: GTIN `7795184119787` appears as a single 454 g jar at one store and a 12-unit case at another. The observed spread is therefore not necessarily a like-for-like price difference.

## API

Endpoint:

```
https://dqbutacrhqqdlvcaheuh.supabase.co/functions/v1/universal-product-extractor
```

For a single URL, send an authenticated Supabase user access token:

```http
POST /functions/v1/universal-product-extractor
Authorization: Bearer <SUPABASE_USER_ACCESS_TOKEN>
Content-Type: application/json

{"action":"extract","url":"https://example.com/product/example","use_ai":true}
```

For the queue:

```json
{
  "action": "enqueue",
  "urls": [
    "https://example.com/product/a",
    "https://example.com/product/b"
  ]
}
```

The enqueue API accepts at most 100 distinct URLs per request. The deterministic extraction worker runs three parallel workers with batches of five URLs per minute by default; each worker stages no more product candidates than it can claim in that cycle, under a 10,000 active-job high-water mark. A single enrichment lane processes up to one AI job per minute, bounded by the daily Gemini token budget. Adjust batch sizes only after measuring site rate limits and Supabase usage.

## Result shape

```json
{
  "url": "https://example.com/product/example",
  "domain": "example.com",
  "platform": "WooCommerce",
  "ean": "7790895000232",
  "ean_verified": true,
  "name": "Example Product",
  "brand": "Example Brand",
  "category": "Beverages",
  "subcategory": "Soft drinks",
  "status": "complete",
  "confidence": 0.91,
  "evidence": {
    "ean": {"method":"json_ld_or_embedded_product","confidence":0.98}
  },
  "ai_used": false,
  "missing_fields": [],
  "persisted": true
}
```

## Corpus

The source JSON contains 5,467 verified product URLs across 992 stores. The seed stores domain, platform and observed EAN extraction locations, not the entire 8.7 MB raw dataset. All 5,467 source EAN values were checked against their GTIN check digits before the engine was seeded.

Run the lightweight corpus check:

```bash
node scripts/check-ean-corpus.mjs "urls_con_ean_verificado (1).json"
```

## Known limitations observed during live tests

Some stores refuse automated page access. For example, a test URL at `super-uno.com.ar` returned HTTP 403. HTTP 401/403/404 responses are now marked terminal in the extraction queue instead of being retried repeatedly. This is a site-side access restriction or missing page, not a parser failure. The extractor reports it accurately and does not attempt to bypass authentication, robots restrictions, CAPTCHA or anti-bot controls.

The extractor reads Schema.org, Open Graph, embedded commerce-state JSON and supported platform price attributes. Some stores intentionally do not publish a numeric price: they may show `Consultar` or mark the product `SIN STOCK`. Such listings are classified as `quote_required` or `out_of_stock`, not as a parser-generated price. Product pages may also omit structured price markup entirely; the system does not invent an amount. Responses with an HTTP 200 status but an empty/whitespace-only body are treated as `empty_response` failures, retried once, and then marked failed if still empty; they are not persisted as successful extractions. A previous positive price is retained with its original `price_observed_at` when a later parse returns no positive price, and is explicitly marked as no longer confirmed by the latest fetch.

## Deterministic extraction regression tests

The deterministic parsing helpers live in `supabase/functions/universal-product-extractor/extraction-core.ts`. The Edge Function imports that same module; the tests do not maintain a second copy of the parser.

Run locally with Node.js 22 or later:

```bash
npm install --ignore-scripts --no-package-lock
npx playwright install chromium
npm test
```

The suite runs the existing verified-EAN corpus check and offline Chromium fixture tests for Schema.org Product JSON-LD, script GTINs, visible labelled GTINs, HTML identifier attributes, breadcrumb filtering, locale-aware price parsing, GTIN check digits, and URL safety. It does not call live retailer sites, invoke Gemini, consume production queues, or mutate Supabase.

GitHub Actions runs the suite on relevant pushes and pull requests to `main`; failed runs retain a Playwright HTML report and traces for diagnosis.

## Per-domain extraction health

The private view `private.site_extraction_health` summarizes extraction attempts by normalized domain over the trailing 1-hour and 24-hour windows. It reports complete/partial/failed counts and rates, HTTP 403, empty-response, timeout and HTTP error counts, AI usage, duration statistics, last-attempt timestamps, and observed error codes.

The view is diagnostic only: it does not pause domains, alter retry behavior, change extraction-method precedence, or bypass site access controls. It is private and grants SELECT to `service_role` only; `anon` and `authenticated` are explicitly denied.

## Unique catalog-membership category context

Candidate admission can now attach a previously validated `site_categories.id` when a product URL appears in exactly one category's stored `signals.product_url_keys`. Exact product URL membership is preferred. A category-route suffix is accepted only for the explicit `/producto/<slug>/<category-slug>` form and only when that suffix matches the category's own canonical URL slug. If more than one category matches, the resolver returns `NULL` and leaves the job unassigned.

The migration backfills only pending extraction queue rows with unique matches. It does not rewrite completed queue history or `product_extractions`, does not invent subcategories, and does not change retry, worker throughput, Gemini usage, or site-access behavior. The extractor continues to fill category context only when product-page category fields are absent.

For a read-only post-migration audit, run `scripts/validate-category-membership-resolution.sql`.

## HTML breadcrumb extraction

The deterministic extractor reads Schema.org `BreadcrumbList` first, then falls back to HTML breadcrumbs only when one or both category fields are still missing. HTML links must be explicitly marked by breadcrumb/crumb classes, labels, or structured attributes; unrelated primary navigation is not treated as a category hierarchy. Generic home/product labels and the current product terminal node are removed. HTML-derived values retain `html_breadcrumbs` provenance at lower confidence than Schema.org breadcrumbs.

This supports VTEX storefronts that render `vtex-breadcrumb-*` anchor classes without JSON-LD breadcrumb data. The regression fixtures cover a VTEX-style path, unrelated navigation rejection, and Schema.org precedence. Tests remain offline and do not request retailer pages.

## Empty-response diagnostics

The product extractor distinguishes three empty-body outcomes: no readable response stream, a response body containing zero bytes, and a body containing only whitespace. The persisted `error_code` includes the HTTP status and a normalized MIME class (HTML, XHTML, JSON, or other), not the body contents. All detailed empty-response codes use the existing retry-once policy, so observability improves without increasing request volume or changing retry cadence.

## Full-response fetch deadlines

The extractor and catalog-discovery request timers remain active until the complete response body is consumed, not just until response headers arrive. Body-stream aborts are recorded as `fetch_timeout`; other stream failures become `fetch_body_failed`; `page_too_large` remains distinct. The existing byte limits, per-request timeout values and queue retry rules are unchanged.


## Product-candidate admission performance

Discovered product candidates are admitted to `product_extraction_queue` under the active-backlog high-water mark. The admission RPC uses a transaction advisory lock with a bounded try-lock loop (at most 500 ms): the three scheduled workers normally serialize their short admission batches and each retain their existing throughput. If a pathological holder persists, a contending worker returns without waiting until PostgREST's statement timeout and can continue claiming work already in the extraction queue.

The pending-product candidate scan is backed by a partial `(first_seen_at, id)` index. Category-page context is looked up only after the small candidate batch has been locked, using a `(domain, page_url) INCLUDE (category_id)` index. The validated source-page category remains higher priority than the unique catalog-membership resolver. Candidates outside the batch, promotional candidates, and ambiguous category matches remain unchanged.

The isolated PostgreSQL regression suite checks category precedence, resolver fallback, the active-backlog limit, service-role-only execution, non-blocking lock contention, and a 170,000-candidate / 48,538-category-page workload. The scale test verifies the actual selection and lookup indexes and requires the five-row admission to complete within three seconds.
