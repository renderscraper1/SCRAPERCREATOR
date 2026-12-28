# Agent identity and shared write gateway RFC

**Status:** Architecture decision proposed; no runtime or database changes in this RFC.
**Date:** 2026-12-28
**Depends on:** the task-scoped continuity bootstrap in PR #135.
**Strategic objective:** let at least five independent agents share SCRAPERCREATOR's operating memory and task system while preserving identity, least privilege, attribution and concurrency control.

## 1. Executive decision

Build one **authenticated MCP gateway** in front of the coordinator's shared memory. Use **Supabase Auth as the OAuth 2.1 authorization server** for interactive MCP clients, including ChatGPT when the account/workspace supports custom MCP connections. Run the MCP transport as a stateless Supabase Edge Function using the official Streamable HTTP pattern:

- `withOAuthProtectedResource()` advertises the protected-resource metadata and authorization server.
- `withSupabase({ auth: 'user' })` verifies the caller's Supabase Auth token.
- The MCP tools use only the caller-scoped Supabase client; Postgres RLS is the final access-control boundary.

The gateway exposes a small, allowlisted set of business operations. It does not expose arbitrary SQL, raw table CRUD, credentials, or general-purpose service-role access.

**Do not make the agents share one Supabase Auth user, one bearer token, or one privileged Supabase key.** Each independently operating account/runtime receives its own identity and revocable connection.

This choice is grounded in Supabase's current first-party MCP deployment guide, which explicitly supports ChatGPT MCP clients, Streamable HTTP on Edge Functions, Supabase Auth OAuth 2.1, and RLS-scoped calls. It avoids inventing a parallel authentication protocol unless later evidence shows a required capability is missing.

## 2. Critical identity distinction

SCRAPERCREATOR must represent three different things:

1. **Principal / role:** the logical worker and its responsibilities, e.g. REY (coordinator), CENTINELA (security/continuity), ATLAS (data architecture). Aliases are labels, not credentials.
2. **Authenticated connection:** one independently provisioned runtime/account connection with its own Supabase Auth user or other accepted credential, immutable connection ID, lifecycle and revocation state.
3. **Execution transport:** `chatgpt_mcp`, `api_agent`, `browser_automation`, `github_action`, or `human_operator`.

A ChatGPT account name supplied in a prompt or request body is **untrusted metadata**. A normal OAuth login to SCRAPERCREATOR proves which SCRAPERCREATOR identity authenticated; it does not cryptographically prove the caller's OpenAI/ChatGPT account identity. Record any account label as `claimed_account_label`, never as a verified provider subject. A future signed identity assertion from a supported provider can be added as a separate, verifiable identity source.

Each authenticated connection is mapped server-side to a principal and role. A single principal may have multiple connections, but every connection remains separately attributable and revocable. Five ChatGPT accounts therefore mean five distinct connection identities, not five prompts sharing the REY alias.

## 3. ChatGPT connectivity constraints (verified 2026-12-28)

The gateway should use the open MCP standard, but the deployment plan must not promise that every ChatGPT plan can attach it today:

- OpenAI's current help article says direct custom MCP server connections and full MCP support are available to ChatGPT Business and Enterprise/Edu workspaces on ChatGPT web. The same article documents OAuth setup and requires the provider to support refresh tokens (normally `offline_access`) for durable connections.
- ChatGPT Sites can host MCP-backed plugins, but Sites availability is listed for Plus, Pro, Business and Enterprise. OpenAI also says personal-account users cannot currently share a Site-hosted plugin directly with other ChatGPT users through invitations or a share link.
- Supabase's managed authorization for the Supabase MCP server inside ChatGPT is a separate beta requiring ChatGPT Business/Enterprise and Supabase Team/Enterprise with SSO. This RFC does **not** depend on that managed-authorization feature.

Therefore the immediate engineering test can use Supabase's OAuth flow and MCP Inspector. A real two-ChatGPT-account acceptance test must be run on eligible ChatGPT connections. If the intended five accounts remain on plans without custom MCP support, they cannot be counted as connected ChatGPT MCP agents yet; use separately authenticated API agents as a distinct interim transport, not as a claim that five ChatGPT sessions are connected.

