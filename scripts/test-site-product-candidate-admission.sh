#!/usr/bin/env bash
set -euo pipefail

: "${DATABASE_URL:?DATABASE_URL must point to an isolated PostgreSQL test database}"

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MIGRATION_FILE="$(find "$ROOT_DIR/supabase/migrations" -maxdepth 1 -type f -name '*_site_product_candidate_admission_performance.sql' -print -quit)"
COUNTER_MIGRATION_FILE="$(find "$ROOT_DIR/supabase/migrations" -maxdepth 1 -type f -name '*_product_extraction_queue_backlog_counter.sql' -print -quit)"
FASTPATH_MIGRATION_FILE="$(find "$ROOT_DIR/supabase/migrations" -maxdepth 1 -type f -name '*_site_product_candidate_admission_source_category_fast_path.sql' -print -quit)"

if [[ -z "$MIGRATION_FILE" ]]; then
  echo "FAIL: Supabase CLI-generated candidate-admission migration was not found" >&2
  exit 1
fi
if [[ -z "$COUNTER_MIGRATION_FILE" ]]; then
  echo "FAIL: Supabase CLI-generated extraction backlog-counter migration was not found" >&2
  exit 1
fi
if [[ -z "$FASTPATH_MIGRATION_FILE" ]]; then
  echo "FAIL: source-page-only candidate admission fast-path migration was not found" >&2
  exit 1
fi

psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$ROOT_DIR/tests/database/site-product-candidate-admission-schema.sql"
psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$MIGRATION_FILE"

# Seed pre-existing rows before installing the counter to verify exact bootstrap.
psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 <<'SQL'
INSERT INTO public.product_extraction_queue(url,status)
VALUES
  ('https://bootstrap-pending.example/product/1','pending'),
  ('https://bootstrap-processing.example/product/1','processing'),
  ('https://bootstrap-completed.example/product/1','completed'),
  ('https://bootstrap-failed.example/product/1','failed');
SQL

psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$COUNTER_MIGRATION_FILE"
psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$ROOT_DIR/tests/database/product-extraction-queue-backlog-counter.sql"
psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$FASTPATH_MIGRATION_FILE"
psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -f "$ROOT_DIR/tests/database/site-product-candidate-admission.sql"

# Prove that all three scheduled workers can serialize admission at the
# production-shaped 170k-candidate / 48k-page scale and each get its own batch.
psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -q <<'SQL'
TRUNCATE public.product_extraction_queue;
UPDATE public.site_crawl_candidates
SET status='pending'
WHERE candidate_type='product' AND status='queued';
SQL

WORKER_OUTPUTS=()
WORKER_PIDS=()
for worker in 1 2 3; do
  output="$(mktemp)"
  WORKER_OUTPUTS+=("$output")
  psql "$DATABASE_URL" -X -qAt -v ON_ERROR_STOP=1 \
    -c "SET statement_timeout='3s'; SELECT public.admit_site_product_candidates(5,10000)" \
    >"$output" &
  WORKER_PIDS+=("$!")
done

for pid in "${WORKER_PIDS[@]}"; do
  wait "$pid"
done

TOTAL_ADMITTED="$(awk '{ total += $1 } END { print total+0 }' "${WORKER_OUTPUTS[@]}")"
if [[ "$TOTAL_ADMITTED" != "15" ]]; then
  echo "FAIL: three concurrent workers should each admit five candidates; total was $TOTAL_ADMITTED" >&2
  for output in "${WORKER_OUTPUTS[@]}"; do cat "$output" >&2; done
  exit 1
fi

QUEUE_ROWS="$(psql "$DATABASE_URL" -X -qAt -v ON_ERROR_STOP=1 \
  -c "SELECT count(*) FROM public.product_extraction_queue WHERE status='pending'")"
QUEUE_DOMAINS="$(psql "$DATABASE_URL" -X -qAt -v ON_ERROR_STOP=1 \
  -c "SELECT count(DISTINCT split_part(split_part(url,'://',2),'/',1)) FROM public.product_extraction_queue WHERE status='pending'")"
