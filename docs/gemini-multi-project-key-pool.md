# Gemini multi-project credential pool

The extractor supports multiple Gemini API credentials through the Supabase Edge Function secret `GEMINI_API_KEYS`. The existing `GEMINI_API_KEY` secret remains supported as a backward-compatible single-key fallback. When `GEMINI_API_KEYS` is configured, the legacy key is also appended automatically if `GEMINI_PROJECT_ID` contains its real Google project ID and that key is not already listed. If `GEMINI_PROJECT_ID` is omitted while a pool is present, the legacy key is not added, because its project quota cannot be tracked accurately.

The extractor supports multiple Gemini API credentials through the Supabase Edge Function secret `GEMINI_API_KEYS`. The existing `GEMINI_API_KEY` secret remains supported as a backward-compatible single-key fallback.

Each entry needs only the API key and the **Project number** shown by Google AI Studio. You do not need to find a separate Google Cloud project ID, connect the Google accounts to one another, or manually enter RPM/TPM/RPD values. The numeric project number is used as the pool's unique quota bucket identifier. Separate Google accounts with different project numbers are tracked as separate projects.

## Configure the secret

Set `GEMINI_API_KEYS` as a JSON array in Supabase Edge Function secrets. Put the API key and the matching Project number together in each entry. Include the existing `GEMINI_API_KEY` in this array too if you want it to participate alongside the new accounts; alternatively, set `GEMINI_PROJECT_ID` to its Project number and it will be appended automatically. Do not commit API keys, put them in a migration, or send them in chat.

```json
[
  {
    "api_key": "PEGAR_CLAVE_API_DE_LA_CUENTA_1",
    "project_number": "NUMERO_DE_PROYECTO_DE_LA_CUENTA_1"
  },
  {
    "api_key": "PEGAR_CLAVE_API_DE_LA_CUENTA_2",
    "project_number": "NUMERO_DE_PROYECTO_DE_LA_CUENTA_2"
  },
  {
    "api_key": "PEGAR_CLAVE_API_DE_LA_CUENTA_3",
    "project_number": "NUMERO_DE_PROYECTO_DE_LA_CUENTA_3"
  }
]
```

No additional `rpm_limit`, `tpm_limit` or `rpd_limit` fields are required. Google enforces the actual project/model limits and reports exhaustion (HTTP 429); the pool records the event and applies the returned retry time when available. A local daily token safety budget remains configurable through `GEMINI_DAILY_INPUT_TOKEN_BUDGET` and `GEMINI_DAILY_OUTPUT_TOKEN_BUDGET`, with the existing defaults retained if those environment variables are not set.

**The `project_number` must be the number displayed for that API key in its AI Studio key-details window.** The parser also accepts the resource string shown as `projects/100000000001` and normalizes it to the numeric project number.

**Important:** `project_id` is the Google Cloud / AI Studio project that owns the API key, not the Google account email. Keys belonging to the same project must use the same `project_id`; they share one quota bucket. Different projects use separate quota buckets. The system will not count two keys from one project as two independent quotas. When limits are accidentally inconsistent across keys in the same project, the pool enforces the most conservative positive configured limit for that project/model.

## What the pool tracks

- Requests, estimated reservations and actual input/output tokens per project and model.
- Successful, failed and last-used counts for each credential ID (never the API key itself).
- Project-level RPM, TPM, RPD and local daily token budgets.
- Credential-level cooldown for invalid/restricted keys.
- Project-level cooldown for rate limits and temporary service overload.
- RPD reset at midnight America/Los_Angeles, including daylight-saving changes.
- The provider's `Retry-After` / `retryDelay` when present.

A rate-limit response for one project does not stop the other configured projects. A 401/403 cools down that credential and allows a different key to be tried. A 429 cools down the project, because changing the key does not bypass project-level quota. Separate projects may still share a Google billing account or billing-tier spend cap; this pool cannot turn a shared billing cap into independent spend capacity.

## Monitor usage in Supabase

Project/model summary:

```sql
select *
from private.gemini_api_usage_dashboard
order by quota_project_id, model;
```

Recent API attempts:

```sql
select created_at, credential_id, credential_label, quota_project_id, model,
       outcome, http_status, input_tokens, output_tokens, error_code, retry_at
from private.gemini_api_usage_events
order by created_at desc
limit 100;
```

The registry tables never store API key material. Only the Edge Function secret contains the actual keys.