This is a product-availability constraint, not a reason to abandon the shared gateway. The MCP endpoint stays transport-compatible so eligible ChatGPT accounts can attach later without rewriting the database policy layer.

## 4. Authentication and request path

### Interactive MCP clients

1. An operator provisions a Supabase Auth identity for each connection and binds it to a principal in private SCRAPERCREATOR metadata.
2. ChatGPT connects to the remote HTTPS MCP URL using OAuth 2.1.
3. Supabase Auth issues the authenticated session; the client approves the MCP application's consent request.
4. Every MCP tool call reaches the Edge Function with the user's access token.
5. The Edge Function validates that token through `withSupabase({ auth: 'user' })`.
6. The tool invokes a typed public RPC through the caller-scoped Supabase client, forwarding the user's access token.
7. The public RPC runs as a dedicated `agent_gateway_owner` database role (`NOLOGIN`, `NOBYPASSRLS`), derives the actor only from `auth.uid()`, and checks the active principal, connection and role capability.
8. The dedicated role has only the required table privileges and explicit RLS policies; it is not a table owner, superuser, or RLS-bypass role. Direct table access remains denied to `anon` and `authenticated`.
9. The RPC verifies the current lease/fencing generation for task-scoped writes and commits an append-only attribution record in the same transaction as the state change.

The current Supabase guide requires an asymmetric JWT signing key (ES256 or RS256), an enabled OAuth 2.1 server, dynamic client registration, and a hosted consent screen. These are explicit deployment prerequisites to verify before any coordinator rollout. Dynamic client registration must be monitored; operators must be able to review and revoke client grants.

### API agents and automation

Non-ChatGPT agents must be represented separately:

- An API agent uses an independently issued machine credential or OAuth client identity, with its own scopes, expiry and revocation.
- Browser automation receives a connection identity for the automation runtime, not the identity of whichever ChatGPT account happens to be logged into a browser.
- GitHub Actions and scheduled jobs use dedicated service identities and narrowly scoped capabilities.

No agent, prompt, repository, browser client or user-visible settings may contain the Supabase secret key (legacy `service_role` included). Any privileged key remains server-side. Prefer the newer named Supabase secret-key model for backend-only use; Supabase announced deprecation of the legacy `anon`/`service_role` keys in early 2027. A secret key bypasses RLS and is not an agent identity.

## 5. Data model to implement in a later migration

Keep the identity registry in the unexposed `private` schema. Proposed logical entities:

| Entity | Purpose | Critical fields |
|---|---|---|
| `agent_principals` | Logical worker and role assignment | `principal_id`, `agent_key`, `display_name`, `role_key`, `status` |
| `agent_connections` | One real client/runtime connection | `connection_id`, `principal_id`, `auth_user_id`, `transport_kind`, `claimed_account_label`, `status`, `created_at`, `revoked_at`, `last_seen_at` |
| `agent_role_capabilities` | Explicit role-to-capability allowlist | `role_key`, `capability`, `allowed` |
| `agent_task_leases` | Exclusive, expiring ownership of work | `task_id`, `connection_id`, `lease_generation`, `expires_at`, `heartbeat_at` |
| `agent_write_requests` | Idempotency and replay protection | `connection_id`, `request_id`, `payload_hash`, `result_ref`, `created_at` |
| `agent_activity_log` | Append-only identity and action attribution | `event_id`, `principal_id`, `connection_id`, `transport_kind`, `action`, `task_id`, `request_id`, `outcome`, `source_refs`, `created_at` |

Use `auth.users.id` as the authenticated account binding, not user-editable `user_metadata`. Keep role/capability authorization in protected database tables, or in trusted `app_metadata` only when token refresh/staleness is explicitly handled. The preferred initial implementation is a database-backed role registry so role changes take effect without trusting stale user-editable claims.

The identity registry does not replace the existing continuity tables. It adds an authenticated actor layer around them.

## 6. Tool and write contract

The MCP server exposes typed commands rather than table access:

**Read operations:** `agent_whoami`, `agent_startup_packet`, `agent_read_task`, `agent_read_event`, `agent_list_claimable_tasks`.

**Coordinated writes:** `agent_claim_task`, `agent_renew_lease`, `agent_release_task`, `agent_append_event`, `agent_save_checkpoint`, `agent_update_task_status`, `agent_submit_approval_request`.

