#!/usr/bin/env bash
set -euo pipefail

: "${PGHOST:=127.0.0.1}"
: "${PGPORT:=5432}"
: "${PGUSER:=postgres}"
: "${PGDATABASE:=bridge_review_test}"
: "${PGPASSWORD:=postgres}"
export PGHOST PGPORT PGUSER PGDATABASE PGPASSWORD

TMP_DIR="$(mktemp -d)"
A_LOG="$TMP_DIR/reviewer.log"
B_LOG="$TMP_DIR/reviewer-principal.log"
C_LOG="$TMP_DIR/reviewer-connection.log"
D_LOG="$TMP_DIR/submitter-principal.log"
E_LOG="$TMP_DIR/submitter-connection.log"
F_LOG="$TMP_DIR/report-event.log"
B_DONE="$TMP_DIR/reviewer-principal.done"
C_DONE="$TMP_DIR/reviewer-connection.done"
D_DONE="$TMP_DIR/submitter-principal.done"
E_DONE="$TMP_DIR/submitter-connection.done"
F_DONE="$TMP_DIR/report-event.done"
cleanup() { rm -rf "$TMP_DIR"; }
trap cleanup EXIT

ACTOR='{"principal_id":"10000000-0000-4000-8000-000000000002","connection_id":"20000000-0000-4000-8000-000000000002","agent_key":"rey","role_key":"coordinator","transport_kind":"test"}'
TASK='TASK-EVIDENCE-LOCK'
BATCH='30000000-0000-4000-8000-000000000005'
REPORT_EVENT_ID="$(psql -X -Atqc "SELECT event_id::text FROM private.agent_report_batch_parts WHERE batch_id='${BATCH}' AND part_number=1;")"
if [[ -z "$REPORT_EVENT_ID" ]]; then
  echo "Could not resolve the synthetic report event ID before the lock test" >&2
  exit 1
fi

# Session A reviews the exact report and keeps the transaction open for four seconds.
PGAPPNAME=wp01-review-lock-holder psql -X -v ON_ERROR_STOP=1 -c "BEGIN; SET LOCAL test.actor='${ACTOR}'; SELECT public.agent_review_submitted_task('${TASK}','${BATCH}','accept',NULL,'50000000-0000-4000-8000-000000000051'); SELECT pg_sleep(4); COMMIT;" >"$A_LOG" 2>&1 &
A_PID=$!

# Wait until Session A has completed the review function and entered its hold.
ACTIVE_SQL="SELECT query FROM pg_stat_activity WHERE datname=current_database() AND application_name='wp01-review-lock-holder' AND query LIKE '%pg_sleep(4)%' AND state='active' LIMIT 1;"
for _ in $(seq 1 120); do
  active="$(psql -X -Atqc "$ACTIVE_SQL" || true)"
  if [[ -n "$active" ]]; then break; fi
  sleep 0.1
done
if [[ -z "${active:-}" ]]; then
  wait "$A_PID" || true
  cat "$A_LOG"
  echo "WP-01 could not observe the reviewer transaction holding evidence locks" >&2
  exit 1
fi

# Five independent service_role sessions try to mutate each protected attribution/evidence row.
(psql -X -v ON_ERROR_STOP=1 -c "SET ROLE service_role; UPDATE private.agent_principals SET display_name=display_name || ' [after-review]' WHERE principal_id='10000000-0000-4000-8000-000000000002'; RESET ROLE;" >"$B_LOG" 2>&1 && touch "$B_DONE") & B_PID=$!
(psql -X -v ON_ERROR_STOP=1 -c "SET ROLE service_role; UPDATE private.agent_connections SET last_seen_at=clock_timestamp() WHERE connection_id='20000000-0000-4000-8000-000000000002'; RESET ROLE;" >"$C_LOG" 2>&1 && touch "$C_DONE") & C_PID=$!
(psql -X -v ON_ERROR_STOP=1 -c "SET ROLE service_role; UPDATE private.agent_principals SET display_name=display_name || ' [after-review]' WHERE principal_id='10000000-0000-4000-8000-000000000001'; RESET ROLE;" >"$D_LOG" 2>&1 && touch "$D_DONE") & D_PID=$!
(psql -X -v ON_ERROR_STOP=1 -c "SET ROLE service_role; UPDATE private.agent_connections SET last_seen_at=clock_timestamp() WHERE connection_id='20000000-0000-4000-8000-000000000001'; RESET ROLE;" >"$E_LOG" 2>&1 && touch "$E_DONE") & E_PID=$!
(psql -X -v ON_ERROR_STOP=1 -c "SET ROLE service_role; UPDATE private.agent_continuity_events SET details=jsonb_set(details,'{report}',to_jsonb('{\"report\":\"tampered-post-commit\"}'::text)), summary=summary || ' [after-review]' WHERE event_id='${REPORT_EVENT_ID}'::uuid; RESET ROLE;" >"$F_LOG" 2>&1 && touch "$F_DONE") & F_PID=$!

sleep 0.7
for done_file in "$B_DONE" "$C_DONE" "$D_DONE" "$E_DONE" "$F_DONE"; do
  if [[ -f "$done_file" ]]; then
    cat "$A_LOG" "$B_LOG" "$C_LOG" "$D_LOG" "$E_LOG" "$F_LOG"
    echo "WP-01 failed: a service_role mutation escaped a review row lock" >&2
    exit 1
  fi
done

wait "$A_PID"
wait "$B_PID"
wait "$C_PID"
wait "$D_PID"
wait "$E_PID"
wait "$F_PID"

# The mutations are expected to succeed after commit: this is the known post-commit P1.
principal_updates="$(psql -X -Atqc "SELECT count(*) FROM private.agent_principals WHERE display_name LIKE '%[after-review]%';")"
connection_updates="$(psql -X -Atqc "SELECT count(*) FROM private.agent_connections WHERE last_seen_at IS NOT NULL;")"
event_updates="$(psql -X -Atqc "SELECT count(*) FROM private.agent_continuity_events e JOIN private.agent_report_batch_parts p ON p.event_id=e.event_id WHERE p.batch_id='${BATCH}' AND e.summary LIKE '%[after-review]%' AND e.details->>'report' LIKE '%tampered-post-commit%';")"
if [[ "$principal_updates" != "2" || "$connection_updates" != "2" || "$event_updates" != "1" ]]; then
  cat "$B_LOG" "$C_LOG" "$D_LOG" "$E_LOG" "$F_LOG"
  echo "Expected post-commit mutation of two principals, two connections and one report event; got $principal_updates/$connection_updates/$event_updates" >&2
  exit 1
fi

echo "WP-01 reviewer/submitter identity, connection and report-event FOR SHARE locks passed; service_role post-commit report-payload tampering P1 reproduced as expected"