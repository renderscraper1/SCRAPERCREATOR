# Worker extraction result outbox

This migration adds a durable, per-worker outbox for completed and failed
product extraction attempts. It is separate from the extraction queue: an
extraction result is persisted once, and delivery to the coordinator can be
retried independently without re-fetching the product page.

## Safety defaults

- \`private.scraper_worker_runtime.result_publishing_enabled\` is added with
  \`false\` as its default.
- No cron, scheduled Edge Function, or background loop is created.
- Workers remain in \`standby\`; this migration does not enable extraction
  processing or cluster routing.
- The outbox can record local extraction results while publishing is disabled.
- The publisher RPC returns the worker's Vault token only when the feature
  flag is explicitly enabled. Edge Function code never logs the token or
  event payload.
- All RPCs are executable by \`service_role\` only.

## Transactional record path

For each claimed queue row, the extractor uses the claim's current
\`attempts\` value and creates:

- \`task_id\`: the claimed queue row UUID.
- \`task_attempt\`: the attempt count returned by the claim RPC.
- \`idempotency_key\`: \`product-extraction:<task_id>:<task_attempt>\`.
- \`url\`: the original claimed queue URL, not a redirected final URL.
- \`schema_version\`: \`1\`.

The worker RPC verifies the task, attempt, URL/domain pairing, event schema,
and worker-owned field allowlist. It inserts the outbox event and changes the
local extraction queue state in one transaction. Repeated identical attempts
return the existing event; reusing a key with different payload bytes is a
hard conflict.

A failed event includes an error object and a bounded retry delay. Permanent
HTTP/robots failures and exhausted attempts are marked terminal locally; the
coordinator materializer now honors that explicit terminal flag as well.

## Delivery path

When manually enabled for a worker, the extractor's \`publish_cluster_results\`
action (also called after a normal worker \`process\` batch) claims a bounded
outbox lease and posts the event to the coordinator's authenticated
\`/v1/inbox/receive\` endpoint. Only an accepted or identical duplicate
response is acknowledged. Network errors, unavailable routes, and other
rejections release the event for retry with backoff; exhausted delivery
attempts enter \`dead_letter\`.

The coordinator acceptance RPC calculates the payload digest and enforces
idempotency. The coordinator materializer separately validates the active
domain owner and task attempt before changing central product/queue rows.

## Required activation gates

Do not set \`result_publishing_enabled=true\` on any worker until:

1. The coordinator result inbox and materializer migration are installed.
2. The worker-to-coordinator acceptance endpoint is deployed and all checks
   pass.
3. A domain route is assigned to the same worker shard and has passed a
   canary.
4. The coordinator's \`distributed_enabled\` mode is enabled through the
   explicit cluster rollout process.
5. A replay/idempotency test has passed with the worker still in standby.

This PR does not perform any of those activation steps.
