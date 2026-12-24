# Distributed Supabase sharding

## Goal and topology

SCRAPERCREATOR can grow from one Supabase project to one coordinator plus an arbitrary number of worker shards. The initial target is the existing coordinator and three additional free projects; the registry limit is configurable and currently defaults to 100 shards rather than being hard-coded to three.

The coordinator is the only authority for:
- shard registration and health;
- sticky domain-to-shard ownership and route epochs;
- the durable outbox/inbox event boundary;
- the global project memory, work log, product identity catalog and benchmark state.

Each worker shard owns its local catalog-discovery and extraction queues, products, extraction runs and store profiles for its assigned domains. Keep one whole domain on one shard so domain fairness and per-store learning are not split across projects.

The base control plane provides secure registration/heartbeat/routing APIs and an idempotent event transport. The product-extraction integration adds a second, deliberately gated layer: central product queue dispatch, worker-side command consumption, and result materialization back on the coordinator. A domain canary is supported while `distributed_enabled=false`; the global flag remains off until all four workers pass an end-to-end canary. Category discovery is still a separate, not-yet-distributed workstream: do not enqueue `catalog.*` commands until its candidate/page result synchronization is implemented and tested.

## Product extraction command path

The product path is intentionally coordinator-owned and domain-sharded:

1. The coordinator keeps the authoritative `product_extraction_queue`, global `product_extractions`, identity catalog, and project memory/work log.
2. `dispatch_scraper_cluster_product_jobs()` assigns each eligible domain once with weighted rendezvous hashing, then writes a durable `product.extract` event to the coordinator outbox. It preserves the central task UUID, URL, starting attempt count, and max attempts. The central attempt counter is not incremented at dispatch.
3. The worker command consumer claims only events for its shard, validates the URL/domain pair, persists the same task UUID into the local queue, and verifies that the durable row has the same URL and discovery source before acknowledging the coordinator command. When the central task has a validated catalog category, the command also carries a bounded JSON snapshot (central category ID for provenance, category name, canonical category URL, breadcrumb path and source). The worker stores this in a separate JSONB column rather than copying the coordinator UUID into its local `category_id` foreign key; this lets workers without a replicated catalog still use the central category context during extraction.
4. The worker's existing extraction engine claims that local row, extracts it, and writes a durable local result-outbox event. The autonomous runtime tick then publishes a bounded batch from that result outbox to the coordinator inbox before recording its runtime-success timestamp. It does not admit arbitrary local catalog candidates while processing coordinator commands.
5. The worker result publisher sends the event to `/v1/inbox/receive`. The coordinator validates current domain ownership, UUID, URL, attempt number, and idempotency key before materializing the product/queue result and writing a receipt.

A delivery retry must reuse the same task UUID and attempt. A subsequent extraction attempt reuses the task UUID with the next attempt number. The dispatcher serializes its ticks and limits each domain to one in-flight product. When a command's delivery lease expires, it is made available again; after delivery attempts are exhausted, an expired central task lease releases the same UUID/attempt for an idempotent redelivery. Local and central queues must never independently claim the same routed domain. The central dispatcher serializes its ticks and admits at most one in-flight product per domain. When an outbox command exhausts delivery retries and the matching central lease expires, the dispatcher reopens that same command key and task UUID; the worker's local insert is idempotent, so a redelivery cannot create a second queue task. The coordinator's local claim RPC therefore skips domains with an active distributed route while that domain is enabled for canary/global routing.

### Canary and activation gates

The coordinator config has `canary_enabled` and `canary_domains`. While global distribution is disabled, only normalized domains in that allowlist may receive or return commands. This restriction is enforced in the coordinator Edge Function and inside the SQL outbox-claim RPC; it is not only a UI/API check.

The coordinator migration creates two cron jobs inactive:
- `scraper-cluster-product-dispatcher`
- `scraper-cluster-inbox-materializer`

The worker migration creates `scraper-cluster-worker-runtime` inactive. Each worker has two independent feature flags:
- `command_consuming_enabled`
- `result_publishing_enabled`

The heartbeat reports two distinct capabilities:
- `runtime_ready=true` when both worker flags are enabled, the worker is in `standby` or `healthy`, and the runtime cron is active. This permits a worker to receive an explicitly allowlisted canary command before its first successful tick.
- `autonomous_processing=true` only when `runtime_ready` is true and the consumer has recorded a successful runtime tick within the last 150 seconds.

