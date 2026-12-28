# SCRAPERCREATOR agent console

Small static React application for Supabase Auth sign-in and OAuth 2.1 consent.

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

## Routes

- `/`: information page.
- `/login`: existing-account sign-in only. No user registration or role assignment.
- `/oauth/consent?authorization_id=...`: fetches the OAuth authorization details and requires a human approve/deny decision.

The static host must rewrite `/login` and `/oauth/consent` to `/index.html` (SPA fallback). Configure Supabase Auth's `site_url` to the hosted app origin and `authorization_url_path` to `/oauth/consent` only after hosting is ready.

## Security

All `VITE_*` values are public browser configuration. Only the Supabase project URL and publishable key belong here. Never add a secret key, legacy `service_role` key, admin API token or server credential.

User accounts are not created by this app. Provision each Auth user through an operator-only process, then bind that Auth subject to a principal/connection in the private registry. The frontend never chooses its role/capabilities; the database resolves them from the authenticated subject.


## Render static hosting

The repository root `render.yaml` defines this app as a Render static site:

- Root directory: `apps/agent-console`
- Build: `npm install --no-audit --no-fund && npm run build`
- Publish directory: `dist/`
- SPA rewrite: all paths resolve to `/index.html`
- Browser environment: only `VITE_SUPABASE_URL` and `VITE_SUPABASE_PUBLISHABLE_KEY`

Render static sites have no compute-instance charge, but they consume the workspace's included outbound bandwidth and build-pipeline minutes. Check the workspace allowance before publishing; static hosting is not a free unlimited backend. The blueprint does not create or deploy a service until an owner connects/synchronizes it in Render.

Do not publish the site or configure OAuth `site_url` until the coordinator Auth OAuth server has been prepared and a test project is ready. The app can be built and previewed without connecting to production.
