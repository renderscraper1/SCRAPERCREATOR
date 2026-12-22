# Bounded, domain-fair queue claims

## Why

The original product and category claim functions recomputed `max(updated_at)` by domain from every row in their queue on every worker invocation. The product claim also parsed the same URL host repeatedly while building the domain summary, ranking pending work and checking active leases.

Those full-queue aggregates are not necessary to enforce the important invariant: a batch may claim at most one item per domain, and a domain with a live lease is excluded.

## Replacement

The new functions keep one small private activity row per domain:

- `private.site_category_domain_claim_activity`
- `private.product_extraction_domain_claim_activity`

A successful claim updates each selected domain's `last_claimed_at` in the same transaction as the queue lease. Unseen domains sort first; previously claimed domains are rotated by oldest claim time. The activity ledger stays proportional to distinct domains, not to product URLs or category pages.

The product worker computes each candidate's normalized domain once in a bounded materialized CTE, then ranks candidates per domain. GTIN revalidation priority is retained. Both functions keep stale-lease behavior, attempt limits, active-domain exclusion and `FOR UPDATE SKIP LOCKED`.

Partial lock-time indexes support stale-lease recovery and active-domain enumeration without scanning all completed/pending work.

## Validation

The isolated PostgreSQL test loads 42,384 category pages across 721 domains and 20,000 product URLs across 721 domains. It verifies:

- one row per domain in each claim batch;
- no domain repeated while its first lease remains active;
- activity-ledger updates;
- category stale-lease reclaim and product stale-lease deferral;
- product GTIN revalidation priority;
- valid partial indexes; and
- each measured claim batch under a 2-second ceiling.

The migration does not increase worker count, alter cron schedules, change product field extraction, or modify historical product records.
