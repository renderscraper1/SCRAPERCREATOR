-- Runs only against the disposable PostgreSQL service in GitHub Actions.
DO $test$
DECLARE
  enabled_by_default boolean;
  schema_version_value integer;
  rls_enabled boolean;
  event_id_value uuid;
  first_lease uuid;
  second_lease uuid;
  claimed_count integer;
BEGIN
  SELECT distributed_enabled, schema_version
    INTO enabled_by_default, schema_version_value
  FROM public.scraper_cluster_config
  WHERE singleton;

  IF enabled_by_default IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'distributed mode must be disabled by default';
  END IF;
  IF schema_version_value <> 1 THEN
    RAISE EXCEPTION 'initial worker schema version must be 1';
  END IF;

  SELECT relrowsecurity INTO rls_enabled
  FROM pg_class WHERE oid = 'public.scraper_cluster_shards'::regclass;
  IF rls_enabled IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'shard registry must have RLS enabled';
  END IF;
  IF has_table_privilege('anon','public.scraper_cluster_shards','SELECT')
     OR has_table_privilege('authenticated','public.scraper_cluster_shards','SELECT')
     OR has_table_privilege('anon','public.scraper_cluster_outbox','INSERT')
     OR has_table_privilege('authenticated','public.scraper_cluster_inbox','INSERT') THEN
    RAISE EXCEPTION 'client roles must not have access to cluster control tables';
  END IF;
  IF NOT has_table_privilege('service_role','public.scraper_cluster_shards','SELECT')
     OR NOT has_function_privilege('service_role',
       'public.claim_scraper_cluster_outbox(text,integer,integer)','EXECUTE') THEN
    RAISE EXCEPTION 'service_role must have only the backend privileges needed by the coordinator';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_indexes
    WHERE schemaname='public'
      AND tablename='scraper_cluster_inbox'
      AND indexname='scraper_cluster_inbox_source_shard_idx'
  ) THEN
    RAISE EXCEPTION 'inbox source_shard_id foreign key must have a covering index';
  END IF;
END;
$test$;

INSERT INTO public.scraper_cluster_shards(
  shard_id, project_ref, project_url, region, status, schema_version,
  worker_version, capacity_weight, token_hash
) VALUES
  ('worker_a','aaaaaaaaaaaaaaaaaaaa','https://aaaaaaaaaaaaaaaaaaaa.supabase.co','us-east-1','healthy',1,'test',1,repeat('a',64)),
  ('worker_b','bbbbbbbbbbbbbbbbbbbb','https://bbbbbbbbbbbbbbbbbbbb.supabase.co','us-west-1','healthy',1,'test',1,repeat('b',64)),
  ('worker_c','cccccccccccccccccccc','https://cccccccccccccccccccc.supabase.co','sa-east-1','provisioning',1,'test',1,repeat('c',64));

DO $lease_constraint$
BEGIN
  BEGIN
    INSERT INTO public.scraper_cluster_outbox(
      idempotency_key,target_shard_id,event_type,domain,status,lease_until
    ) VALUES (
      'invalid-pending-lease','worker_a','worker.metrics','fixture-shop.example','pending',now()
    );
    RAISE EXCEPTION 'a non-leased event must not retain a lease timestamp';
  EXCEPTION WHEN check_violation THEN
    NULL;
  END;
END;
$lease_constraint$;

INSERT INTO public.scraper_cluster_domain_routes(domain, shard_id)
VALUES ('fixture-shop.example','worker_a');

-- A repeated idempotency key cannot create a second delivery.
INSERT INTO public.scraper_cluster_outbox(idempotency_key,target_shard_id,event_type,domain,payload)
VALUES ('fixture:product:1','worker_a','product.extract','fixture-shop.example','{"url":"https://fixture-shop.example/p/1"}')
ON CONFLICT (idempotency_key) DO NOTHING;
INSERT INTO public.scraper_cluster_outbox(idempotency_key,target_shard_id,event_type,domain,payload)
VALUES ('fixture:product:1','worker_a','product.extraction.completed','fixture-shop.example','{"url":"https://fixture-shop.example/p/1"}')
ON CONFLICT (idempotency_key) DO NOTHING;

DO $test$
DECLARE
  event_id_value uuid;
  first_lease uuid;
  second_lease uuid;
  claimed_count integer;
  attempts_value integer;
  status_value text;
