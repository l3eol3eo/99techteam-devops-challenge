#!/usr/bin/env bash
set -u

BASE_URL="${BASE_URL:-http://localhost:8080}"
API_URL="$BASE_URL/api/users"
ONLY="${*:-}"

if docker compose version >/dev/null 2>&1; then DC="docker compose"; else DC="docker-compose"; fi
cd "$(dirname "$0")/.." || exit 2

pass=0
fail=0

dc() { $DC "$@" 2>/dev/null; }
cid() { dc ps -aq "$1" | head -n 1; }
code() { curl -s -o /dev/null -w '%{http_code}' --max-time "${2:-5}" "$1" 2>/dev/null; }
timed() { curl -s -o /dev/null -w '%{http_code} %{time_total}' --max-time "${2:-5}" "$1" 2>/dev/null; }
inspect() { docker inspect -f "$2" "$(cid "$1")" 2>/dev/null; }
sql() { dc exec -T postgres psql -U postgres -d postgres -q -v ON_ERROR_STOP=1 >/dev/null 2>&1; }
under() { awk -v value="$1" -v limit="$2" 'BEGIN { exit !(value < limit) }'; }
wanted() { [ -z "$ONLY" ] || case " $ONLY " in *" $1 "*) true ;; *) false ;; esac; }

wait_ok() {
  local end=$((SECONDS + $1))
  while [ "$SECONDS" -lt "$end" ]; do
    [ "$(code "$API_URL" 3)" = "200" ] && return 0
    sleep 1
  done
  return 1
}

failures_in() {
  local i=0 bad=0
  while [ "$i" -lt "$1" ]; do
    [ "$(code "$API_URL" 5)" = "200" ] || bad=$((bad + 1))
    i=$((i + 1))
  done
  echo "$bad"
}

report() {
  if [ "$2" = "0" ]; then
    pass=$((pass + 1))
    printf 'PASS  %-3s  %s\n' "$1" "$3"
  else
    fail=$((fail + 1))
    printf 'FAIL  %-3s  %s\n' "$1" "$3"
  fi
}

ready_or_fail() {
  dc up -d >/dev/null
  wait_ok 20 && return 0
  report "$1" 1 "$2: skipped, the API did not answer 200 beforehand"
  return 1
}

cold_start() {
  local log errors successes up ok=1
  log=$(mktemp)
  dc down -v >/dev/null
  (while true; do code "$API_URL" 2; echo; sleep 0.25; done) >"$log" &
  local poller=$!
  $DC up -d --build >/dev/null 2>&1
  wait_ok 60
  up=$?
  sleep 3
  kill "$poller" 2>/dev/null
  wait "$poller" 2>/dev/null
  errors=$(grep -c '^5' "$log")
  successes=$(grep -c '^200' "$log")
  rm -f "$log"
  [ "$up" = "0" ] && [ "$errors" = "0" ] && ok=0
  report S1 "$ok" "Cold start: $errors error responses and $successes successes while the stack booted"
}

reachable() {
  local bad
  bad=$(failures_in 20)
  report S2 "$bad" "Reachability: $((20 - bad))/20 requests returned 200"
}

load() {
  local total=2000 workers=50 out good p99 ok=1
  out=$(mktemp)
  seq "$total" | xargs -P "$workers" -I{} \
    curl -s -o /dev/null -w '%{http_code} %{time_total}\n' --max-time 10 "$API_URL" >"$out" 2>/dev/null
  good=$(grep -c '^200 ' "$out")
  p99=$(awk '{ print $2 }' "$out" | sort -n | awk -v n="$total" 'NR == int(n * 0.99) { printf "%.0f", $1 * 1000 }')
  rm -f "$out"
  [ "$good" = "$total" ] && ok=0
  report S3 "$ok" "Load: $good/$total returned 200 with $workers parallel clients, client-side p99 ${p99} ms"
}

postgres_restart() {
  ready_or_fail S4 "Postgres restart" || return
  local before after running back ok=1
  failures_in 5 >/dev/null
  before=$(inspect api '{{.State.StartedAt}}')
  dc restart postgres >/dev/null
  wait_ok 45
  back=$?
  after=$(inspect api '{{.State.StartedAt}}')
  running=$(inspect api '{{.State.Running}}')
  [ "$back" = "0" ] && [ "$before" = "$after" ] && [ "$running" = "true" ] && ok=0
  report S4 "$ok" "Postgres restart: API process $([ "$before" = "$after" ] && [ "$running" = "true" ] && echo survived || echo died), requests $([ "$back" = "0" ] && echo recovered || echo 'did not recover within 45 s')"
}

postgres_stalled() {
  ready_or_fail S5 "Postgres stalled" || return
  local answer status seconds back bad ok=1
  docker pause "$(cid postgres)" >/dev/null
  answer=$(timed "$API_URL" 20)
  docker unpause "$(cid postgres)" >/dev/null
  status=${answer%% *}
  seconds=${answer##* }
  wait_ok 30
  back=$?
  bad=$(failures_in 20)
  case "$status" in 5*) under "$seconds" 6 && [ "$back" = "0" ] && [ "$bad" = "0" ] && ok=0 ;; esac
  report S5 "$ok" "Postgres stalled: answered $status after ${seconds}s (must be a 5xx within 6 s), then $((20 - bad))/20 returned 200"
}

