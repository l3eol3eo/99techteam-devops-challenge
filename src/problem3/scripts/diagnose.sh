#!/usr/bin/env bash
set -u

BASE_URL="${BASE_URL:-http://localhost:8080}"
URL="$BASE_URL/api/users"

if docker compose version >/dev/null 2>&1; then DC="docker compose"; else DC="docker-compose"; fi
cd "$(dirname "$0")/.." || exit 2

dc() { $DC "$@" 2>/dev/null; }
cid() { dc ps -aq "$1" | head -n 1; }
inspect() { docker inspect -f "$2" "$(cid "$1")" 2>/dev/null; }
answer() { curl -s -o /dev/null -w '%{http_code} after %{time_total}s' --max-time "$1" "$URL"; }
psql() { dc exec -T postgres psql -U postgres -d postgres -q -v ON_ERROR_STOP=1 "$@" 2>&1; }
section() { printf '\n## %s\n' "$1"; }
restore() { dc up -d >/dev/null; sleep 6; }
api_address() { inspect api '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}'; }
nginx_error() {
  local line
  line=$(dc logs --no-log-prefix --tail=30 nginx | grep -F '[error]' | tail -n 1 |
    sed -E 's/^[0-9/]+ [0-9:]+ \[error\] [0-9#]+: \*[0-9]+ //; s/, client.*upstream:/ ... upstream:/; s/, host.*//' | cut -c1-170)
  echo "${line:-no error logged}"
}

echo "# target $BASE_URL | $($DC version 2>/dev/null | head -n 1) | $(date -u +%Y-%m-%dT%H:%M:%SZ)"

section "1. Cold start: status of the first six requests after 'up -d' returns"
dc down -v >/dev/null
dc up -d >/dev/null
for _ in 1 2 3 4 5 6; do curl -s -o /dev/null -w '%{http_code} ' --max-time 3 "$URL"; sleep 0.4; done
echo
echo "nginx: $(nginx_error)"
sleep 8

section "2. Postgres restart"
echo "request before the restart: $(answer 5)"
dc restart postgres >/dev/null
sleep 4
echo "api container: $(inspect api 'status={{.State.Status}} exit_code={{.State.ExitCode}} restart_policy={{.HostConfig.RestartPolicy.Name}}')"
dc logs --no-log-prefix api | awk '/throw er/ { show = 1 } show && NF { print "  " $0; n++ } n >= 4 { exit }'
dc logs --no-log-prefix api | grep -E "^Emitted 'error' event|at Client.idleListener|severity:|  code:" | head -n 4 | sed 's/^/  /'
echo "request after the restart: $(answer 8) (curl gives up at 8 s)"
restore

section "3. Postgres stalled: the container is paused for one request"
docker pause "$(cid postgres)" >/dev/null
echo "request while stalled: $(answer 15) (curl gives up at 15 s)"
docker unpause "$(cid postgres)" >/dev/null
sleep 3

section "4. The query fails on healthy connections, then the database is healed"
psql <<'SQL'
CREATE FUNCTION public.now() RETURNS timestamptz LANGUAGE plpgsql AS $$ BEGIN RAISE EXCEPTION 'injected failure'; END $$;
ALTER DATABASE :"DBNAME" SET search_path = public, pg_catalog;
SQL
sleep 12
printf 'twelve requests while the query fails: '
for _ in 1 2 3 4 5 6 7 8 9 10 11 12; do curl -s -o /dev/null -w '%{http_code} ' --max-time 4 "$URL"; done
echo
echo "connections held by the API: $(psql -Atc "SELECT count(*) || ' in state ' || coalesce(string_agg(DISTINCT state, ','), 'none') FROM pg_stat_activity WHERE datname = current_database() AND pid <> pg_backend_pid()")"
psql <<'SQL'
ALTER DATABASE :"DBNAME" RESET search_path;
DROP FUNCTION public.now();
SQL
echo "the query works again in psql: $(psql -Atc 'SELECT now() IS NOT NULL')"
printf 'five requests after healing: '
for _ in 1 2 3 4 5; do curl -s -o /dev/null -w '%{http_code} after %{time_total}s, ' --max-time 6 "$URL"; done
echo "(curl gives up at 6 s)"
echo "api container: $(inspect api 'status={{.State.Status}}')"
dc restart api >/dev/null
sleep 6

section "5. Redis stopped, then stalled"
dc stop redis >/dev/null
echo "request while Redis is stopped: $(curl -s -w ' -> %{http_code} after %{time_total}s' --max-time 30 "$URL")"
dc start redis >/dev/null
sleep 4
docker pause "$(cid redis)" >/dev/null
echo "request while Redis is stalled: $(answer 15) (curl gives up at 15 s)"
docker unpause "$(cid redis)" >/dev/null
sleep 3

section "6. Stopping the API"
echo "pid 1 in the api container: $(dc exec -T api sh -c 'tr "\0" " " </proc/1/cmdline')"
echo "user: $(dc exec -T api id -un)"
echo "stop took $({ TIMEFORMAT=%R; time dc stop api >/dev/null; } 2>&1) s, exit code $(inspect api '{{.State.ExitCode}}') (137 means SIGKILL)"
dc start api >/dev/null
sleep 6

section "7. The API container is replaced and gets a new address"
old=$(api_address)
network=$(inspect api '{{range $name, $settings := .NetworkSettings.Networks}}{{$name}}{{end}}')
image=$(inspect redis '{{.Config.Image}}')
dc rm -sf api >/dev/null
docker run -d --rm --name p3-address-holder --network "$network" "$image" sleep 120 >/dev/null
dc up -d --no-deps api >/dev/null
docker rm -f p3-address-holder >/dev/null 2>&1
sleep 6
echo "api address: $old -> $(api_address)"
echo "request through nginx: $(answer 20)"
echo "nginx: $(nginx_error)"
echo "same request from the nginx container straight to api:3000: $(dc exec -T nginx curl -s -o /dev/null -w '%{http_code}' --max-time 5 http://api:3000/api/users)"

section "8. Settings in the repo that never reach a container"
echo "postgres max_connections: $(psql -Atc 'SHOW max_connections')"
echo "files in /docker-entrypoint-initdb.d: $(dc exec -T postgres sh -c 'ls -A /docker-entrypoint-initdb.d | wc -l' | tr -d ' ')"
echo "nginx.conf: $(wc -c <nginx/nginx.conf | tr -d ' ') bytes in the repo, $(dc exec -T nginx sh -c 'wc -c </etc/nginx/nginx.conf' | tr -d ' ') bytes in the container"
echo ".env: $(wc -c <.env | tr -d ' ') bytes in the repo"
echo "database role used by the API: $(psql -Atc "SELECT coalesce(string_agg(DISTINCT usename || CASE WHEN usesuper THEN ' (superuser)' ELSE '' END, ','), 'none') FROM pg_stat_activity JOIN pg_user USING (usename) WHERE datname = current_database() AND pid <> pg_backend_pid()")"
