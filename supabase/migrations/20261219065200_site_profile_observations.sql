
create or replace function public.record_site_profile_observation(
  p_domain text,
  p_platform text,
  p_evidence jsonb
) returns boolean
language plpgsql
security definer
set search_path = public
as $$
declare
  evidence_locations jsonb;
  has_verified_ean boolean;
begin
  if p_domain is null or p_domain = '' then return false; end if;
  select coalesce(jsonb_agg(distinct value->>'method'), '[]'::jsonb)
    into evidence_locations
  from jsonb_each(coalesce(p_evidence, '{}'::jsonb))
  where value ? 'method';

  has_verified_ean := coalesce(p_evidence ? 'ean', false);

  insert into public.site_profiles(
    domain, platform, verified_urls, ean_locations, hints, updated_at
  ) values (
    lower(p_domain),
    coalesce(nullif(p_platform, ''), 'A medida / Otro'),
    case when has_verified_ean then 1 else 0 end,
    evidence_locations,
    jsonb_build_object(
      'last_fields_observed', coalesce(p_evidence, '{}'::jsonb),
      'last_observed_at', now()
    ),
    now()
  )
  on conflict(domain) do update set
    platform = case
      when excluded.platform <> 'A medida / Otro' then excluded.platform
      else site_profiles.platform
    end,
    verified_urls = site_profiles.verified_urls + excluded.verified_urls,
    ean_locations = (
      select coalesce(jsonb_agg(to_jsonb(v) order by v), '[]'::jsonb)
      from (
        select distinct value as v
        from jsonb_array_elements_text(site_profiles.ean_locations || excluded.ean_locations)
      ) locations
    ),
    hints = site_profiles.hints || excluded.hints,
    updated_at = now();

  return true;
end;
$$;

revoke all on function public.record_site_profile_observation(text,text,jsonb) from public, anon, authenticated;
grant execute on function public.record_site_profile_observation(text,text,jsonb) to service_role;
