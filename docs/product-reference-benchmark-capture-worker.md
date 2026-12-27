# Dedicated benchmark reference-page capture worker

## Scope

The product-reference-benchmark-capture service captures only manually reviewed product-detail pages into the private product reference benchmark table. It is an independent evidence path; it does not call the product extractor, write product_extractions, or touch normal extraction queues.

## Claim gate

The database claim RPC accepts only pages whose current manifest is candidate or annotating, whose stored robots audit is allowed, whose family/variant review is not ambiguous, and whose two URL-review records both say confirmed_product_detail. Category/listing/pagination routes, homepage redirects, unresolved 404s, robots-unknown pages and disallowed pages are not claimable.

Claims are short-lived UUID leases. A batch has at most five URLs and at most one URL per root domain. An expired lease can be reclaimed. Failed transient attempts are retried only after an explicit capture_next_attempt_at; attempts are capped at eight. Blocked and indeterminate results are not automatically retried. A coordinator claim excludes every domain present in the shard routing table; a shard claim is limited to domains with an active route owned by that exact shard. The same shard identity is passed to the shared origin-budget reservation, so claiming and reserving cannot silently disagree about ownership.

## Live fetch controls

For each URL and every redirect hop, the worker:
1. Calls the shared robotsPolicyForUrl implementation and fails closed on unavailable or denied robots policy.
2. Enforces Visit-time in UTC using the existing shared visit-time-policy.ts implementation.
3. Computes the strictest of the default one-second interval, Crawl-delay, and Request-rate; then atomically reserves the domain slot through reserve_scraper_cluster_origin_request. If the origin budget or schedule defers a request, the worker records a bounded, validated same-host resume_url and retries from that exact hop later instead of replaying the previous redirect and consuming the budget twice.
4. Uses manual redirects, allows only the same hostname or its canonical www alias, blocks HTTPS downgrades and redirects to the homepage, and rechecks robots on the next hop.
5. Limits each response to 2.5 MB in memory and 12 seconds per hop. Only HTTP success with HTML/XHTML/JSON content is accepted.
6. Computes SHA-256 over the raw response bytes. It persists the hash and bounded metadata, never the response body or a body excerpt.

## Content-Signal handling

Every capture is retained only as benchmark reference evidence and has training_ingestion=prohibited. ai-train=no and ai-input=no are preserved in the capture metadata even when a capture attempt is deferred or fails, and mark the page evaluation-only; they must never enter model training or strategy-learning input. These restrictions are monotonic across retries: a later response or robots read that omits a prior restriction cannot clear it. The SQL record RPC enforces the monotonic merge as a second line of defense and always writes training_ingestion=prohibited and both body-retention flags as false.

## RPC contract

- claim_product_reference_benchmark_capture_jobs: validates the candidate scope, returns bounded claims and lease tokens.
- record_product_reference_benchmark_capture_result: accepts only a live matching lease and a hash-only outcome; enforces required evidence for captured, rejects body-retention metadata and training-permission omissions, and persists only a bounded resume_url for scheduled retries.
- get_product_reference_benchmark_capture_status: returns live counts only.

All three RPCs are executable only by service_role; the worker additionally requires the existing extractor worker token in x-worker-token.

## Validation and rollout

Tests live in capture-policy.test.ts and capture-transport.test.ts. The transport tests exercise the real fetch orchestration with stubbed robots, origin-budget and HTTP dependencies: robots deny/unknown, canonical redirect deferral and resume, cross-domain redirect blocking, 404/429 handling, response-size limits and timeouts. CI runs Deno type-check, policy and transport tests, plus isolated PostgreSQL migration/lease integration tests. Integration tests verify coordinator/shard claim ownership, cross-shard exclusion, and that a successful retry cannot erase a previously recorded AI-train=no/evaluation-only restriction. Do not deploy, run collect, or mark any page captured until the migration and worker are reviewed and CI is green. After migration and function deployment, run only an explicit one-page canary, inspect robots/schedule/budget metadata and DB state, then expand gradually. The maturity metric remains unchanged until independent field labels and holdout evaluation demonstrate generalized capability.
