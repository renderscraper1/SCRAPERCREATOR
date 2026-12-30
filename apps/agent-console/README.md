# SCRAPERCREATOR agent console

Static React application for authenticated agent identities, shared task coordination and the **ChatGPT Free manual handoff** workflow.

## Primary workflow: ChatGPT Free

Personal ChatGPT Free accounts cannot connect directly to a custom MCP server in ChatGPT. The supported path in this project is therefore an explicit, auditable handoff:

1. An operator signs into this console using the separately provisioned SCRAPERCREATOR identity assigned to that agent.
2. The console resolves the identity from Supabase Auth, reads the shared queue and claims a task with a short renewable lease.
3. The console retrieves the task-scoped startup packet and creates a prompt containing the assigned identity, task objective, acceptance gate and shared context.
4. The operator copies that prompt into the agent's ordinary ChatGPT Free conversation.
5. The operator pastes ChatGPT's report back into this console. The console records the event, optional checkpoint and permitted task-state change against the authenticated connection and active lease.

This is a manual copy/paste bridge, not a native ChatGPT connector. It does not require a paid ChatGPT plan, a custom GPT, an OpenAI API key, API billing or an external AI agent runtime. Each agent has its own SCRAPERCREATOR login and registry mapping; ChatGPT account identity itself is not automatically read or verified by the console.

## Routes

- `/`: Free-account workflow overview.
- `/login`: sign-in for an existing, provisioned SCRAPERCREATOR identity. No public registration or self-assigned roles.
- `/bridge`: shared task queue, claim/lease, task startup prompt, report handoff and audit write-back.
- `/oauth/consent?authorization_id=...`: optional Supabase OAuth consent screen for external MCP-compatible clients. It is not required by the ChatGPT Free workflow.

## Local development

Copy `.env.example` to `.env.local` and set:

- `VITE_SUPABASE_URL`
- `VITE_SUPABASE_PUBLISHABLE_KEY`

Then:

```bash
npm install
npm run dev
```

Build with `npm run build`. The generated static site is in `dist/`.

## Identity provisioning

User accounts are not created by this app. An operator must provision a Supabase Auth user and bind that Auth subject to one SCRAPERCREATOR principal/connection in the private identity registry. The frontend never chooses its role or capabilities; the database resolves them from the authenticated subject. Never let an agent select its own role or another agent's identity.

The browser can only call the narrow authenticated RPC API. It does not receive a service-role key and does not access private tables directly. Task writes require the current lease generation; events are attributed to the authenticated connection.

## Zero-cost and security rules

- The supported operator workflow must remain usable with personal ChatGPT Free accounts.
- Do not add dependencies on ChatGPT Plus/Pro/Business/Enterprise/Edu, custom GPT creation, OpenAI API billing, paid model providers or paid hosting.
- Do not put Supabase secret/service-role keys, provider API keys or admin tokens in any `VITE_*` browser variable. Only the project URL and publishable key are public browser configuration.
- Use the existing free-tier Supabase project only within its available quota. Do not enable paid compute, upgrade a project or create a paid branch.
- No hosting provider or production OAuth deployment is configured by this app. A public, no-cost static-hosting path must be validated before launch; do not provision Render or another paid service.
- Supabase Auth session persistence is enabled with `persistSession: true`; the Supabase client manages its authenticated browser session storage.
- Separately, the Free Bridge stores only the active `task_id` and `lease_generation` in its own per-agent `localStorage` key so a page reload can attempt to renew the lease. It does not store report text in that recovery key.
- Neither browser-side item grants authority: the server re-derives the principal, role and capabilities from the authenticated session, and verifies lease ownership and fencing generation on every write.

## Build

```bash
npm install --no-audit --no-fund
npm run build
```

A static host must serve the SPA entry point for the application routes. Deployment, Supabase Auth URL configuration and production OAuth enablement remain separate gated steps; none is performed by the build.
