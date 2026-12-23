# Distributed Supabase sharding

## Goal and topology

SCRAPERCREATOR can grow from one Supabase project to one coordinator plus an arbitrary number of worker shards. The initial target is the existing coordinator and three additional free projects; the registry limit is configurable and currently defaults to 100 shards rather than being hard-coded to three.

The coordinator is the only authority for:
- shard registration and health;
- sticky domain-to-shard ownership and route epochs;
- the durable outbox/inbox event boundary;
- the global project memory, work log, product identity catalog and benchmark state.

Each worker shard owns its local catalog-discovery and extraction queues, products, extraction runs and store profiles for its assigned domains. Keep one whole domain on one shard so domain fairness and per-store learning are not split across projects.

This phase adds the coordinator schema, secure registration/heartbeat/routing APIs, and an idempotent event transport. It deliberately does **not** migrate existing product or queue rows, change cron schedules, deploy functions, or switch workers to distributed claiming. The coordinator config stays `distributed_enabled=false` until the next integration phase has made discovery, candidate admission and extraction workers obey the route map.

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

1. Land schema, unit/integration tests and coordinator endpoint in GitHub.
2. Apply coordinator migration and deploy coordinator function, while mode remains disabled.
3. Connect the three worker Supabase accounts/projects; verify each project is active, compatible and within its own Free limits.
4. Register worker shards and confirm heartbeats, schema versions, secret setup, DB capacity and health.
5. In a separate phase, adapt catalog admission and worker claim functions to route domains and deliver work through the outbox. Add canary and reconciliation tests before enabling traffic.
6. Migrate a small, explicitly selected domain set with idempotent import/checksums; do not bulk-move live queues until duplicate ownership and recovery tests pass.
7. Increase shard count only after per-shard queue drain, storage, IO, egress, latency and cost are measured.

## Not done by this phase

No worker shard has been provisioned or connected in this session. No Edge Function was deployed, no production migration applied, no cron or worker count changed, and no existing queue or product data was moved. The three worker projects are not visible in the current Supabase connection list yet.
