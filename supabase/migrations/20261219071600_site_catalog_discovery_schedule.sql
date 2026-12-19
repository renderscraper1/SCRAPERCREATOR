-- Schedule the catalog discovery worker independently from product extraction.
do $$
declare
  existing_job bigint;
begin
  for existing_job in
    select jobid from cron.job where jobname = 'site-catalog-discovery-worker'
  loop
    perform cron.unschedule(existing_job);
  end loop;

  perform cron.schedule(
    'site-catalog-discovery-worker',
    '* * * * *',
    $schedule$
      select net.http_post(
        url := 'https://dqbutacrhqqdlvcaheuh.supabase.co/functions/v1/site-catalog-discovery',
        headers := jsonb_build_object(
          'Content-Type', 'application/json',
          'x-worker-token', (select decrypted_secret from vault.decrypted_secrets where name = 'universal_product_extractor_worker')
        ),
        body := '{"action":"process","home_batch":1,"page_batch":2}'::jsonb,
        timeout_milliseconds := 120000
      ) as request_id;
    $schedule$
  );
end $$;
