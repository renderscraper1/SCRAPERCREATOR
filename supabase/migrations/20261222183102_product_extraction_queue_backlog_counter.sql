-- Exact, transactionally maintained count of pending + processing extraction jobs.
-- A fixed 10,000 hard ceiling is retained; workers may request a lower limit.
SET lock_timeout = '1500ms';
SET statement_timeout = '15s';

CREATE SCHEMA IF NOT EXISTS private AUTHORIZATION postgres;

CREATE TABLE IF NOT EXISTS private.product_extraction_queue_backlog_state (
  singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton),
  active_count bigint NOT NULL DEFAULT 0 CHECK (active_count >= 0),
  hard_limit integer NOT NULL DEFAULT 10000 CHECK (hard_limit = 10000),
  initialized boolean NOT NULL DEFAULT false,
  initialized_at timestamptz,
  updated_at timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE private.product_extraction_queue_backlog_state ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE private.product_extraction_queue_backlog_state
  FROM PUBLIC, anon, authenticated, service_role;

-- Keep the state row available before installing triggers. During the brief bootstrap
-- phase triggers serialize on this row but leave active_count untouched; the
-- following reconciliation seeds the exact count and flips initialized=true.
INSERT INTO private.product_extraction_queue_backlog_state (
  singleton, active_count, hard_limit, initialized, initialized_at, updated_at
)
VALUES (true, 0, 10000, false, null, clock_timestamp())
ON CONFLICT (singleton) DO NOTHING;

CREATE OR REPLACE FUNCTION private.maintain_product_extraction_queue_backlog_state()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  old_active integer := 0;
  new_active integer := 0;
  delta integer := 0;
BEGIN
  IF TG_OP = 'INSERT' THEN
    new_active := CASE WHEN NEW.status IN ('pending', 'processing') THEN 1 ELSE 0 END;
  ELSIF TG_OP = 'DELETE' THEN
    old_active := CASE WHEN OLD.status IN ('pending', 'processing') THEN 1 ELSE 0 END;
  ELSE
    old_active := CASE WHEN OLD.status IN ('pending', 'processing') THEN 1 ELSE 0 END;
    new_active := CASE WHEN NEW.status IN ('pending', 'processing') THEN 1 ELSE 0 END;
  END IF;

  delta := new_active - old_active;
  IF delta <> 0 THEN
    UPDATE private.product_extraction_queue_backlog_state
    SET active_count = CASE
          WHEN initialized THEN active_count + delta
          ELSE active_count
        END,
        updated_at = pg_catalog.clock_timestamp()
    WHERE singleton
      -- This is the final global guard for every writer, including direct
      -- enqueues that do not use admit_site_product_candidates(). The
      -- singleton UPDATE serializes concurrent status transitions/inserts;
      -- PostgreSQL rechecks this predicate after waiting for the row lock.
      AND (
        NOT initialized
        OR delta <= 0
        OR active_count + delta <= hard_limit
      );

    IF NOT FOUND THEN
      IF EXISTS (
        SELECT 1
        FROM private.product_extraction_queue_backlog_state
        WHERE singleton
      ) THEN
        RAISE EXCEPTION USING
          ERRCODE = 'P0001',
          MESSAGE = 'active product extraction queue hard limit (10000) exceeded';
      END IF;

      RAISE EXCEPTION 'product extraction queue backlog counter is missing';
    END IF;
  END IF;

  RETURN NULL;
END;
$function$;

CREATE OR REPLACE FUNCTION private.reset_product_extraction_queue_backlog_state()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
BEGIN
  UPDATE private.product_extraction_queue_backlog_state
  SET active_count = 0,
      updated_at = pg_catalog.clock_timestamp()
  WHERE singleton;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'product extraction queue backlog counter is not initialized';
  END IF;

  RETURN NULL;
END;
$function$;

REVOKE ALL ON FUNCTION private.maintain_product_extraction_queue_backlog_state()
  FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION private.reset_product_extraction_queue_backlog_state()
  FROM PUBLIC, anon, authenticated, service_role;

DO $triggers$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_catalog.pg_trigger
    WHERE tgrelid = 'public.product_extraction_queue'::regclass
      AND tgname = 'product_extraction_queue_backlog_state_row_trg'
      AND NOT tgisinternal
  ) THEN
    EXECUTE 'CREATE TRIGGER product_extraction_queue_backlog_state_row_trg
      AFTER INSERT OR UPDATE OF status OR DELETE
      ON public.product_extraction_queue
      FOR EACH ROW
      EXECUTE FUNCTION private.maintain_product_extraction_queue_backlog_state()';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_catalog.pg_trigger
    WHERE tgrelid = 'public.product_extraction_queue'::regclass
      AND tgname = 'product_extraction_queue_backlog_state_truncate_trg'
      AND NOT tgisinternal
  ) THEN
    EXECUTE 'CREATE TRIGGER product_extraction_queue_backlog_state_truncate_trg
      AFTER TRUNCATE
      ON public.product_extraction_queue
      FOR EACH STATEMENT
      EXECUTE FUNCTION private.reset_product_extraction_queue_backlog_state()';
  END IF;
END;
$triggers$;

-- Serialize the exact one-time reconciliation against all active-status changes.
-- The row trigger updates (or waits on) this same singleton row. If it commits
-- before this lock, the count sees its queue change; if it starts after the lock,
-- it waits and applies its delta after initialized=true is committed.
DO $initialize$
DECLARE
  exact_active_count bigint;
