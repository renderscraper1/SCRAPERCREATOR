-- Read-only diagnosis of strategy outcomes by store/platform/field/method.
-- The rolling 24-hour source filter uses the existing partial fetched_at index.
-- JSONB array cardinality is underestimated by the planner, which can cause an
-- external merge sort. The stable SECURITY INVOKER function disables sort only
-- within its execution so PostgreSQL uses an in-memory HashAggregate instead.
-- No candidate_values, URLs, product IDs, or raw extracted values are returned.
-- Subcategory without a parent category and currency without a price are N/A.

create or replace function private.site_strategy_outcome_diagnostics_data()
returns table (
  domain text,
  platform text,
  field text,
  strategy_id text,
  strategy_kind text,
  window_hours integer,
  sampled_products bigint,
  strategy_trials bigint,
  attempted_trials bigint,
  not_attempted_trials bigint,
  candidate_found_trials bigint,
  no_candidate_trials bigint,
  invalid_only_trials bigint,
  valid_candidate_trials bigint,
  candidate_found_not_selected_trials bigint,
  valid_candidate_not_selected_trials bigint,
  selected_trials bigint,
  selected_final_present_trials bigint,
  selected_final_missing_trials bigint,
  incomplete_preview_trials bigint,
  final_field_present_trials bigint,
  final_field_missing_trials bigint,
  final_field_not_applicable_trials bigint,
  products_with_final_field_missing bigint,
  products_with_field_not_applicable bigint,
  reported_candidate_count bigint,
  reported_valid_candidate_count bigint,
  last_observed_at timestamptz,
  first_observed_at timestamptz
)
language sql
stable
security invoker
set enable_sort = off
as $function$
with source_products as (
  select
    pe.id as extraction_id,
    pe.domain,
    coalesce(nullif(btrim(pe.platform), ''), 'unknown') as platform,
    pe.fetched_at,
    pe.evidence,
    pe.ean,
    pe.name,
    pe.brand,
    pe.category,
    pe.subcategory,
    pe.price,
    pe.currency,
    pe.image_url
  from public.product_extractions pe
  where pe.status in ('complete', 'partial')
    and pe.fetched_at >= now() - interval '24 hours'
    and jsonb_typeof(pe.evidence) = 'object'
    and pe.evidence ? '_strategy_trials'
    and pe.evidence->'_strategy_trials'->>'mode' = 'shadow'
    and jsonb_typeof(pe.evidence->'_strategy_trials'->'trials') = 'array'
),
expanded_trials as (
  select
    sp.*,
    trial.value as trial
  from source_products sp
  cross join lateral jsonb_array_elements(sp.evidence->'_strategy_trials'->'trials') as trial(value)
  where jsonb_typeof(trial.value) = 'object'
    and trial.value->>'field' in (
      'ean', 'name', 'brand', 'category', 'subcategory',
      'price', 'currency', 'image_url'
    )
    and nullif(trial.value->>'strategy_id', '') is not null
),
normalized_trials as (
  select
    extraction_id,
    domain,
    platform,
    fetched_at,
    trial->>'field' as field,
    trial->>'strategy_id' as strategy_id,
    nullif(trial->>'strategy_kind', '') as strategy_kind,
    trial->>'attempted' = 'true' as attempted,
    trial->>'candidate_found' = 'true' as candidate_found,
    trial->>'selected' = 'true' as selected,
    case
      when coalesce(trial->>'candidate_count', '') ~ '^[0-9]{1,6}$'
      then (trial->>'candidate_count')::integer
      else null
    end as candidate_count,
    case
      when coalesce(trial->>'valid_candidate_count', '') ~ '^[0-9]{1,6}$'
      then (trial->>'valid_candidate_count')::integer
      else null
    end as valid_candidate_count,
    case
      when jsonb_typeof(trial->'candidate_values') = 'array'
      then jsonb_array_length(trial->'candidate_values')
      else null
    end as preview_count,
    ean,
    name,
    brand,
    category,
    subcategory,
    price,
    currency,
    image_url
  from expanded_trials
),
classified_trials as (
  select
    nt.*,
    case
      when candidate_count = 0 then true
      when candidate_count is not null
        and preview_count is not null
        and preview_count >= candidate_count then true
      else false
    end as candidate_preview_complete,
    case
      when field = 'ean' and nullif(btrim(ean), '') is not null then 'present'
      when field = 'name' and nullif(btrim(name), '') is not null then 'present'
      when field = 'brand' and nullif(btrim(brand), '') is not null then 'present'
      when field = 'category' and nullif(btrim(category), '') is not null then 'present'
      when field = 'subcategory' and nullif(btrim(subcategory), '') is not null then 'present'
      when field = 'subcategory' and nullif(btrim(category), '') is null then 'not_applicable'
      when field = 'price' and price is not null then 'present'
      when field = 'currency' and nullif(btrim(currency), '') is not null then 'present'
      when field = 'currency' and price is null then 'not_applicable'
      when field = 'image_url' and nullif(btrim(image_url), '') is not null then 'present'
      else 'missing'
    end as final_field_status
  from normalized_trials nt
)
select
  c.domain,
  c.platform,
  c.field,
  c.strategy_id,
  c.strategy_kind,
  24::integer as window_hours,
  -- The extractor builds trials from a per-page Map keyed by field|method,
  -- so each extraction contributes at most one row to each strategy group.
  count(*)::bigint as sampled_products,
  count(*)::bigint as strategy_trials,
  count(*) filter (where c.attempted)::bigint as attempted_trials,
  count(*) filter (where not c.attempted)::bigint as not_attempted_trials,
  count(*) filter (where c.candidate_found)::bigint as candidate_found_trials,
  count(*) filter (
    where c.attempted and not c.candidate_found and coalesce(c.candidate_count, 0) = 0
  )::bigint as no_candidate_trials,
  count(*) filter (
    where c.candidate_found
      and coalesce(c.valid_candidate_count, 0) = 0
      and c.candidate_preview_complete
  )::bigint as invalid_only_trials,
  count(*) filter (
    where c.candidate_found and coalesce(c.valid_candidate_count, 0) > 0
  )::bigint as valid_candidate_trials,
  count(*) filter (
    where c.candidate_found and not c.selected
  )::bigint as candidate_found_not_selected_trials,
  count(*) filter (
    where coalesce(c.valid_candidate_count, 0) > 0 and not c.selected
  )::bigint as valid_candidate_not_selected_trials,
  count(*) filter (where c.selected)::bigint as selected_trials,
  count(*) filter (
    where c.selected and c.final_field_status = 'present'
  )::bigint as selected_final_present_trials,
  count(*) filter (
    where c.selected and c.final_field_status = 'missing'
  )::bigint as selected_final_missing_trials,
  count(*) filter (
    where c.attempted and c.candidate_found and not c.candidate_preview_complete
  )::bigint as incomplete_preview_trials,
  count(*) filter (where c.final_field_status = 'present')::bigint as final_field_present_trials,
  count(*) filter (where c.final_field_status = 'missing')::bigint as final_field_missing_trials,
  count(*) filter (where c.final_field_status = 'not_applicable')::bigint as final_field_not_applicable_trials,
  -- One trial per extraction/field/strategy is guaranteed by the extractor's
  -- trialMap; count rows directly to avoid DISTINCT aggregate sorts.
  count(*) filter (
    where c.final_field_status = 'missing'
  )::bigint as products_with_final_field_missing,
  count(*) filter (
    where c.final_field_status = 'not_applicable'
  )::bigint as products_with_field_not_applicable,
  sum(coalesce(c.candidate_count, 0))::bigint as reported_candidate_count,
  sum(coalesce(c.valid_candidate_count, 0))::bigint as reported_valid_candidate_count,
  max(c.fetched_at) as last_observed_at,
  min(c.fetched_at) as first_observed_at
from classified_trials c
group by c.domain, c.platform, c.field, c.strategy_id, c.strategy_kind;
$function$;

revoke all on function private.site_strategy_outcome_diagnostics_data() from public, anon, authenticated;
grant usage on schema private to service_role;
grant execute on function private.site_strategy_outcome_diagnostics_data() to service_role;

create or replace view private.site_strategy_outcome_diagnostics
with (security_invoker = true)
as
select * from private.site_strategy_outcome_diagnostics_data();

revoke all on private.site_strategy_outcome_diagnostics from public, anon, authenticated;
grant select on private.site_strategy_outcome_diagnostics to service_role;

comment on function private.site_strategy_outcome_diagnostics_data() is
  'Stable SECURITY INVOKER aggregate for 24-hour strategy outcomes; local enable_sort=off avoids an external merge sort caused by JSONB array cardinality underestimation.';
comment on view private.site_strategy_outcome_diagnostics is
  '24-hour read-only strategy outcomes by domain, platform, field and strategy. Exposes no URLs, product IDs or candidate values. Subcategory without parent category and currency without price are not applicable rather than missing.';