query_failures() {
  ready_or_fail S6 "Failed queries" || return
  local failed=0 i=0 back bad=20 before after ok=1
  before=$(inspect api '{{.State.StartedAt}}')
  sql <<'SQL'
CREATE FUNCTION public.now() RETURNS timestamptz LANGUAGE plpgsql AS $$ BEGIN RAISE EXCEPTION 'injected failure'; END $$;
ALTER DATABASE :"DBNAME" SET search_path = public, pg_catalog;
SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = current_database() AND pid <> pg_backend_pid();
SQL
  sleep 2
  while [ "$i" -lt 12 ]; do
    case "$(code "$API_URL" 3)" in 5*) failed=$((failed + 1)) ;; esac
    i=$((i + 1))
  done
  sql <<'SQL'
ALTER DATABASE :"DBNAME" RESET search_path;
DROP FUNCTION public.now();
SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = current_database() AND pid <> pg_backend_pid();
SQL
  wait_ok 20
  back=$?
  after=$(inspect api '{{.State.StartedAt}}')
  [ "$back" = "0" ] && bad=$(failures_in 20)
  [ "$failed" -ge 10 ] && [ "$back" = "0" ] && [ "$bad" = "0" ] && [ "$before" = "$after" ] && ok=0
  report S6 "$ok" "Failed queries: $failed/12 requests got a 5xx while the query was broken, API process $([ "$before" = "$after" ] && [ "$(inspect api '{{.State.Running}}')" = "true" ] && echo survived || echo died), then $((20 - bad))/20 returned 200 once it worked again"
}

redis_outage() {
  ready_or_fail S7 "Redis outage" || return
  local stopped stalled ok=1
  dc stop redis >/dev/null
  stopped=$(timed "$API_URL" 30)
  dc start redis >/dev/null
  sleep 3
  docker pause "$(cid redis)" >/dev/null
  stalled=$(timed "$API_URL" 30)
  docker unpause "$(cid redis)" >/dev/null
  [ "${stopped%% *}" = "200" ] && under "${stopped##* }" 2 && [ "${stalled%% *}" = "200" ] && under "${stalled##* }" 2 && ok=0
  report S7 "$ok" "Redis outage: stopped gave ${stopped%% *} in ${stopped##* }s, stalled gave ${stalled%% *} in ${stalled##* }s (must be 200 within 2 s)"
}

api_killed() {
  ready_or_fail S8 "API killed" || return
  local before after back ok=1
  before=$(inspect api '{{.State.StartedAt}}')
  dc exec -T api sh -c 'kill -9 $(pidof node)' >/dev/null 2>&1
  sleep 2
  wait_ok 40
  back=$?
  after=$(inspect api '{{.State.StartedAt}}')
  [ "$back" = "0" ] && [ "$before" != "$after" ] && ok=0
  report S8 "$ok" "API killed: $([ "$before" != "$after" ] && echo 'process was killed and restarted' || echo 'kill had no effect or nothing restarted it'), requests $([ "$back" = "0" ] && echo recovered || echo 'did not recover within 40 s')"
}

graceful_stop() {
  ready_or_fail S9 "Graceful stop" || return
  local seconds ok=1
  seconds=$({ TIMEFORMAT=%R; time dc stop api >/dev/null; } 2>&1)
  dc start api >/dev/null
  wait_ok 40
  under "$seconds" 5 && ok=0
  report S9 "$ok" "Graceful stop: stopping the API took ${seconds}s (must be under 5 s)"
}

api_replaced() {
  ready_or_fail S10 "API replaced" || return
  local network old new image back ok=1
  network=$(inspect api '{{range $name, $settings := .NetworkSettings.Networks}}{{$name}}{{end}}')
  old=$(inspect api '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}')
  image=$(inspect redis '{{.Config.Image}}')
  dc rm -sf api >/dev/null
  docker run -d --rm --name p3-address-holder --network "$network" "$image" sleep 300 >/dev/null
  $DC up -d --no-deps api >/dev/null 2>&1
  docker rm -f p3-address-holder >/dev/null 2>&1
  new=$(inspect api '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}')
  wait_ok 30
  back=$?
  [ "$back" = "0" ] && [ "$old" != "$new" ] && ok=0
  report S10 "$ok" "API replaced: address $old became $new, requests $([ "$back" = "0" ] && echo recovered || echo 'still failed after 30 s')"
}

echo "target $BASE_URL | $($DC version 2>/dev/null | head -n 1) | $(date -u +%Y-%m-%dT%H:%M:%SZ)"

wanted S1 && cold_start
wanted S2 && reachable
wanted S3 && load
wanted S4 && postgres_restart
wanted S5 && postgres_stalled
wanted S6 && query_failures
wanted S7 && redis_outage
wanted S8 && api_killed
wanted S9 && graceful_stop
wanted S10 && api_replaced

echo "result: $pass passed, $fail failed"
[ "$fail" = "0" ]
