# Authenticated MCP server for the SCRAPERCREATOR shared brain

**Status:** Edge Function implementation in an isolated branch; no live OAuth settings or deployment.
**Date:** 2026-12-28.
**Depends on:** authenticated shared-brain RPC facade (PR #139).

## Endpoint

The Edge Function slug is `agent-shared-brain-mcp`. When deployed, the endpoint will be:

`https://<coordinator-project-ref>.supabase.co/functions/v1/agent-shared-brain-mcp`

It implements Streamable HTTP MCP with a fresh `McpServer` per request. It is not a public/anonymous tool server.

The request pipeline is ordered intentionally:

1. `withOAuthProtectedResource()` serves protected-resource metadata and the `WWW-Authenticate` challenge before authentication.
2. `withSupabase({ auth: 'user' })` verifies the Supabase Auth user token and supplies a caller-scoped Supabase client.
3. The MCP handler registers typed tools and calls only the fixed public `agent_*` RPC functions.

The Edge gateway's `verify_jwt = false` setting is necessary so the function middleware can answer OAuth discovery requests before a bearer token exists. It does **not** make the handler anonymous: the second middleware rejects unauthenticated tool requests. Do not remove either middleware or reverse their order.

## Tool surface

| Tool | Capability / effect |
|---|---|
| `agent_whoami` | Read the authenticated logical principal and connection |
| `agent_startup_packet` | Read a task-scoped startup packet (4,096-byte cap) |
| `agent_read_task` | Read one exact task |
| `agent_read_event` | Read one exact event UUID |
| `agent_list_claimable_tasks` | List work eligible for claim |
| `agent_claim_task` | Claim one task and receive fencing generation |
| `agent_renew_task_lease` | Renew the caller's current lease |
| `agent_release_task_lease` | Release the caller's current lease |
| `agent_append_event` | Append attributed continuity evidence |
| `agent_save_checkpoint` | Save a lease-bound handoff checkpoint |
| `agent_update_task_status` | Update a lease-bound task status |

Every write requires a UUID `request_id` for idempotency. Task-scoped writes require the current `lease_generation`. The database resolves identity from the verified token's `auth.uid()`; MCP input cannot choose a principal, role, connection, SQL statement, table, or RPC name.

The Edge Function uses no Supabase service-role/secret key. Database enforcement is in the typed RPC façade: the `agent_gateway_owner` function owner is `NOLOGIN NOBYPASSRLS`, is not a table owner or member of a privileged role, and receives only its explicit table grants and RLS policies. `anon` and `authenticated` have no direct access to the private tables.

RPC error messages are reduced to stable public error codes. The function does not log request bodies, tokens, authorization headers, or raw PostgreSQL error text. Inputs are bounded by Zod schemas and SQL payload-size checks; the MCP request Content-Length is capped at 64 KiB.

## OAuth prerequisites — not yet enabled

Before a real MCP client can complete authorization, the coordinator needs all of the following:

1. Supabase Auth OAuth 2.1 server enabled.
2. Dynamic OAuth client registration enabled, with a process to review/revoke client grants.
3. An Auth JWT signing key using ES256 or RS256 for the Supabase middleware token verification path.
4. A hosted sign-in and OAuth consent frontend. The repository now includes a small React/Vite application at `apps/agent-console`: login-only (no self-service signup) and an explicit consent route at `/oauth/consent`. It uses the Supabase JS SDK's `getAuthorizationDetails`, `approveAuthorization` and `denyAuthorization` methods.
5. Auth `site_url` set to the frontend's public origin, and `authorization_url_path = "/oauth/consent"`. The host must rewrite `/login` and `/oauth/consent` to the SPA entry point.

The consent frontend now exists in source, but it is not yet hosted or configured. This PR therefore leaves `[auth.oauth_server].enabled = false` and does not configure a production `site_url`. Do not enable the OAuth server or deploy either component until the frontend is hosted over HTTPS and the coordinator's asymmetric JWT signing setup is verified.

The consent flow follows the official Supabase OAuth Consent block's SDK sequence: load authorization details for the supplied `authorization_id`, show client/redirect/account/scope details, and require an explicit approve/deny decision. The current UI is a minimal custom React implementation; it does not implement OAuth protocol endpoints itself.

## Agent console

The static app lives in `apps/agent-console`. Copy `.env.example` to `.env.local` and set only:
- `VITE_SUPABASE_URL`
- `VITE_SUPABASE_PUBLISHABLE_KEY`

Never put a secret/service-role key in Vite variables; every `VITE_*` variable is shipped to the browser. Build with `npm install && npm run build` from `apps/agent-console`. The static host must rewrite `/login` and `/oauth/consent` to `/index.html`. There is no self-service signup; each Auth user is provisioned by an operator and bound to an approved principal/connection separately.

## Local validation sequence

1. Start a disposable local Supabase stack and apply the branch's migrations locally.
2. Create two separate test Auth users and bind each to a different private principal/connection using an operator-only local fixture. Never place service-role credentials in browser code or MCP clients.
3. Configure the local OAuth server and a local sign-in/consent route.
4. Run `supabase functions serve agent-shared-brain-mcp`.
5. Run `npx -y @modelcontextprotocol/inspector`, choose Streamable HTTP and connect to the local function URL.
6. Verify the unauthenticated initialize call returns `401` with a `WWW-Authenticate` protected-resource metadata URL.
7. Complete OAuth separately for both test users. Confirm `agent_whoami` returns distinct principal/connection IDs; both can read the same task; one can claim it; the other is denied the same lease; writes are attributed to the correct connection; and revoking one user/grant removes only that identity's access.
8. Re-run the isolated PostgreSQL contract suite from `scripts/test-agent-identity-gateway.sh`.

Do not treat API-agent or browser-automation tests as proof that two ChatGPT accounts are connected.

## ChatGPT compatibility

Custom MCP server connections in ChatGPT currently require an eligible ChatGPT Business or Enterprise/Edu workspace and are configured from ChatGPT web. They are not assumed to work for personal Free accounts. A working API agent connection is a separate transport and does not satisfy the two-real-ChatGPT-account acceptance gate.

## Scope

This implementation branch adds the MCP Edge Function, the login/consent SPA, a local function setting, a static contract test, CI type-check/build coverage, and this operational guide. It does not enable OAuth in any live Supabase project, provision users/clients/connections, configure keys, deploy, or alter production data.
