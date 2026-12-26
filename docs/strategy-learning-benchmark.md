# Cross-domain strategy benchmark

## Purpose

The project must improve the general engine that creates extraction strategies, not accumulate manual repairs for individual stores. A concrete store is a diagnostic fixture; it is not the unit of engineering progress.

The current shadow lab records candidates for reusable extraction methods on a deterministic 25% sample. PR #31 adds bounded aggregation at domain, platform and global scopes, plus deterministic product/domain splits. This benchmark adds the missing evaluation step: a strategy that passes training-data support gates must still preserve quality on records excluded from training.

## Split policy

The benchmark deliberately uses two independent split policies:

- **Domain strategy:** split by product URL. The same domain appears in training and holdout, but a product URL can never appear on both sides.
- **Platform/global strategy:** split by complete domain. A domain used for training is never present in the holdout set.

Unassigned records without a stable URL or domain key remain outside both sets. Seeds are deterministic and reported with the result so a benchmark can be reproduced.

## Holdout acceptance gates

A strategy is evaluated only after it passes the training support thresholds. The independent holdout then checks:

1. Minimum number of attempts and domain diversity for the scope.
2. Valid-candidate page rate.
3. Valid-candidate corroboration rate across independent extraction methods.
4. A Wilson lower confidence bound on the corroborated rate.
5. A minimum 2 percentage-point improvement in the candidate's valid-candidate page rate over the legacy selected-method validity rate. This is a like-for-like comparison.
 
Corroboration remains a separate quality gate: the candidate must independently meet the minimum corroborated-valid rate and Wilson lower confidence bound. The corroborated rate is also returned as a diagnostic, but it is not subtracted from the legacy raw-valid rate because those are different metrics.

Results are classified as `insufficient_holdout_evidence`, `holdout_rejected`, or `holdout_supported`. The result includes its sample counts, rates, thresholds and rejection reasons.

## Important interpretation limits

Corroboration and parser validity are quality proxies, not labelled ground truth. A holdout-supported strategy is therefore an **advisory candidate**, not proof of correctness and not permission to change extraction precedence. It must not by itself mark a product complete, invent a missing field, overwrite source evidence, or trigger a site-specific manual patch.

The proxy benchmark is exposed as a worker-only, on-demand `evaluate_strategy_learning` report action. It is not called by `processQueue`, is not scheduled, and is not consumed by extraction precedence. The existing `site_field_strategy_recommendations` profile view remains informational: it summarizes historically selected top-level methods and is not the shadow-trial evaluator. As of 2026-12-25, the coordinator extractor v49 is active and the four product workers remain v7. The report action is available on demand, but no worker schedule, queue, product row or production precedence is changed by it.

## Production activation gates

Before the benchmark can drive an automatic selector:

1. Stabilize the production database and candidate admission/category-page claims.
2. Verify the deterministic 25% shadow sample is being persisted and that sampled products can be joined to independent labels.
3. Build representative multi-product samples, with distinct-domain holdouts for platform/global claims.
4. Compare quality proxies with independently reviewed labels on a controlled sample.
5. Run a reversible shadow/canary selector and demonstrate a broad improvement without increasing false positives or manual intervention.

A per-store patch is not a substitute for passing these system-wide gates.


## On-demand worker-only evaluation report

The extractor code includes an on-demand `evaluate_strategy_learning` worker action. It is deliberately separate from `process` and is not scheduled:
- It accepts only the verified worker token, not ordinary user authentication.
- It reads at most 800 `complete`/`partial` product rows from a bounded 1–48 hour window, default 24 hours.
- The query filters and orders by `fetched_at`, using the existing partial `product_extractions_price_refresh_idx`; it does not filter or sort on the unindexed `updated_at` column.
- The report builder keeps only records whose `_strategy_shadow` marker says sampled shadow and whose `_strategy_trials.mode` is `shadow`.
- It returns aggregate counts plus product-level domain holdout and unseen-domain platform/global holdout results. The response is advisory and previews at most 60 groups/evaluations.
- It performs no database writes, does not touch the queue, is not called from each extraction, and never changes method precedence.

Example worker request:

```json
{
  "action": "evaluate_strategy_learning",
  "window_hours": 24,
  "limit": 800
}
```

This is an on-demand diagnostic, not an active cron. The coordinator extractor is v49 in production; the report is advisory and cannot change extraction selection. A report result of `holdout_supported` remains a parser-evidence proxy, not independent ground truth.


## Independent EAN reference-label benchmark

The repository includes `urls_con_ean_verificado (1).json`, imported as a versioned, read-only source into private tables by the schema migration `20261225070000_ean_reference_corpus.sql` and three ordered seed migrations (`ean_reference_corpus_seed_1` through `_seed_3`). Each seed stays below 900 KB so it can be applied safely through Supabase's migration API. The current source is identified by Git blob SHA `44d430eccac54ee11b61931f24de1aca5647ca00` (updated 2026-12-18), with 5,467 unique product URLs, 5,467 checksum-valid GTIN-13 labels and 992 root domains. Older corpus versions are retained; only the source marked current feeds the views.

