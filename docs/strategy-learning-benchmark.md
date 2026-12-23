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

The benchmark is exposed as a worker-only, on-demand report action in the extractor code, but it is not called by `processQueue`, is not scheduled, and is not consumed by extraction precedence. The existing `site_field_strategy_recommendations` profile view remains informational and is not the shadow-trial evaluator. As of 2026-12-23, production Edge Functions remain extractor v48 and discovery v29; the report action is code-only until a separately approved deployment. No worker schedule, queue, product row or production precedence is changed by this benchmark code.

## Production activation gates

Before the benchmark can drive an automatic selector:

1. Stabilize the production database and candidate admission/category-page claims.
2. Verify that post-v43 shadow observations are actually being persisted at the expected sample rate.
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

This is an on-demand diagnostic in the codebase, not an active cron or a production deployment. The last verified production Edge Function versions remain extractor v48 and discovery v29 (2026-12-23). A report result of `holdout_supported` is still advisory; independent labelled truth and an unseen-domain quality gate are required before any selector or canary.