if [[ "$QUEUE_ROWS" != "15" || "$QUEUE_DOMAINS" != "15" ]]; then
  echo "FAIL: expected 15 distinct admitted URLs/domains; got $QUEUE_ROWS rows / $QUEUE_DOMAINS domains" >&2
  exit 1
fi

for output in "${WORKER_OUTPUTS[@]}"; do rm -f "$output"; done

# Race three workers immediately below the fixed 10,000 active-job ceiling.
# Exactly two slots exist, so the aggregate admissions must be two, not 15.
psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -q <<'SQL'
TRUNCATE public.product_extraction_queue;
INSERT INTO public.product_extraction_queue(url,status,attempts,max_attempts)
SELECT 'https://backlog-' || n || '.example/product/1','pending',0,5
FROM generate_series(1,9998) AS n;
DO $test$
BEGIN
  IF (SELECT active_count FROM private.product_extraction_queue_backlog_state WHERE singleton) <> 9998 THEN
    RAISE EXCEPTION 'counter should be 9998 before concurrent high-water test';
  END IF;
END;
$test$;
SQL

WORKER_OUTPUTS=()
WORKER_PIDS=()
for worker in 1 2 3; do
  output="$(mktemp)"
  WORKER_OUTPUTS+=("$output")
  psql "$DATABASE_URL" -X -qAt -v ON_ERROR_STOP=1 \
    -c "SET statement_timeout='5s'; SELECT public.admit_site_product_candidates(5,10000)" \
    >"$output" &
  WORKER_PIDS+=("$!")
done
for pid in "${WORKER_PIDS[@]}"; do
  wait "$pid"
done

TOTAL_ADMITTED="$(awk '{ total += $1 } END { print total+0 }' "${WORKER_OUTPUTS[@]}")"
if [[ "$TOTAL_ADMITTED" != "2" ]]; then
  echo "FAIL: three concurrent workers with two slots must admit exactly two jobs; total was $TOTAL_ADMITTED" >&2
  for output in "${WORKER_OUTPUTS[@]}"; do cat "$output" >&2; done
  exit 1
fi

FINAL_ACTIVE="$(psql "$DATABASE_URL" -X -qAt -v ON_ERROR_STOP=1 \
  -c "SELECT count(*) FROM public.product_extraction_queue WHERE status IN ('pending','processing')")"
FINAL_COUNTER="$(psql "$DATABASE_URL" -X -qAt -v ON_ERROR_STOP=1 \
  -c "SELECT active_count FROM private.product_extraction_queue_backlog_state WHERE singleton")"
if [[ "$FINAL_ACTIVE" != "10000" || "$FINAL_COUNTER" != "10000" ]]; then
  echo "FAIL: hard high-water should stop at exactly 10000; rows=$FINAL_ACTIVE counter=$FINAL_COUNTER" >&2
  exit 1
fi
for output in "${WORKER_OUTPUTS[@]}"; do rm -f "$output"; done

# A direct enqueue which bypasses the admission RPC must still be rejected
# when the exact global active backlog is already at 10,000.
psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -q <<'SQL'
DO $test$
DECLARE
  rejected boolean := false;
  error_message text;
