-- Three deterministic extraction workers share the queue via SKIP LOCKED.
-- Only worker 1 runs one enrichment job, preserving the separate Gemini budget.
do $$
declare existing_job bigint;
begin
  for existing_job in
    select jobid from cron.job
    where jobname in (
      'universal-product-extractor-worker',
      'universal-product-extractor-worker-2',
      'universal-product-extractor-worker-3'
    )
  loop
    perform cron.unschedule(existing_job);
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
        body := '{"action":"process","batch_size":3,"enrichment_batch_size":1}'::jsonb,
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
        body := '{"action":"process","batch_size":3,"enrichment_batch_size":0}'::jsonb,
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
        body := '{"action":"process","batch_size":3,"enrichment_batch_size":0}'::jsonb,
        timeout_milliseconds := 120000
      ) as request_id;
    $worker$
  );
end $$;