BEGIN
  SELECT event_id INTO event_id_value
  FROM public.scraper_cluster_outbox
  WHERE idempotency_key='fixture:product:1';
  IF (SELECT count(*) FROM public.scraper_cluster_outbox WHERE idempotency_key='fixture:product:1') <> 1 THEN
    RAISE EXCEPTION 'idempotency key created duplicate outbox events';
  END IF;

  SELECT count(*) INTO claimed_count
  FROM public.claim_scraper_cluster_outbox('worker_b',10,90);
  IF claimed_count <> 0 THEN RAISE EXCEPTION 'a shard claimed an event assigned to another shard'; END IF;

  SELECT lease_token INTO first_lease
  FROM public.claim_scraper_cluster_outbox('worker_a',10,90)
  WHERE event_id=event_id_value;
  IF first_lease IS NULL THEN RAISE EXCEPTION 'target shard failed to claim its outbox event'; END IF;

  SELECT count(*) INTO claimed_count
  FROM public.claim_scraper_cluster_outbox('worker_a',10,90);
  IF claimed_count <> 0 THEN RAISE EXCEPTION 'a live lease was claimed twice'; END IF;

  UPDATE public.scraper_cluster_outbox
  SET lease_until=now()-interval '1 second'
  WHERE event_id=event_id_value;

  SELECT lease_token INTO second_lease
  FROM public.claim_scraper_cluster_outbox('worker_a',10,90)
  WHERE event_id=event_id_value;
  IF second_lease IS NULL OR second_lease=first_lease THEN
    RAISE EXCEPTION 'expired lease was not reclaimed with a new fencing token';
  END IF;

  UPDATE public.scraper_cluster_outbox
  SET status='delivered', lease_token=NULL, lease_until=NULL, delivered_at=now()
  WHERE event_id=event_id_value AND lease_token=second_lease;
  SELECT status,attempt_count INTO status_value,attempts_value
  FROM public.scraper_cluster_outbox WHERE event_id=event_id_value;
  IF status_value <> 'delivered' OR attempts_value <> 2 THEN
    RAISE EXCEPTION 'outbox ack or attempt accounting failed: status %, attempts %', status_value, attempts_value;
  END IF;
END;
$test$;

-- Inbox event_id is the idempotency boundary for events sent back by a shard.
-- Supply the same mandatory digest/idempotency metadata that the durable inbox requires.
INSERT INTO public.scraper_cluster_inbox(
  event_id,source_shard_id,event_type,domain,payload,idempotency_key,payload_sha256
)
VALUES (
  'd5f5a160-71dc-4ed2-9f9e-44d4f8bce101','worker_a','product.extraction.completed',
  'fixture-shop.example','{"status":"complete"}',
  'product-extraction:d5f5a160-71dc-4ed2-9f9e-44d4f8bce101',
  encode(extensions.digest(convert_to('{"status":"complete"}','UTF8'),'sha256'),'hex')
)
ON CONFLICT (event_id) DO NOTHING;
INSERT INTO public.scraper_cluster_inbox(
  event_id,source_shard_id,event_type,domain,payload,idempotency_key,payload_sha256
)
VALUES (
  'd5f5a160-71dc-4ed2-9f9e-44d4f8bce101','worker_a','product.extraction.completed',
  'fixture-shop.example','{"status":"partial"}',
  'product-extraction:d5f5a160-71dc-4ed2-9f9e-44d4f8bce101',
  encode(extensions.digest(convert_to('{"status":"partial"}','UTF8'),'sha256'),'hex')
)
ON CONFLICT (event_id) DO NOTHING;

DO $test$
BEGIN
  IF (SELECT count(*) FROM public.scraper_cluster_inbox
      WHERE event_id='d5f5a160-71dc-4ed2-9f9e-44d4f8bce101') <> 1 THEN
    RAISE EXCEPTION 'inbox event_id did not enforce idempotency';
  END IF;
  IF (SELECT payload->>'status' FROM public.scraper_cluster_inbox
      WHERE event_id='d5f5a160-71dc-4ed2-9f9e-44d4f8bce101') <> 'complete' THEN
    RAISE EXCEPTION 'duplicate event overwrote the first accepted payload';
  END IF;
END;
$test$;

SELECT 'distributed shard registry, RLS, domain ownership, idempotent outbox/inbox and fenced lease tests passed' AS result;
