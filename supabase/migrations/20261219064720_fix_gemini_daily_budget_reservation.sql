-- Idempotent correction matching the migration already applied to Supabase.

create or replace function public.reserve_gemini_daily_budget(
  p_input_tokens integer,
  p_output_tokens integer,
  p_daily_input_budget integer,
  p_daily_output_budget integer
) returns boolean
language plpgsql
security definer
set search_path = public
as $$
declare rows_updated integer;
begin
  if p_input_tokens <= 0 or p_output_tokens <= 0 or
     p_daily_input_budget <= 0 or p_daily_output_budget <= 0 then
    return false;
  end if;
  insert into public.gemini_daily_budget(
    usage_date,input_tokens_reserved,output_tokens_reserved,requests_reserved
  ) values (current_date,p_input_tokens,p_output_tokens,1)
  on conflict (usage_date) do update set
    input_tokens_reserved=gemini_daily_budget.input_tokens_reserved+excluded.input_tokens_reserved,
    output_tokens_reserved=gemini_daily_budget.output_tokens_reserved+excluded.output_tokens_reserved,
    requests_reserved=gemini_daily_budget.requests_reserved+1,
    updated_at=now()
  where gemini_daily_budget.input_tokens_reserved+excluded.input_tokens_reserved<=p_daily_input_budget
    and gemini_daily_budget.output_tokens_reserved+excluded.output_tokens_reserved<=p_daily_output_budget;
  get diagnostics rows_updated=row_count;
  return rows_updated>0;
end;
$$;