The benchmark joins labels to sampled shadow extractions by exact normalized URL (lowercase, fragment removed, and leading `www.` removed). It then expands only the EAN entries from `evidence._strategy_trials.trials` and compares each complete candidate preview with the independently labelled EAN. It reports candidate page precision/recall, value precision, false-positive pages and values, coverage, comparison with the legacy selected EAN, incomplete candidate previews, and a Wilson lower confidence bound.

Candidate previews are limited by the extractor to three values. When `candidate_count` exceeds the returned candidate-value array length, the page is marked as an incomplete preview and excluded from precision/recall scoring; it is not treated as either a success or a failure.

The independent-label split policy is stricter than the proxy benchmark:

- **Domain scope:** deterministic product holdout grouped by root domain and canonical 14-digit GTIN, so duplicate listings of the same GTIN within a store cannot leak across train and holdout.
- **Platform/global scope:** deterministic unseen-domain holdout. Any holdout GTIN that also appears in a training domain is excluded from holdout, preventing the same product identity from leaking across stores.

The split rows are exposed through `private.ean_shadow_ground_truth_splits`; metrics are exposed through `private.ean_shadow_ground_truth_method_stats`. Both are read-only, service-role-only views. A result can only be an advisory candidate for manual review; there is no automatic strategy promotion and no change to production extraction precedence.

**Current data limitation (2026-12-25):** 5,313 of the 5,467 reference URLs matched persisted product-extraction URLs, but only **2** of those matches had shadow-trial evidence. That is not enough to estimate a store-, platform-, or global strategy reliably. The views intentionally return insufficient evidence rather than manufacture a favorable benchmark. Increasing the shadow/reference overlap and independently reviewing more labels are prerequisites to any strategy change.


## Bounded independent EAN shadow collection

The independent-label benchmark has a separate on-demand collector. It is intentionally not attached to any cron or normal product/enrichment queue.

- It is a distinct Edge Function, ean-reference-shadow-collector, and accepts only the verified worker token.
- The explicit prepare action seeds a bounded campaign from reference pages assigned to unseen-domain holdout and excludes every GTIN represented in any training domain.
- The collect action claims at most five pages sequentially, with one URL per root domain per batch, an active-lease guard, a five-minute successful-domain cooldown, a 1.5-second inter-request delay, same-domain redirect enforcement, URL/IP safety checks, and a robots.txt check on every hop.
- It calls the existing deterministic extractor in explicit shadow mode and persists only EAN strategy trials, selected EAN metadata, checksums, HTTP status, duration and a SHA-256 page fingerprint. It does not retain HTML, write product rows, touch normal queues, invoke Gemini, alter cron, or change extraction precedence.
- Successful captures are unioned into private.ean_shadow_ground_truth_pages, so the existing GTIN-disjoint domain/platform/global splits and precision/recall gates evaluate the captured pages.
- The corpus has a dedicated `(normalized_url, source_blob_sha)` index so exact URL joins do not repeatedly scan a composite key whose leading column is the source hash. Batch collection checks campaign status first and only runs the bounded preparation query once, rather than repeating that query before every batch.
- The EAN shadow trial catalogue includes both `html_attribute_identifier` and `visible_labelled_sku_gtin`, matching two selected-source methods observed in production captures. These are evaluated independently of the legacy winner so their value can be measured even when they lose selection precedence.
- The extractor rejects a generic labelled EAN/GTIN field containing multiple distinct valid identifiers unless a single explicitly selected product variant maps one of them. Variant-qualified values such as `EAN Black`, `EAN Blue`, and `EAN Red` are collected into the `visible_variant_labelled_gtin` shadow trial with their variant labels; when the page marks the active option, only that variant's EAN is selected. If the active variant is unknown or ambiguous, the EAN remains unresolved rather than guessing.
- Holdout scoring excludes pages where multiple variant GTINs exist but no active option is resolved, or where the independent reference GTIN maps only to a non-selected variant. These observations are retained in `private.ean_shadow_ground_truth_variant_scope_exclusions` with the selected variant label and all labelled GTIN candidates; they are not counted as extractor false positives or baseline misses.
- Claims use deterministic round-robin across currently eligible platforms: each platform gets one URL per pass, then subsequent passes fill remaining slots if fewer than five platforms are available. A five-job batch therefore spans five platforms whenever five or more are eligible, and still enforces five distinct root domains, active leases, advisory locks and cooldowns. The isolated regression compares claimed platforms against the number actually eligible.
- Within each platform's round-robin slot, claims prefer root domains with no prior attempt in the current campaign. URLs from an already-attempted domain are deferred until that platform has no never-attempted eligible domain left; retries and cooldowns are preserved. This maximizes unseen-domain coverage before collecting second products from the same store.
- No campaign is prepared and no external page is fetched merely by applying the schema migration. Preparation and collection require explicit worker-only invocations.

The eligible unseen-domain / GTIN-disjoint pool was measured at 282 URLs across 105 domains and eight platforms. These are candidates, not successful captures; robots exclusions, redirects and fetch failures reduce actual coverage. Platform/global conclusions remain blocked until the existing gates pass on collected holdout observations.