BEGIN
  BEGIN
    INSERT INTO public.product_extraction_queue(url,status,attempts,max_attempts)
    VALUES ('https://overflow-bypass.example/product/1','pending',0,5);
  EXCEPTION WHEN SQLSTATE 'P0001' THEN
    GET STACKED DIAGNOSTICS error_message = MESSAGE_TEXT;
    IF error_message <> 'active product extraction queue hard limit (10000) exceeded' THEN
      RAISE;
    END IF;
    rejected := true;
  END;

  IF NOT rejected THEN
    RAISE EXCEPTION 'direct queue insert bypassed the global 10,000 hard limit';
  END IF;

  IF (SELECT active_count FROM private.product_extraction_queue_backlog_state WHERE singleton) <> 10000 THEN
    RAISE EXCEPTION 'rejected direct insert must leave counter exactly at 10000';
  END IF;
  IF EXISTS (SELECT 1 FROM public.product_extraction_queue WHERE url='https://overflow-bypass.example/product/1') THEN
    RAISE EXCEPTION 'rejected direct insert must not leave an extraction queue row';
  END IF;

  -- Moving a terminal row back into the active set is also a +1 transition
  -- and must use the same hard-cap guard.
  INSERT INTO public.product_extraction_queue(url,status,attempts,max_attempts)
  VALUES ('https://overflow-requeue.example/product/1','failed',5,5);

  rejected := false;
  BEGIN
    UPDATE public.product_extraction_queue
    SET status='pending'
    WHERE url='https://overflow-requeue.example/product/1';
  EXCEPTION WHEN SQLSTATE 'P0001' THEN
    GET STACKED DIAGNOSTICS error_message = MESSAGE_TEXT;
    IF error_message <> 'active product extraction queue hard limit (10000) exceeded' THEN
      RAISE;
    END IF;
    rejected := true;
  END;

  IF NOT rejected THEN
    RAISE EXCEPTION 'terminal-to-active status update bypassed the global hard limit';
  END IF;
  IF (SELECT status FROM public.product_extraction_queue WHERE url='https://overflow-requeue.example/product/1') <> 'failed' THEN
    RAISE EXCEPTION 'rejected terminal-to-active update must leave row failed';
  END IF;
  IF (SELECT active_count FROM private.product_extraction_queue_backlog_state WHERE singleton) <> 10000 THEN
    RAISE EXCEPTION 'rejected requeue must leave counter exactly at 10000';
  END IF;
END;
$test$;
SQL

# Hold the global admission lock for three seconds. A contending worker must
# give up after its 500 ms bounded wait, not block until statement timeout.
LOCKER_LOG="$(mktemp)"
LOCK_READY="$(mktemp)"
CLAIM_OUTPUT="$(mktemp)"
rm -f "$LOCK_READY"

cleanup() {
  rm -f "$LOCKER_LOG" "$LOCK_READY" "$CLAIM_OUTPUT"
}
trap cleanup EXIT

psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -q >"$LOCKER_LOG" 2>&1 <<SQL &
BEGIN;
SELECT pg_advisory_xact_lock(hashtextextended('site_product_candidate_admission', 0));
\! touch "$LOCK_READY"
SELECT pg_sleep(3);
COMMIT;
SQL
LOCKER_PID=$!

for attempt in $(seq 1 50); do
  [[ -f "$LOCK_READY" ]] && break
  sleep 0.1
done

if [[ ! -f "$LOCK_READY" ]]; then
  echo "FAIL: concurrent lock holder did not acquire the admission lock" >&2
  cat "$LOCKER_LOG" >&2
  exit 1
fi

psql "$DATABASE_URL" -X -qAt -v ON_ERROR_STOP=1 \
  -c "SET statement_timeout='1500ms'; DO \$test\$ DECLARE started_at timestamptz; elapsed_ms numeric; admitted integer; BEGIN started_at := clock_timestamp(); admitted := public.admit_site_product_candidates(5,10000); elapsed_ms := extract(epoch FROM (clock_timestamp()-started_at))*1000; IF admitted <> 0 THEN RAISE EXCEPTION 'a worker contending for the admission lock must return 0, got %', admitted; END IF; IF elapsed_ms > 750 THEN RAISE EXCEPTION 'server-side bounded admission-lock wait took % ms; expected <= 750 ms', elapsed_ms; END IF; RAISE NOTICE 'server-side bounded admission-lock wait completed in % ms', elapsed_ms; END; \$test\$;" \
  >"$CLAIM_OUTPUT" 2>&1

wait "$LOCKER_PID"

echo "three-worker candidate admission and bounded lock wait tests passed"
