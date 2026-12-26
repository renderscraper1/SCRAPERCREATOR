insert into public.product_extractions (
  id, domain, platform, fetched_at, evidence,
  ean, name, brand, category, subcategory, price, currency, image_url
) values
(
  '11111111-1111-4111-8111-111111111111',
  'diagnostic-store.test',
  'WooCommerce',
  now(),
  jsonb_build_object(
    '_strategy_trials', jsonb_build_object('mode', 'shadow', 'trials', jsonb_build_array(
      jsonb_build_object('field','name','strategy_id','name:success','strategy_kind','structured_product_data','attempted',true,'candidate_found',true,'selected',true,'candidate_count',1,'valid_candidate_count',1,'candidate_values',jsonb_build_array(jsonb_build_object('valid',true,'selected',true,'value','Fixture name'))),
      jsonb_build_object('field','brand','strategy_id','brand:no_candidate','strategy_kind','metadata','attempted',true,'candidate_found',false,'selected',false,'candidate_count',0,'valid_candidate_count',0,'candidate_values','[]'::jsonb),
      jsonb_build_object('field','ean','strategy_id','ean:invalid_only','strategy_kind','visible_dom','attempted',true,'candidate_found',true,'selected',false,'candidate_count',1,'valid_candidate_count',0,'candidate_values',jsonb_build_array(jsonb_build_object('valid',false,'selected',false,'reason','invalid'))),
      jsonb_build_object('field','category','strategy_id','category:valid_not_selected','strategy_kind','structured_product_data','attempted',true,'candidate_found',true,'selected',false,'candidate_count',1,'valid_candidate_count',1,'candidate_values',jsonb_build_array(jsonb_build_object('valid',true,'selected',false,'value','Cleaning'))),
      jsonb_build_object('field','price','strategy_id','price:selected_but_missing','strategy_kind','structured_product_data','attempted',true,'candidate_found',true,'selected',true,'candidate_count',1,'valid_candidate_count',1,'candidate_values',jsonb_build_array(jsonb_build_object('valid',true,'selected',true,'value',10))),
      jsonb_build_object('field','image_url','strategy_id','image:incomplete_preview','strategy_kind','metadata','attempted',true,'candidate_found',true,'selected',false,'candidate_count',2,'valid_candidate_count',1,'candidate_values',jsonb_build_array(jsonb_build_object('valid',true,'selected',false))),
      jsonb_build_object('field','currency','strategy_id','currency:not_present','strategy_kind','metadata','attempted',true,'candidate_found',false,'selected',false,'candidate_count',0,'valid_candidate_count',0,'candidate_values','[]'::jsonb)
    ))
  ),
  null, 'Fixture name', null, 'Cleaning', null, null, null, null
),
(
  '22222222-2222-4222-8222-222222222222',
  'diagnostic-store.test',
  'WooCommerce',
  now(),
  jsonb_build_object(
    '_strategy_trials', jsonb_build_object('mode', 'shadow', 'trials', jsonb_build_array(
      jsonb_build_object('field','subcategory','strategy_id','subcategory:no_candidate','strategy_kind','visible_dom','attempted',true,'candidate_found',false,'selected',false,'candidate_count',0,'valid_candidate_count',0,'candidate_values','[]'::jsonb)
    ))
  ),
  null, 'Second fixture', null, null, null, null, null, null
),
(
  '33333333-3333-4333-8333-333333333333',
  'diagnostic-store.test',
  'WooCommerce',
  now(),
  jsonb_build_object(
    '_strategy_trials', jsonb_build_object('mode', 'shadow', 'trials', jsonb_build_array(
      jsonb_build_object('field','subcategory','strategy_id','subcategory:no_candidate','strategy_kind','visible_dom','attempted',true,'candidate_found',false,'selected',false,'candidate_count',0,'valid_candidate_count',0,'candidate_values','[]'::jsonb)
    ))
  ),
  null, 'Third fixture', null, 'Cleaning', null, null, null, null
);

