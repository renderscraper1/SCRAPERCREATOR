# SCRAPERCREATOR — AI Shadow Supervisor

This Worker evaluates at most one manifest-backed, submitted Bridge report per hourly Cron run using Cloudflare Workers AI Clef.

## Safety model

- The Worker is an independent machine principal: `scrapercreator_supervisor_service`, transport `api_agent`.
- It authenticates to the Bridge RPC with an HMAC-SHA-256 key generated and retained inside a private, SQLite-backed Durable Object. Durable Object storage is encrypted at rest by Cloudflare (AES-256); the Bridge stores the same key in Supabase Vault after one-time SHA-256 proof-of-possession.
- It does not use Supabase `service_role`, a human JWT, or REY's human principal.
- The RPC allowlist has only three operations: list manifest-backed submitted reports, read/reconstruct a report with SHA-256 verification, and append an immutable shadow recommendation.
- It cannot accept or return a task, modify task status, reassign work, update dependencies, run arbitrary SQL, or deploy to production.
- Reports are untrusted data. The model is instructed not to follow instructions embedded in a report.
- The model result is a recommendation only. No automatic accept/return path exists.

## Free-tier limits

The schedule is one run per hour, with a maximum of one report per cycle. The Worker skips reports larger than 24,000 characters rather than truncating them before inference. The model is `@cf/cloudflare/clef`.

## Required bindings

- `AI`
- `SUPERVISOR_KEY_STORE` — private SQLite-backed Durable Object namespace.
- `SUPABASE_URL`
- `SUPABASE_PUBLISHABLE_KEY`

The HMAC key is generated inside the Durable Object and stored in its private encrypted storage. The Worker reads it only through the internal namespace binding. The GET fingerprint endpoint exposes only the SHA-256 fingerprint, never the key. A separate POST bootstrap endpoint transfers the Durable Object-owned key directly to the Bridge after its pre-registered commitment matches; its response contains status flags only, never key material. Keep `workers.dev` disabled except during the deliberate one-time bootstrap request, then disable it again.

Never put the HMAC key or any Supabase service_role key in GitHub, plain-text Worker variables, or logs.

## Disable / revoke

The Bridge credential row in `private.agent_supervisor_machine_credentials` can be disabled or its connection/principal revoked. This fails closed immediately. Removing the Cloudflare Cron schedule stops automatic runs. Deleting the Worker is not required for credential revocation.

## Evaluation

The Bridge stores each evaluation in `private.agent_supervisor_shadow_decisions` and appends a `test_result` event tagged `supervisor_shadow`. The Bridge task itself remains `submitted`.
