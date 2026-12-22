-- Exact bootstrap, status-transition and maintenance tests for the active backlog counter.

DO $test$
DECLARE
  current_count bigint;
BEGIN
  SELECT active_count INTO current_count
  FROM private.product_extraction_queue_backlog_state
  WHERE singleton;

  IF current_count <> 2 THEN
    RAISE EXCEPTION 'bootstrap must count only pending + processing rows; expected 2, got %', current_count;
  END IF;

  IF (SELECT hard_limit FROM private.product_extraction_queue_backlog_state WHERE singleton) <> 10000 THEN
    RAISE EXCEPTION 'backlog hard limit must remain exactly 10000';
  END IF;

  IF has_table_privilege('anon',
      'private.product_extraction_queue_backlog_state','SELECT')
     OR has_table_privilege('authenticated',
      'private.product_extraction_queue_backlog_state','SELECT')
     OR has_table_privilege('service_role',
      'private.product_extraction_queue_backlog_state','SELECT') THEN
    RAISE EXCEPTION 'backlog counter must not be directly readable by API roles';
  END IF;
END;
$test$;

-- pending <-> processing does not change active count.
UPDATE public.product_extraction_queue
SET status = 'processing'
WHERE url = 'https://bootstrap-pending.example/product/1';

UPDATE public.product_extraction_queue
SET status = 'pending'
WHERE url = 'https://bootstrap-processing.example/product/1';

DO $test$
BEGIN
  IF (SELECT active_count FROM private.product_extraction_queue_backlog_state WHERE singleton) <> 2 THEN
    RAISE EXCEPTION 'pending/processing transitions must not change the active count';
  END IF;
END;
$test$;

-- Moving an active row to a terminal state decrements exactly once.
UPDATE public.product_extraction_queue
SET status = 'completed'
WHERE url = 'https://bootstrap-pending.example/product/1';

UPDATE public.product_extraction_queue
SET status = 'failed'
WHERE url = 'https://bootstrap-processing.example/product/1';

DO $test$
BEGIN
  IF (SELECT active_count FROM private.product_extraction_queue_backlog_state WHERE singleton) <> 0 THEN
    RAISE EXCEPTION 'terminal transitions must decrement active count to zero';
  END IF;
END;
$test$;

-- Direct enqueue and requeue paths are accounted for, not just the admission RPC.
INSERT INTO public.product_extraction_queue(url,status)
VALUES
  ('https://counter-test.example/pending','pending'),
  ('https://counter-test.example/processing','processing'),
  ('https://counter-test.example/failed','failed');

UPDATE public.product_extraction_queue
SET status = 'pending'
WHERE url = 'https://counter-test.example/failed';

DO $test$
BEGIN
  IF (SELECT active_count FROM private.product_extraction_queue_backlog_state WHERE singleton) <> 3 THEN
    RAISE EXCEPTION 'inserts and terminal-to-active requeues must increment active count';
  END IF;
END;
$test$;

DELETE FROM public.product_extraction_queue
WHERE url IN (
  'https://counter-test.example/pending',
  'https://counter-test.example/processing'
);

DO $test$
BEGIN
  IF (SELECT active_count FROM private.product_extraction_queue_backlog_state WHERE singleton) <> 1 THEN
    RAISE EXCEPTION 'deleting active rows must decrement active count';
  END IF;
END;
$test$;

-- TRUNCATE is used by maintenance/test harnesses and must not leave stale state.
TRUNCATE public.product_extraction_queue;

DO $test$
BEGIN
  IF (SELECT active_count FROM private.product_extraction_queue_backlog_state WHERE singleton) <> 0 THEN
    RAISE EXCEPTION 'TRUNCATE must reset the active count to zero';
  END IF;
END;
$test$;

SELECT 'exact backlog bootstrap, row transitions, direct queue writes, TRUNCATE and private ACL tests passed' AS result;