do $$
declare
  r record;
begin
  if has_table_privilege('anon', 'private.site_strategy_outcome_diagnostics', 'select') then
    raise exception 'anon must not select strategy outcome diagnostics';
  end if;
  if has_table_privilege('authenticated', 'private.site_strategy_outcome_diagnostics', 'select') then
    raise exception 'authenticated must not select strategy outcome diagnostics';
  end if;
  if not has_table_privilege('service_role', 'private.site_strategy_outcome_diagnostics', 'select') then
    raise exception 'service_role must select strategy outcome diagnostics';
  end if;
  if has_function_privilege('anon', 'private.site_strategy_outcome_diagnostics_data()', 'execute') then
    raise exception 'anon must not execute strategy diagnostics function';
  end if;
  if has_function_privilege('authenticated', 'private.site_strategy_outcome_diagnostics_data()', 'execute') then
    raise exception 'authenticated must not execute strategy diagnostics function';
  end if;
  if not has_function_privilege('service_role', 'private.site_strategy_outcome_diagnostics_data()', 'execute') then
    raise exception 'service_role must execute strategy diagnostics function';
  end if;

  select * into r
  from private.site_strategy_outcome_diagnostics
  where domain = 'diagnostic-store.test'
    and field = 'brand'
    and strategy_id = 'brand:no_candidate';
  if not found or r.no_candidate_trials <> 1 or r.final_field_missing_trials <> 1 then
    raise exception 'no-candidate classification failed: %', row_to_json(r);
  end if;

  select * into r
  from private.site_strategy_outcome_diagnostics
  where domain = 'diagnostic-store.test'
    and field = 'ean'
    and strategy_id = 'ean:invalid_only';
  if not found or r.invalid_only_trials <> 1 or r.candidate_found_not_selected_trials <> 1 then
    raise exception 'invalid-only classification failed: %', row_to_json(r);
  end if;

  select * into r
  from private.site_strategy_outcome_diagnostics
  where domain = 'diagnostic-store.test'
    and field = 'category'
    and strategy_id = 'category:valid_not_selected';
  if not found or r.valid_candidate_not_selected_trials <> 1 or r.final_field_present_trials <> 1 then
    raise exception 'valid-but-not-selected classification failed: %', row_to_json(r);
  end if;

  select * into r
  from private.site_strategy_outcome_diagnostics
  where domain = 'diagnostic-store.test'
    and field = 'price'
    and strategy_id = 'price:selected_but_missing';
  if not found or r.selected_final_missing_trials <> 1 or r.final_field_missing_trials <> 1 then
    raise exception 'selected-but-final-missing classification failed: %', row_to_json(r);
  end if;

  select * into r
  from private.site_strategy_outcome_diagnostics
  where domain = 'diagnostic-store.test'
    and field = 'image_url'
    and strategy_id = 'image:incomplete_preview';
  if not found or r.incomplete_preview_trials <> 1 then
    raise exception 'incomplete-preview classification failed: %', row_to_json(r);
  end if;

  select * into r
  from private.site_strategy_outcome_diagnostics
  where domain = 'diagnostic-store.test'
    and field = 'subcategory'
    and strategy_id = 'subcategory:no_candidate';
  if not found
    or r.final_field_missing_trials <> 2
    or r.final_field_not_applicable_trials <> 1
    or r.products_with_field_not_applicable <> 1 then
    raise exception 'subcategory not-applicable exclusion failed: %', row_to_json(r);
  end if;

  select * into r
  from private.site_strategy_outcome_diagnostics
  where domain = 'diagnostic-store.test'
    and field = 'currency'
    and strategy_id = 'currency:not_present';
  if not found
    or r.final_field_missing_trials <> 0
    or r.final_field_not_applicable_trials <> 1 then
    raise exception 'currency without price must be not-applicable: %', row_to_json(r);
  end if;
end
$$;

set role service_role;
select count(*) as service_role_can_read_rows from private.site_strategy_outcome_diagnostics;
reset role;
