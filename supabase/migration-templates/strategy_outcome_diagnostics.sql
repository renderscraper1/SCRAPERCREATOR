-- Read-only diagnosis of strategy outcomes by store/platform/field/method.
-- The view is deliberately restricted to recent shadow trials. It never expands or
-- exposes candidate_values, URLs, product identifiers, or raw extracted values.
-- Subcategory is not applicable when the parent category is absent; currency is
-- not applicable when there is no product price. Those cases are excluded from
-- final-field-missing counts rather than reported as extraction failures.

create or replace view private.site_strategy_outcome_diagnostics
with (security_invoker = true)
as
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
  domain,
  platform,
  field,
  strategy_id,
  strategy_kind,
  24::integer as window_hours,
  count(distinct extraction_id)::bigint as sampled_products,
  count(*)::bigint as strategy_trials,
  count(*) filter (where attempted)::bigint as attempted_trials,
  count(*) filter (where not attempted)::bigint as not_attempted_trials,
  count(*) filter (where candidate_found)::bigint as candidate_found_trials,
  count(*) filter (
    where attempted and not candidate_found and coalesce(candidate_count, 0) = 0
  )::bigint as no_candidate_trials,
  count(*) filter (
    where candidate_found
      and coalesce(valid_candidate_count, 0) = 0
      and candidate_preview_complete
  )::bigint as invalid_only_trials,
  count(*) filter (
    where candidate_found and coalesce(valid_candidate_count, 0) > 0
  )::bigint as valid_candidate_trials,
  count(*) filter (
    where candidate_found and not selected
  )::bigint as candidate_found_not_selected_trials,
  count(*) filter (
    where coalesce(valid_candidate_count, 0) > 0 and not selected
  )::bigint as valid_candidate_not_selected_trials,
  count(*) filter (where selected)::bigint as selected_trials,
  count(*) filter (
    where selected and final_field_status = 'present'
  )::bigint as selected_final_present_trials,
  count(*) filter (
    where selected and final_field_status = 'missing'
  )::bigint as selected_final_missing_trials,
  count(*) filter (
    where attempted and candidate_found and not candidate_preview_complete
  )::bigint as incomplete_preview_trials,
  count(*) filter (where final_field_status = 'present')::bigint as final_field_present_trials,
  count(*) filter (where final_field_status = 'missing')::bigint as final_field_missing_trials,
  count(*) filter (where final_field_status = 'not_applicable')::bigint as final_field_not_applicable_trials,
  count(distinct extraction_id) filter (
    where final_field_status = 'missing'
  )::bigint as products_with_final_field_missing,
  count(distinct extraction_id) filter (
    where final_field_status = 'not_applicable'
  )::bigint as products_with_field_not_applicable,
  sum(coalesce(candidate_count, 0))::bigint as reported_candidate_count,
  sum(coalesce(valid_candidate_count, 0))::bigint as reported_valid_candidate_count,
  max(fetched_at) as last_observed_at,
  min(fetched_at) as first_observed_at
from classified_trials
group by domain, platform, field, strategy_id, strategy_kind;

revoke all on private.site_strategy_outcome_diagnostics from public, anon, authenticated;
grant usage on schema private to service_role;
grant select on private.site_strategy_outcome_diagnostics to service_role;

comment on view private.site_strategy_outcome_diagnostics is
  '24-hour read-only strategy outcome diagnostics by domain, platform, field and strategy. Candidate values and URLs are never exposed. Subcategory without a parent category and currency without a price are counted as not applicable, not missing.';