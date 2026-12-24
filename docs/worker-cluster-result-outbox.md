# Worker extraction result outbox

This migration adds a durable, per-worker outbox for completed and failed
product extraction attempts. It is separate from the extraction queue: an
extraction result is persisted once, and delivery to the coordinator can be
retried independently without re-fetching the product page.

## Safety defaults

- `private.scraper_worker_runtime.result_publishing_enabled` is added with
  `false` as its default.
- This result-outbox migration does not create a cron or enable extraction
  processing. The separate `worker_cluster_command_consumer` migration adds
  a dormant `scraper-cluster-worker-runtime` cron and a separate
  `command_consuming_enabled=false` feature flag.
- Workers remain in `standby`; neither migration enables processing or
  cluster routing by default.
- The outbox can record local extraction results while publishing is disabled.
- The publisher RPC returns the worker's Vault token only when the feature
  flag is explicitly enabled. Edge Function code never logs the token or
  event payload.
- All RPCs are executable by `service_role` only.

## Transactional record path

For each claimed queue row, the extractor uses the claim's current
`attempts` value and creates:

- `task_id`: the claimed queue row UUID.
- `task_attempt`: the attempt count returned by the claim RPC.
- `idempotency_key`: `product-extraction:<task_id>:<task_attempt>`.
- `url`: the original claimed queue URL, not a redirected final URL.
- `schema_version`: `1`.

The worker RPC verifies the task, attempt, URL/domain pairing, event schema,
and worker-owned field allowlist. It inserts the outbox event and changes the
local extraction queue state in one transaction. Repeated identical attempts
return the existing event; reusing a key with different payload bytes is a
hard conflict.

A failed event includes an error object and a bounded retry delay. Permanent
HTTP/robots failures and exhausted attempts are marked terminal locally; the
coordinator materializer now honors that explicit terminal flag as well.

## Delivery path

When manually enabled for a worker, the extractor's `publish_cluster_results`
action (also called after a normal worker `process` batch) claims a bounded
outbox lease and posts the event to the coordinator's authenticated
`/v1/inbox/receive` endpoint.

For coordinator-owned product tasks, the separate command consumer claims
`product.extract` events from the coordinator's `/v1/outbox/claim` endpoint,
persists the original central task UUID and URL locally, plus the
`discovered_from` URL and a bounded JSON snapshot of any central category
name/breadcrumb context. The coordinator's category UUID is kept inside that
JSON metadata, never inserted into the worker-local `category_id` foreign key.
The worker verifies the task URL, discovery source, and category snapshot before
acknowledging the command only after durable local persistence. It then
runs the existing extraction engine without admitting unrelated local catalog
candidates. In the same runtime tick, it claims and publishes a bounded batch
from the worker result outbox to the coordinator's `/v1/inbox/receive` endpoint;
only after that publication attempt does it record the runtime-success timestamp.
This keeps completed or failed extraction events from remaining stranded on a
worker. The coordinator claim uses a 30-second bounded request deadline and is
not blindly retried, because a timed-out claim may already have created leases.
Inbox result delivery uses a 30-second deadline and one retry with the same
event ID; coordinator materialization is idempotent. Catalog commands are
intentionally not consumed by this first runtime. Only an accepted or identical duplicate
response is acknowledged. Network errors, unavailable routes, and other
rejections release the event for retry with backoff; exhausted delivery
attempts enter `dead_letter`.

The coordinator acceptance RPC calculates the payload digest and enforces
idempotency. The coordinator materializer separately validates the active
domain owner and task attempt before changing central product/queue rows.

## Required activation gates

Do not set `result_publishing_enabled=true` or
`command_consuming_enabled=true` on any worker until:

1. The coordinator result inbox, materializer, dispatcher, canary-domain gate,
   and staged-readiness migrations are installed.
2. The worker command-consumer, result-outbox, heartbeat-timeout, and
   runtime-readiness migrations are installed on all four worker projects.
3. The coordinator and worker Edge Functions are deployed with matching code.
4. Keep global `distributed_enabled=false`; set `canary_enabled=true` with
   an empty allowlist and no routes while workers are first brought online.
5. Once both worker flags and the runtime cron are active, the heartbeat may
   report `runtime_ready=true` but must report
   `autonomous_processing=false` until one successful runtime tick has
   completed. The canary claim/routing path accepts `runtime_ready`; the global
   path still requires `autonomous_processing`.
6. Run an empty canary tick with no allowlisted domains. Verify zero commands,
   zero local extractions, zero published results, a persisted runtime-success
   timestamp, and then an `autonomous_processing=true` heartbeat.
7. Add a small explicit domain allowlist and sticky routes, then validate a
   real product task end-to-end: command claim, durable local task, extraction,
   result outbox delivery, coordinator inbox materialization, and one central
   result receipt.
8. Duplicate/replay and failure/retry cases must pass without double attempts
   or duplicate central product rows.

The coordinator dispatcher and inbox-materializer crons are installed inactive.
Keep periodic dispatch and global distribution disabled until the four-worker
canary has passed; only then activate those schedules and consider the global
mode gate.
