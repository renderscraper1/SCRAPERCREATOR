-- Build an auditable per-domain/per-field strategy profile from real extraction evidence.
-- This is an observational recommendation layer only: it does not change extraction precedence.

create or replace view private.site_field_strategy_stats
with (security_invoker = true)
as
with field_observations as (
  select
    pe.domain,
    field_entry.key as field,
    nullif(field_entry.value->>'method', '') as method,
    case
      when coalesce(field_entry.value->>'confidence', '') ~ '^(0(\\.[0-9]+)?|1(\\.0+)?)$'
      then (field_entry.value->>'confidence')::numeric
      else null
    end as confidence,
    coalesce(pe.ai_used, false) as ai_used,
    coalesce(pe.ean_verified, false) as ean_verified,
    pe.status,
    pe.fetched_at
  from public.product_extractions pe
  cross join lateral jsonb_each(
    case
      when jsonb_typeof(pe.evidence) = 'object' then pe.evidence
      else '{}'::jsonb
    end
  ) as field_entry(key, value)
  where nullif(field_entry.value->>'method', '') is not null
)
select
  domain,
  field,
  method,
  count(*)::bigint as observations,
  count(*) filter (where not ai_used)::bigint as non_ai_observations,
  count(*) filter (where ai_used)::bigint as ai_observations,
  round(avg(confidence), 3) as avg_confidence,
  round(avg(confidence) filter (where not ai_used), 3) as avg_non_ai_confidence,
  count(*) filter (where field = 'ean' and ean_verified)::bigint as verified_ean_observations,
  count(*) filter (where status = 'complete')::bigint as complete_product_observations,
  max(fetched_at) as last_observed_at
from field_observations
group by domain, field, method;

create or replace view private.site_field_strategy_recommendations
with (security_invoker = true)
as
with eligible as (
  select
    stats.*,
    row_number() over (
      partition by domain, field
      order by
        case when field = 'ean' then verified_ean_observations else non_ai_observations end desc,
        avg_non_ai_confidence desc nulls last,
        observations desc,
        last_observed_at desc nulls last
    ) as method_rank
  from private.site_field_strategy_stats stats
  where
    (
      field = 'ean'
      and verified_ean_observations >= 3
      and avg_non_ai_confidence >= 0.75
    )
    or
    (
      field <> 'ean'
      and non_ai_observations >= 3
      and avg_non_ai_confidence >= 0.75
    )
)
select
  domain,
  field,
  method as preferred_method,
  observations,
  non_ai_observations,
  ai_observations,
  avg_confidence,
  avg_non_ai_confidence,
  verified_ean_observations,
  complete_product_observations,
  last_observed_at
from eligible
where method_rank = 1;

revoke all on private.site_field_strategy_stats from public, anon, authenticated;
revoke all on private.site_field_strategy_recommendations from public, anon, authenticated;
grant select on private.site_field_strategy_stats to service_role;
grant select on private.site_field_strategy_recommendations to service_role;

comment on view private.site_field_strategy_stats is
  'Observed field extraction methods by domain, including sample counts and confidence; does not execute strategies.';
comment on view private.site_field_strategy_recommendations is
  'Conservative per-domain field-method recommendations from at least three non-AI observations; informational until explicitly wired into worker precedence.';
