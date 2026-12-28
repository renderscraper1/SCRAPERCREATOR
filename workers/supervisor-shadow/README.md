# SCRAPERCREATOR — AI Shadow Supervisor

This Worker evaluates at most one manifest-backed, submitted Bridge report per hourly Cron run using Cloudflare Workers AI Clef.

## Safety model

- The Worker is an independent machine principal: `scrapercreator_supervisor_service`, transport `api_agent`.
- It authenticates to the Bridge RPC with an HMAC-SHA-256 secret stored in Cloudflare Worker Secrets and Supabase Vault.
- It does not use Supabase `service_role`, a human JWT, or REY's human principal.
- The RPC allowlist has only three operations: list manifest-backed submitted reports, read/reconstruct a report with SHA-256 verification, and append an immutable shadow recommendation.
- It cannot accept or return a task, modify task status, reassign work, update dependencies, run arbitrary SQL, or deploy to production.
- Reports are untrusted data. The model is instructed not to follow instructions embedded in a report.
- The model result is a recommendation only. No automatic accept/return path exists.

## Free-tier limits

The schedule is one run per hour, with a maximum of one report per cycle. The Worker skips reports larger than 24,000 characters rather than truncating them before inference. The model is `@cf/cloudflare/clef`.

## Required bindings

Non-secret configuration:
- `AI`
- `SUPABASE_URL`
- `SUPABASE_PUBLISHABLE_KEY`

Secret binding:
- `SUPERVISOR_HMAC_SECRET` (same random secret stored in Supabase Vault)

Never place the HMAC secret or any Supabase secret/service_role key in this repository.

## Disable / revoke

The Bridge credential row in `private.agent_supervisor_machine_credentials` can be disabled or its connection/principal revoked. This fails closed immediately. Removing the Cloudflare Cron schedule stops automatic runs. Deleting the Worker is not required for credential revocation.

## Evaluation

The Bridge stores each evaluation in `private.agent_supervisor_shadow_decisions` and appends a `test_result` event tagged `supervisor_shadow`. The Bridge task itself remains `submitted`.
