# Gemini multi-project credential pool

The extractor supports multiple Gemini API credentials through the Supabase Edge Function secret `GEMINI_API_KEYS`. The existing `GEMINI_API_KEY` secret remains supported as a backward-compatible single-key fallback. When `GEMINI_API_KEYS` is configured, the legacy key is also appended automatically if `GEMINI_PROJECT_ID` contains its real Google project ID and that key is not already listed. If `GEMINI_PROJECT_ID` is omitted while a pool is present, the legacy key is not added, because its project quota cannot be tracked accurately.

## Configure the secret

Set `GEMINI_API_KEYS` as a JSON array in Supabase Edge Function secrets. Set `GEMINI_PROJECT_ID` to the actual project ID for the existing `GEMINI_API_KEY` if you want it to remain in the pool automatically. Do not commit API keys, put them in a migration, or send them in chat.

```json
[
  {
    "id": "gemini-account-1",
    "label": "Gemini account 1",
    "project_id": "google-cloud-project-id-1",
    "api_key": "REDACTED",
    "rpm_limit": 15,
    "tpm_limit": 100000,
    "rpd_limit": 1500,
    "daily_input_token_budget": 80000,
    "daily_output_token_budget": 10000
  },
  {
    "id": "gemini-account-2",
    "label": "Gemini account 2",
    "project_id": "google-cloud-project-id-2",
    "api_key": "REDACTED",
    "rpm_limit": 15,
    "tpm_limit": 100000,
    "rpd_limit": 1500
  }
]
```

The rate limits above are examples only. Enter the values shown for the relevant project and model in Google AI Studio. A zero or omitted RPM/TPM/RPD value means the application does not impose a local limit for that dimension; provider 429 responses are still detected and cooled down.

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