BEGIN
  PERFORM 1
  FROM private.product_extraction_queue_backlog_state
  WHERE singleton
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'product extraction queue backlog state row is missing';
  END IF;

  SELECT count(*)::bigint
  INTO exact_active_count
  FROM public.product_extraction_queue
  WHERE status IN ('pending', 'processing');

  UPDATE private.product_extraction_queue_backlog_state
  SET active_count = exact_active_count,
      hard_limit = 10000,
      initialized = true,
      initialized_at = pg_catalog.clock_timestamp(),
      updated_at = pg_catalog.clock_timestamp()
  WHERE singleton;
END;
$initialize$;

CREATE OR REPLACE FUNCTION public.admit_site_product_candidates(
  p_limit integer DEFAULT 100,
  p_backlog_limit integer DEFAULT 1000
)
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
  active_backlog bigint := 0;
  hard_limit integer := 10000;
  capacity integer := 0;
  admitted integer := 0;
  lock_attempt integer;
  lock_acquired boolean := false;
BEGIN
  -- Serialize all candidate-admission workers. Other queue writers are
  -- accounted for by the row trigger; no queue-wide COUNT is needed here.
  FOR lock_attempt IN 1..20 LOOP
    IF pg_try_advisory_xact_lock(
      hashtextextended('site_product_candidate_admission', 0)
    ) THEN
      lock_acquired := true;
      EXIT;
    END IF;

    IF lock_attempt < 20 THEN
      PERFORM pg_sleep(0.025);
    END IF;
  END LOOP;

  IF NOT lock_acquired THEN
    RETURN 0;
  END IF;

  SELECT state.active_count, state.hard_limit
  INTO active_backlog, hard_limit
  FROM private.product_extraction_queue_backlog_state AS state
  WHERE state.singleton
    AND state.initialized;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'product extraction queue backlog counter is missing';
  END IF;

  capacity := greatest(0, least(
    coalesce(p_limit, 100),
    greatest(
      0,
      least(coalesce(p_backlog_limit, 1000), hard_limit)::bigint - active_backlog
    )::integer
  ));

  IF capacity <= 0 THEN
    RETURN 0;
  END IF;

  -- First lock and select only the IDs needed for this batch. The partial
  -- (first_seen_at, id) index avoids sorting/scanning the full pending corpus.
  WITH picked_ids AS MATERIALIZED (
    SELECT c.id
    FROM public.site_crawl_candidates c
    WHERE c.candidate_type = 'product'
      AND c.status = 'pending'
    ORDER BY c.first_seen_at, c.id
    FOR UPDATE OF c SKIP LOCKED
    LIMIT capacity
  ),
  -- Resolve page/category context only for the already-limited rows.
  picked AS MATERIALIZED (
    SELECT
      c.id,
      c.url,
      c.domain,
      c.discovered_from,
      p.category_id AS source_category_id
    FROM picked_ids selected
    JOIN public.site_crawl_candidates c
      ON c.id = selected.id
    LEFT JOIN public.site_category_pages p
      ON p.domain = c.domain
     AND p.page_url = c.discovered_from
  ),
  inserted AS (
    INSERT INTO public.product_extraction_queue(
      url,
      discovered_from,
      category_id,
      status,
      attempts,
      max_attempts,
      next_attempt_at,
      locked_at,
      last_error,
      updated_at
    )
    SELECT
      p.url,
      p.discovered_from,
      coalesce(
        p.source_category_id,
        public.resolve_site_product_category_id(p.domain, p.url)
      ),
      'pending',
      0,
      5,
      now(),
      null,
      null,
      now()
    FROM picked p
    ON CONFLICT (url) DO UPDATE
      SET discovered_from = coalesce(
            public.product_extraction_queue.discovered_from,
            excluded.discovered_from
          ),
          category_id = coalesce(
            public.product_extraction_queue.category_id,
            excluded.category_id
          ),
          updated_at = now()
      WHERE public.product_extraction_queue.discovered_from IS NULL
         OR (
           public.product_extraction_queue.category_id IS NULL
           AND excluded.category_id IS NOT NULL
         )
    RETURNING url
  ),
  marked AS (
    UPDATE public.site_crawl_candidates c
    SET status = 'queued',
        last_seen_at = now()
    WHERE c.id IN (SELECT id FROM picked)
      AND (
        c.url IN (SELECT url FROM inserted)
        OR EXISTS (
          SELECT 1
          FROM public.product_extraction_queue q
          WHERE q.url = c.url
        )
      )
    RETURNING c.id
  )
  SELECT count(*)::integer
  INTO admitted
  FROM inserted;

  RETURN admitted;
END;
$function$;

COMMENT ON TABLE private.product_extraction_queue_backlog_state IS
  'Exact transactional count of pending + processing product extraction jobs; hard_limit remains fixed at 10000. initialized=false prevents candidate admission during an incomplete bootstrap.';

COMMENT ON FUNCTION public.admit_site_product_candidates(integer, integer) IS
  'Bounded-wait product-candidate admission. Reads an exact private counter maintained by queue status triggers instead of counting the active queue; preserves the 10,000 hard high-water limit, the caller lower limit, indexed candidate selection, category context and the 500 ms admission lock wait.';

REVOKE ALL ON FUNCTION public.admit_site_product_candidates(integer, integer)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.admit_site_product_candidates(integer, integer)
  TO service_role;

RESET lock_timeout;
RESET statement_timeout;
