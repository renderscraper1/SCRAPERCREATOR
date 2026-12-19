-- Token budget, crash recovery and scheduled queue worker
create table if not exists public.gemini_daily_budget (
  usage_date date primary key default current_date,
  input_tokens_reserved bigint not null default 0,
  output_tokens_reserved bigint not null default 0,
  requests_reserved integer not null default 0,
  updated_at timestamptz not null default now()
);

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

create or replace function public.claim_product_extraction_jobs(p_limit integer default 2)
returns setof public.product_extraction_queue
language plpgsql
security definer
set search_path = public
as $$
begin
  update public.product_extraction_queue
  set status='pending',locked_at=null,updated_at=now(),
      next_attempt_at=now()+interval '1 minute',
      last_error=coalesce(last_error,'worker_lease_expired')
  where status='processing' and locked_at<now()-interval '10 minutes';

  return query
  with picked as (
    select q.id from public.product_extraction_queue q
    where q.status='pending' and q.next_attempt_at<=now() and q.attempts<q.max_attempts
    order by q.created_at for update skip locked
    limit greatest(1,least(coalesce(p_limit,2),5))
  )
  update public.product_extraction_queue q
  set status='processing',attempts=q.attempts+1,locked_at=now(),updated_at=now()
  from picked where q.id=picked.id
  returning q.*;
end;
$$;

alter table public.gemini_daily_budget enable row level security;
revoke all on public.gemini_daily_budget from anon,authenticated;
grant all on public.gemini_daily_budget to service_role;
revoke all on function public.reserve_gemini_daily_budget(integer,integer,integer,integer) from public,anon,authenticated;
grant execute on function public.reserve_gemini_daily_budget(integer,integer,integer,integer) to service_role;

do $$
begin
  if not exists (
    select 1 from vault.decrypted_secrets
    where name='universal_product_extractor_worker'
  ) then
    perform vault.create_secret(
      encode(extensions.gen_random_bytes(32),'hex'),
      'universal_product_extractor_worker',
      'Private bearer token for the Universal Product Extractor scheduled worker'
    );
  end if;
end
$$;

select cron.schedule(
  'universal-product-extractor-worker',
  '* * * * *',
  $job$
  select net.http_post(
    url := 'https://dqbutacrhqqdlvcaheuh.supabase.co/functions/v1/universal-product-extractor',
    headers := jsonb_build_object(
      'Content-Type','application/json',
      'x-worker-token',(select decrypted_secret from vault.decrypted_secrets where name='universal_product_extractor_worker')
    ),
    body := '{"action":"process","batch_size":2}'::jsonb,
    timeout_milliseconds := 120000
  ) as request_id;
  $job$
);