Each write includes a client-generated `request_id` (UUID), schema-versioned payload and, for task-scoped operations, the current lease generation. The database enforces:

- identity is derived from the verified auth context; caller-supplied `principal_id`, `role_key`, `connection_id` or `actor` fields are ignored/rejected;
- connection and principal are active and bound to the same authenticated subject;
- the role grants the exact requested capability;
- task state transitions are valid;
- task-scoped writes require the active lease holder and matching fencing generation;
- the same `request_id` plus same payload returns the original result; the same ID with a different payload is rejected as a conflict;
- activity attribution and the domain write commit atomically;
- event and checkpoint history remains append-only; no transcript or hidden reasoning is stored.

No MCP tool may accept SQL, a table name, a PostgREST filter string, a function name, or an arbitrary JSON patch. Tool input schemas have bounded lengths and enumerated actions.

## 7. Leases and conflict prevention

A task can have at most one active lease. Claiming a task must be atomic. A lease has an expiry, heartbeat and monotonically increasing `lease_generation` (fencing token). Once a lease expires and another connection claims the task, an older connection's writes fail even if it continues running.

A default lease duration should be configurable (initial test value: 5 minutes) with renewal before expiry. Long-running work must checkpoint progress and renew while active. A lease prevents two agents from simultaneously owning one task; it does not prevent useful parallel work on distinct tasks.

Task dependencies and priority stay in the existing task queue. REY remains the coordinator that assigns exact task IDs and acceptance gates. Other agents may claim only tasks allowed by their capabilities and current dependency state.

## 8. Approval boundary

The gateway may autonomously permit reversible, auditable operations such as reading shared context, creating a branch, editing files, running tests and opening a PR when the connection's role allows them.

The following remain explicit owner-approval operations, implemented as separate commands with a recorded approval ID and scope:

- merging into protected/main branches;
- applying migrations to any live Supabase project;
- production deploys or changing production configuration;
- deleting or overwriting user/product/history data;
- issuing or rotating credentials, changing identity bindings, or elevating roles;
- enabling distribution to other databases/projects.

An agent cannot approve its own privileged action. Approval records bind the exact target, action, diff/commit or migration checksum, environment and expiry; a changed target invalidates approval.

## 9. RLS and key-handling rules

- Enable RLS on every exposed table. Keep identity, connection, lease, idempotency and activity tables in `private`.
- Expose only a narrow, documented API surface to authenticated MCP callers.
- Keep all registry and continuity tables in the unexposed `private` schema, with RLS enabled and direct table grants denied to `anon` and `authenticated`.
- Because the shared memory tables are private and their existing grants are service-role-only, expose only a small allowlist of typed public RPCs to authenticated MCP callers.
- Those RPCs use `SECURITY DEFINER` only under a dedicated `agent_gateway_owner` role that is `NOLOGIN` and `NOBYPASSRLS`; it is neither a table owner nor a member of a privileged role.
- Grant that role only the required table operations and explicit RLS policies. Revoke temporary schema `CREATE` privileges after transferring function ownership. Do not let this role create objects or bypass RLS at runtime.
- Every wrapper derives the actor from `auth.uid()`, checks connection/principal/role/capability state, validates a task lease/fencing generation for task-scoped writes, and writes attribution in the same transaction.
- Pin every function's `search_path`, revoke default `PUBLIC`/anon execution, grant execute only to `authenticated`, and prohibit arbitrary SQL, table names, function names or JSON patches. Never expose service-role or secret keys to the client.
- Never authorize with `raw_user_meta_data` / `user_metadata`.
- Never ship Supabase secret keys to an MCP client. Backend secrets are stored in Supabase Function secrets and never echoed into logs or responses.
- Redact Authorization headers, OAuth codes/tokens, credentials, and secret values from logs.
- Rate-limit by authenticated connection and operation; reject oversized bodies; validate content type and JSON schema.

## 10. Required regression and integration tests

### Database contract

