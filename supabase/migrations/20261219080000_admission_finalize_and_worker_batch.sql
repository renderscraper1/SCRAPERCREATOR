-- Fix candidate finalization to include URLs returned by the INSERT CTE,
-- then raise each existing extraction worker to five deterministic URLs/run.
create or replace function public.admit_site_product_candidates(
  p_limit integer default 100,
  p_backlog_limit integer default 1000
) returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  active_backlog integer := 0;
  capacity integer := 0;
  admitted integer := 0;
begin
  perform pg_advisory_xact_lock(hashtextextended('site_product_candidate_admission', 0));

  select count(*)::integer into active_backlog
  from public.product_extraction_queue
  where status in ('pending','processing');

  capacity := greatest(0,least(
    coalesce(p_limit,100),
    greatest(0,coalesce(p_backlog_limit,1000)-active_backlog)
  ));
  if capacity <= 0 then return 0; end if;

  with picked as materialized (
    select c.id,c.url,c.domain
    from public.site_crawl_candidates c
    where c.candidate_type='product' and c.status='pending'
    order by c.first_seen_at,c.id
    for update skip locked
    limit capacity
  ),
  inserted as (
    insert into public.product_extraction_queue(
      url,status,attempts,max_attempts,next_attempt_at,locked_at,last_error,updated_at
    )
    select p.url,'pending',0,5,now(),null,null,now()
    from picked p
    on conflict(url) do nothing
    returning url
  ),
  marked as (
    update public.site_crawl_candidates c
    set status='queued',last_seen_at=now()
    where c.id in (select id from picked)
      and (
        c.url in (select url from inserted)
        or exists(select 1 from public.product_extraction_queue q where q.url=c.url)
      )
    returning c.id
  )
  select count(*)::integer into admitted from inserted;

  return admitted;
end;
$$;

do $$
declare old_job bigint;
begin
  for old_job in
    select jobid from cron.job where jobname in (
      'universal-product-extractor-worker',
      'universal-product-extractor-worker-2',
      'universal-product-extractor-worker-3'
    )
  loop
    perform cron.unschedule(old_job);
  end loop;

  perform cron.schedule(
    'universal-product-extractor-worker',
    '* * * * *',
    $worker$
      select net.http_post(
        url := 'https://dqbutacrhqqdlvcaheuh.supabase.co/functions/v1/universal-product-extractor',
        headers := jsonb_build_object(
          'Content-Type','application/json',
          'x-worker-token',(select decrypted_secret from vault.decrypted_secrets where name='universal_product_extractor_worker')
        ),
        body := '{"action":"process","batch_size":5,"enrichment_batch_size":1}'::jsonb,
        timeout_milliseconds := 120000
      ) as request_id;
    $worker$
  );
  perform cron.schedule(
    'universal-product-extractor-worker-2',
    '* * * * *',
    $worker$
      select net.http_post(
        url := 'https://dqbutacrhqqdlvcaheuh.supabase.co/functions/v1/universal-product-extractor',
        headers := jsonb_build_object(
          'Content-Type','application/json',
          'x-worker-token',(select decrypted_secret from vault.decrypted_secrets where name='universal_product_extractor_worker')
        ),
        body := '{"action":"process","batch_size":5,"enrichment_batch_size":0}'::jsonb,
        timeout_milliseconds := 120000
      ) as request_id;
    $worker$
  );
  perform cron.schedule(
    'universal-product-extractor-worker-3',
    '* * * * *',
    $worker$
      select net.http_post(
        url := 'https://dqbutacrhqqdlvcaheuh.supabase.co/functions/v1/universal-product-extractor',
        headers := jsonb_build_object(
          'Content-Type','application/json',
          'x-worker-token',(select decrypted_secret from vault.decrypted_secrets where name='universal_product_extractor_worker')
        ),
        body := '{"action":"process","batch_size":5,"enrichment_batch_size":0}'::jsonb,
        timeout_milliseconds := 120000
      ) as request_id;
    $worker$
  );
end $$;