This separation avoids a first-tick deadlock: the coordinator must allow the canary's first command to be claimed before the worker can prove a successful run. In canary mode, route assignment, command enqueue, and command claim require `runtime_ready`; in global mode they require `autonomous_processing`. Global activation still requires every registered, non-disabled worker to be healthy, schema-compatible, heartbeat-fresh, and autonomous. Heartbeat delivery uses a 30-second `pg_net` timeout. The worker command claim has a 30-second single-attempt deadline; it is not automatically retried because a timed-out claim may already have created leases. Result delivery to the coordinator inbox uses a 30-second timeout and one bounded retry, safe because the event ID is idempotent. A stale runtime success removes `autonomous_processing` while preserving `runtime_ready` as long as the consumer remains configured and its cron is active. A canary receipt still requires a real coordinator inbox materialization and result receipt; a capability heartbeat alone is not extraction proof.

Activation order:
1. Apply the coordinator canary-dispatch and staged-readiness migrations, and the worker command-consumer, heartbeat-timeout, and runtime-readiness migrations. Deploy the matching coordinator and extractor Edge Function code.
2. Keep `distributed_enabled=false`. Turn on `canary_enabled` with an empty allowlist, no routes, and both coordinator dispatcher/materializer crons inactive.
3. Enable both worker flags and activate each worker runtime cron. Send a heartbeat after the runtime cron is active; it should advertise `runtime_ready=true` and `autonomous_processing=false`. Run one empty canary tick with no allowed domains. The tick must claim zero commands, publish zero results, and record a runtime-success timestamp. The next heartbeat should then advertise `autonomous_processing=true`.
4. Only after all intended workers pass the empty tick, add a small explicit domain allowlist and create sticky routes. Use real central queue tasks; do not seed made-up product results. Canary route assignment/claims accept `runtime_ready`, so a previously unproven worker can execute its first real task.
5. Manually dispatch a bounded canary batch while the periodic dispatcher remains inactive. Confirm each task is claimed by exactly one worker, durably persisted locally, extracted, placed in the local result outbox, delivered to the coordinator inbox, materialized, and represented by one central result receipt. Replays must not create duplicate products or increment an attempt twice.
6. After the four worker receipts are verified, activate the coordinator dispatcher/materializer crons. Only after every registered worker remains autonomous should the canary restriction be removed and `distributed_enabled=true` enabled.

If any canary fails, disable the canary and worker runtime flags/jobs. Do not turn on global distribution to “see whether it works.”

### Deliberate scope boundary

This first command consumer processes `product.extract` only. It does not yet process `catalog.discover` or `catalog.process_category_page`. Product results travel through the result inbox; catalog discovery requires its own versioned result envelope and reconciliation path before it can be moved off the coordinator. The worker's historical catalog imports are metadata, not evidence that catalog jobs are running.

## Safety properties

- Each shard has a per-project token. The coordinator stores only its SHA-256 hash; the raw token is returned once by registration and must be saved as an Edge Function secret on that worker project.
- The coordinator admin token and shard tokens are never written to GitHub, database rows, project memory or logs.
- Browser roles have no grants on the public-schema control tables; RLS is enabled. Only backend service-role code can read or mutate them.
- Route creation uses weighted rendezvous hashing. Existing routes are sticky: adding a shard affects only newly assigned domains. Rebalancing is an explicit operation, not an automatic side effect of a heartbeat.
- An unavailable owner fails closed. The coordinator does not reassign its domains automatically, preventing two databases from processing the same store or fragmenting its learning history.
- Workers must send heartbeats at least every 120 seconds to remain eligible. Stale heartbeats stop new routing and event claims; the coordinator fails closed rather than moving a domain automatically.
- Outbox claims use `FOR UPDATE SKIP LOCKED`, bounded leases, retry limits and a fresh fencing token per claim. Delivery is at-least-once; consumers must be idempotent.
- Inbox `event_id` is a primary-key idempotency boundary. Replaying the same event cannot overwrite its first accepted payload.
- The design supports more than three shards; `max_shards` is configurable up to 500. Increasing the number does not combine Free-plan limits into one database or compute pool.

## Coordinator-only setup

1. Apply `supabase/migrations/20261223041324_distributed_shard_control_plane.sql` to the existing coordinator project only.
2. Deploy `scraper-cluster-coordinator` to the coordinator project. Its `verify_jwt=false` setting is intentional because it uses separate admin and per-shard tokens; every non-health endpoint validates one of those tokens.
3. Add a strong random value as coordinator Edge Function secret `SCRAPER_CLUSTER_ADMIN_TOKEN`.
4. Keep `distributed_enabled=false`.

