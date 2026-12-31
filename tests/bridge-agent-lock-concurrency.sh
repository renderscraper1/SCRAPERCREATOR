#!/usr/bin/env bash
set -euo pipefail

: "${PGHOST:=127.0.0.1}"
: "${PGPORT:=5432}"
: "${PGUSER:=postgres}"
: "${PGDATABASE:=bridge_review_test}"
: "${PGPASSWORD:=postgres}"
export PGHOST PGPORT PGUSER PGDATABASE PGPASSWORD

A_LOG="$(mktemp)"
B_LOG="$(mktemp)"
B_DONE="$(mktemp)"
rm -f "$B_DONE"
ACTIVITY_SQL="SELECT query FROM pg_stat_activity WHERE datname=current_database() AND application_name='wp02-task-lock-holder' AND query LIKE '%pg_sleep(4)%' AND state='active' LIMIT 1;"

cleanup() {
  rm -f "$A_LOG" "$B_LOG" "$B_DONE"
}
trap cleanup EXIT

# Session A holds the task tuple lock. Session B must wait at the helper's first lock
# (task), not silently acquire/finish the lease lock while the task is held.
PGAPPNAME=wp02-task-lock-holder psql -X -v ON_ERROR_STOP=1 -c "BEGIN; SELECT task_id FROM private.agent_continuity_tasks WHERE project_key='scrapercreator' AND task_id='TASK-LOCK-ORDER' FOR UPDATE; SELECT pg_sleep(4); COMMIT;" >"$A_LOG" 2>&1 &
A_PID=$!

for _ in $(seq 1 100); do
  active="$(psql -X -Atqc "$ACTIVITY_SQL" || true)"
  if [[ -n "$active" ]]; then break; fi
  sleep 0.1
done
if [[ -z "${active:-}" ]]; then
  cat "$A_LOG"
  echo "Session A did not acquire the task lock" >&2
  exit 1
fi

start_ms="$(date +%s%3N)"
(psql -X -v ON_ERROR_STOP=1 -c "BEGIN; SELECT private.agent_assert_task_lease('TASK-LOCK-ORDER',1,'20000000-0000-4000-8000-000000000001'); COMMIT;" >"$B_LOG" 2>&1 && touch "$B_DONE") &
B_PID=$!

# A task-before-lease helper must not finish while A still holds the task row.
sleep 0.7
if [[ -f "$B_DONE" ]]; then
  wait "$B_PID" || true
  cat "$B_LOG"
  echo "WP-02 failed: helper completed while task row remained locked" >&2
  exit 1
fi

wait "$A_PID"
wait "$B_PID"
end_ms="$(date +%s%3N)"
elapsed_ms=$((end_ms-start_ms))

if (( elapsed_ms < 2500 )); then
  cat "$A_LOG" "$B_LOG"
  echo "WP-02 failed: helper did not wait for task lock (elapsed ${elapsed_ms}ms)" >&2
  exit 1
fi

echo "WP-02 task-before-lease concurrency test passed (${elapsed_ms}ms wait)"