1. Unknown, disabled, revoked and mismatched auth subjects are denied.
2. A caller cannot impersonate another principal by changing JSON fields.
3. Read-only role cannot write; a role without a capability gets a deterministic denial.
4. Two active connections can read the same shared task packet but remain separately attributed.
5. Two connections racing for one task produce exactly one active lease.
6. Expired lease and stale fencing generation reject writes.
7. Duplicate idempotency key returns the original result; changed payload with same key is rejected.
8. Event attribution and task mutation are atomic.
9. Authenticated clients cannot read credential/lease internals or bypass the API; anon has no access.
10. Existing task-scoped bootstrap remains read-only and retains its byte-cap/task-isolation tests.

### MCP and OAuth integration

1. Complete OAuth discovery and authorization-code + PKCE flow with a real MCP client.
2. Confirm refresh-token behavior and that the connection survives access-token expiry.
3. Verify `agent_whoami` returns the correct principal and connection for each test user.
4. Connect two separate identities through two MCP clients; both read the same shared packet, then write distinct attributed events.
5. Revoke one identity/grant and prove only that connection loses access.
6. Run negative tests for missing/expired token, insufficient scope and tampered tool payload.

### Acceptance gate

Do not call the multi-ChatGPT goal complete until **two independent real ChatGPT accounts** have separately authenticated and passed the shared-read, attributed-write, revocation and conflict tests. API-agent and browser-automation tests are useful earlier but do not satisfy this gate.

## 11. Delivery sequence

1. **Current RFC:** document the model and verify product constraints. No database or production mutation.
2. **Identity schema:** isolated migration plus disposable-Postgres tests; keep it additive and backward-compatible with current continuity memory.
3. **OAuth and MCP endpoint:** Edge Function + consent frontend + typed tools; local Supabase and MCP Inspector tests first.
4. **Two-identity canary:** two separate Supabase Auth users and two MCP client sessions; verify RLS, attribution, leases, idempotency and revocation.
5. **ChatGPT pilot:** attach two eligible ChatGPT accounts and verify the real end-to-end flow.
6. **Scale to five:** provision remaining principals only after the two-identity canary passes.
7. **Production integration:** separately review PR, apply migrations, configure OAuth/keys and deploy to the coordinator. No production changes are part of this RFC.

## 12. Explicit non-goals

This phase does not capture ChatGPT transcripts automatically, claim to identify OpenAI accounts from prompts, distribute service-role credentials, merge PR #135, deploy a function, apply a migration, delete/compact historical data, or fan out writes to the other Supabase projects.

## References

- Supabase, [Deploy MCP servers](https://supabase.com/docs/guides/ai-tools/byo-mcp) (updated 2026-12-16): official Edge Function + Streamable HTTP + OAuth 2.1 + RLS-scoped pattern.
- Supabase, [Securing Edge Functions](https://supabase.com/docs/guides/functions/auth): current auth modes and server-only secret-key handling.
- Supabase, [Migrating to publishable and secret API keys](https://supabase.com/docs/guides/getting-started/migrating-to-new-api-keys) (updated 2026-12-16): new key model and legacy-key deprecation.
- OpenAI, [Connecting custom MCP servers in ChatGPT](https://help.openai.com/en/articles/12584461-connecting-custom-mcp-servers-in-chatgpt) (updated 2026-12-18): availability, OAuth, refresh-token and workspace controls.
- OpenAI, [Hosting a plugin with ChatGPT Sites](https://help.openai.com/en/articles/20001547-hosting-a-plugin-with-chatgpt-sites): Sites/plugin availability and personal-account sharing limitation.
- Supabase, [Managed authorization in ChatGPT](https://supabase.com/blog/2026-12-17-supabase-mcp-now-supports-managed-authorization-in-chatgpt) (2026-12-17): separate beta and plan requirements.


## Implementation note — authenticated RPC façade

The first implementation slice is in the stacked shared-brain API branch. It adds typed public RPCs for identity, startup packet, task/event reads, claimable task listing, atomic task claim, lease renewal/release, event append, checkpoint save and task status updates.

The façade is intentionally `SECURITY DEFINER`, but its owner is a dedicated non-login `agent_gateway_owner` role with `NOBYPASSRLS`, minimal table grants and role-specific RLS policies. This avoids granting the ChatGPT/MCP client direct access to the `private` schema while also avoiding the much broader `postgres`/service-role execution context. The migration and contract tests run only in an isolated CI database until separately reviewed and deployed.