Never add `SUPABASE_SECRET_KEY`, `SUPABASE_SERVICE_ROLE_KEY`, database passwords or shard tokens to source control. Supabase Edge Function secrets are configured in the project dashboard or with `supabase secrets set`; a secret name must not use the reserved `SUPABASE_` prefix.

## Registering each worker project

Before registering a worker:
1. Apply the compatible worker-schema migrations to that project and verify the schema version.
2. Deploy the same tested `universal-product-extractor` and `site-catalog-discovery` code to it.
3. Create one unique shard ID such as `worker_a`, `worker_b` or `worker_c`.

Call the coordinator's `POST /v1/admin/shards/register` with `x-cluster-admin-token` and a body like:

```json
{
  "shard_id": "worker_a",
  "project_ref": "<20-character-project-ref>",
  "project_url": "https://<20-character-project-ref>.supabase.co",
  "region": "us-east-1",
  "schema_version": 1,
  "worker_version": "scrapercreator-main-<commit>",
  "capacity_weight": 1,
  "capabilities": {
    "catalog_discovery": true,
    "product_extraction": true
  }
}
```

The response contains `shard_token` exactly once. Immediately set it on that worker project as `SCRAPER_CLUSTER_SHARD_TOKEN`. Do not paste it into GitHub or project memory. Call `POST /v1/heartbeat` with `x-shard-id` and `x-shard-token` to mark the shard healthy after its schema and worker version match the coordinator's required schema version.

## Coordinator API

- `GET /health`: public, non-sensitive health summary.
- `POST /v1/admin/shards/register`: register or rotate a shard token; admin token required.
- `POST /v1/heartbeat`: shard-authenticated worker heartbeat and schema compatibility check.
- `POST /v1/routes/resolve`: admin-authenticated, first-assignment resolution for a domain; existing ownership is sticky.
- `POST /v1/outbox/enqueue`: admin-authenticated, idempotently enqueue a work command for the domain's owner. Allowed commands: `catalog.discover`, `catalog.process_category_page`, `product.extract`, `product.enrich`.
- `POST /v1/outbox/claim`, `/ack`, `/nack`: shard-authenticated delivery with lease fencing.
- `POST /v1/inbox/receive`: shard-authenticated, ownership-checked, idempotent result/telemetry receipt. Allowed results: `catalog.discovered`, `catalog.category_page.completed`, `product.extraction.completed`, `product.extraction.failed`, `product.enrichment.completed`, `strategy.observed`, `worker.metrics`.

Work flows from coordinator outbox to shard claim/ack. Results and learning evidence flow from shard inbox back to the coordinator. Each event carries its domain, so the coordinator can enforce the owner route in both directions. Use HTTPS only. Keep request payloads small; event payloads are capped at 40 KB. Do not ship raw HTML or full product-page snapshots through the control plane; send references and compact normalized evidence.

## Rollout sequence

1. Keep GitHub as the source of truth for migration/function changes and CI; keep Supabase project memory and work log on the coordinator as the operational source of truth.
2. Verify all four worker projects, their shared schema version, worker identity secrets, and heartbeat freshness.
3. Complete the product-extraction canary sequence above before enabling full distribution.
4. Only after product routing is proven, design and test the separate catalog-discovery event/result contract.
5. Migrate a small, explicitly selected set of domain-owned metadata with idempotent import/checksums. Do not copy the entire live queue to every worker.
6. Increase throughput only after per-shard queue drain, storage, IO, egress, latency, and error rates are measured.

## Observed infrastructure state (2026-12-24)

The four worker Supabase projects are already registered in the coordinator and their heartbeats report `healthy`. That is connectivity/schema health only. Their runtime rows remain `standby`, worker command consumption and result publishing remain disabled, and only the heartbeat cron is active. The cluster's global `distributed_enabled` flag remains false.

Worker 8991 contains a partial import of catalog metadata; workers 9991, 7991, and 6991 have no imported business rows yet. The previous shard-data migration runs were cancelled. There are no verified active domain routes or completed distributed product results. Do not report the cluster as operational until the end-to-end canary has produced coordinator result receipts from all four workers.

No production migration, Edge Function deployment, worker cron activation, or global-mode change is part of the code-only implementation branch until CI passes and the rollout steps are explicitly executed.
