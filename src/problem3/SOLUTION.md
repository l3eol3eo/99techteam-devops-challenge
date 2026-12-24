# Problem 3: stabilizing the Docker Compose platform

> The README in this folder is headed "Problem 4", and the challenge page's Problem 3 points to it. I treat this folder as Problem 3.

## Summary

Every API request failed on the template because of a port typo. Fixing that exposed seven more faults that make the API fail, hang or stay down. All eight are fixed. Ten failure scenarios prove it: 0 pass on the template, 2 pass with only the typo fixed, and all 10 pass now.

```bash
docker compose up --build
```

```bash
curl http://localhost:8080/api/users
```

If port 8080 is taken, start with `HTTP_LISTEN=18080 docker compose up --build`.

## 1. Problems found

| # | What a user sees | Root cause |
|---|---|---|
| 1 | Every `/api/` request returns 502 | nginx proxies to `api:3001`, the API listens on 3000 |
| 2 | The API dies when Postgres restarts or drops an idle connection, and stays down | No `error` listener on the connection pool, so Node exits; no restart policy brings it back |
| 3 | After ten failed queries the API hangs forever, even with a healthy database | `release()` is skipped when the query throws, so the pool of ten connections leaks away |
| 4 | Requests hang for as long as Postgres is slow | No connection or query timeout anywhere; nginx waits 60 s by default |
| 5 | A Redis outage makes every request fail after 10 s, or hang | The request waits on a Redis write that retries 20 times and has no timeout. Its error text is returned to the client |
| 6 | 502 on every request after the API container is replaced | nginx resolves `api` once at startup and keeps the old address |
| 7 | The first requests after a start fail | No health checks; `depends_on` only orders container start |
| 8 | Every stop takes 10 s and ends in SIGKILL | Node runs as PID 1 and ignores SIGTERM, so in-flight requests are cut |

Two further groups are not outages but belong in the list:

- **Settings that never reach a container.** `postgres/init.sql` (which asks for `max_connections = 20`) and `nginx/nginx.conf` are not mounted, and `.env` is empty. If someone mounted `init.sql` as it was, two API replicas with ten connections each would exhaust it. I did not reproduce that case.
- **Hygiene.** The API logs in as the Postgres superuser with a password hardcoded in the source, runs as root, has no lockfile, and uses Node 20, which reached end of life on 30 April 2026.

Load is not a problem: with only the typo fixed, 2,000 requests from 50 parallel clients all succeed.

## 2. How I diagnosed them

1. **One hop at a time.** From inside the Docker network, `/` returned 200 and `/api/users` returned 502, while the same request sent straight to `api:3000` returned 200. The nginx log named the cause: `connect() failed (111: Connection refused)` towards port 3001.
2. **Then failure scenarios, not more reading.** With only the port fixed, [`scripts/verify.sh`](scripts/verify.sh) runs ten scenarios: cold start, reachability, load, a Postgres restart, a stalled Postgres, failing queries, a Redis outage, a killed API, a graceful stop and a replaced API container. Eight failed ([`evidence/02-port-fixed.txt`](evidence/02-port-fixed.txt)).
3. **Then the error behind each failure.** [`scripts/diagnose.sh`](scripts/diagnose.sh) repeats each failure and records what the containers say ([`evidence/03-root-causes.txt`](evidence/03-root-causes.txt)). The decisive lines:
   - **Postgres restart:** `Unhandled 'error' event`, `terminating connection due to administrator command`, container `exited`, restart policy `no`.
   - **Failing queries:** ten 500s, then no answer. Postgres shows ten idle connections held by the API, and requests still hang after the query works again.
   - **Redis stopped:** 500 after 10.6 s with `Reached the max retries per request limit (which is 20)`.
   - **API replaced:** `connect() failed (113: No route to host)` towards the old address, while the new one answers.
   - **Stop:** 10.1 s, exit code 137.

Two things tripped me up:

- On my machine another program was listening on port 8080 and answered 200 to every path. An empty nginx log gave it away, so all runs use another port.
- My failing-query scenario first passed for the wrong reason: the new health check kept one pooled connection alive, so the injected failure never reached it. The scenario now forces fresh database sessions.

## 3. Fixes

Each fix was applied alone and its scenario re-run before the next one.

| # | Fix | Where |
|---|---|---|
| 1 | Proxy to port 3000 | `nginx/conf.d/default.conf` |
| 2 | `error` listener on the pool; `restart: unless-stopped` on every service | `api/src/index.js`, `docker-compose.yml` |
| 3 | `pool.query()` instead of connect, query, release | `api/src/index.js` |
| 4 | 2 s connection, query and statement timeouts; nginx connect 2 s, read 5 s; errors answer 503 | `api/src/index.js`, `nginx/conf.d/default.conf` |
| 5 | The Redis write no longer blocks the response: one retry, 0.5 s timeout, failures logged at most every 10 s | `api/src/index.js` |
| 6 | An upstream that re-resolves through Docker's DNS every 5 s | `nginx/nginx.conf`, `nginx/conf.d/default.conf` |
| 7 | `/ready` endpoint, health checks on all four services, start order by health | `api/src/index.js`, `docker-compose.yml` |
| 8 | An init process, and a SIGTERM handler that drains and exits | `docker-compose.yml`, `api/src/index.js` |

The unused files now do real work: `init.sql` is mounted and creates a non-superuser role limited to 40 connections, `nginx.conf` is mounted and logs upstream address, status and timing per request, and `.env` holds the local credentials. The API also runs as `node`, installs from a lockfile, and uses Node 26, the current LTS. Postgres stays on 15 and Redis on 7.

Two behaviors changed on purpose:

- A failed request now returns 503 with a generic body instead of 500 with the internal error text.
- The Redis write is best effort. The response never used its result, so I treat it as telemetry.

## 4. Verification

| Scenario | Template | Port fixed only | Now |
|---|---|---|---|
| S1 Cold start | 227 errors | 1 error | 0 errors |
| S2 Reachability | 0/20 | 20/20 | 20/20 |
| S3 Load, 2,000 requests | none succeed | all succeed | all succeed |
| S4 Postgres restart | not reachable | API died | survived |
| S5 Postgres stalled | not reachable | no answer in 20 s | 503 in 2.0 s |
| S6 Failing queries | not reachable | API died | recovered |
| S7 Redis outage | not reachable | 500 after 10.5 s, then no answer in 30 s | 200 in 2 ms |
| S8 API killed | not reachable | kill ignored (PID 1) | restarted |
| S9 Graceful stop | not reachable | 10.1 s | 0.1 s |
| S10 API replaced | not reachable | still failing after 30 s | recovered |
| **Passed** | **0/10** | **2/10** | **10/10** |

The three columns are [`evidence/01-template.txt`](evidence/01-template.txt), [`evidence/02-port-fixed.txt`](evidence/02-port-fixed.txt) and [`evidence/04-after-fixes.txt`](evidence/04-after-fixes.txt). S6 fails in the middle column because closing the API's connections kills it (fault 2); the leak itself (fault 3) is isolated in section 4 of `evidence/03-root-causes.txt`.

To repeat the last column:

```bash
./scripts/verify.sh
```

The script restarts, pauses and replaces this stack's containers and resets its database volume. To repeat the first two columns, take the template's `src/problem3` at commit `d514e60`, copy `scripts/` into it and run the same script; for the second column, change 3001 to 3000 in `nginx/conf.d/default.conf` first.

Limits: one arm64 laptop with Docker in a 4-CPU VM, so the load run shows the absence of errors, not capacity. I ran the standalone `docker-compose` 5.8.1 binary on port 18080, because 8080 was in use.

## 5. Monitoring and alerts I would add

Already in the stack: health checks on every service, a readiness endpoint, and an nginx access log with upstream address, status and timing.

| Alert | Condition | Catches |
|---|---|---|
| API error ratio | 5xx above 1% of `/api/` requests for 5 min | Any of faults 1 to 6 |
| Synthetic probe | `GET /api/users` from outside fails twice in a row | A total outage, including nginx itself |
| Latency | p99 request time above 500 ms for 10 min | A slow dependency before it becomes an outage |
| API restarts | Any restart within 15 min | Crashes that the restart policy now hides |
| API not ready | `/ready` failing for 1 min | Database unreachable |
| Database connections | Role `app` above 80% of its 40 connections | A leak, or too many replicas |
| Redis write failures | Any `redis unavailable` log line within 5 min | Telemetry silently lost |
| Upstream errors | nginx logs `connect() failed` | A stale address, or the API down |

The first three page someone, because users feel them. The rest explain why. I would collect these with Prometheus (an nginx log exporter, a Postgres exporter and a blackbox probe) or the cloud equivalent; none of that is built here.

## 6. Preventing this in production

- **Run the failure scenarios in CI.** `nginx -t`, a build and `verify.sh` on every change. The port typo would not have passed its first run.
- **Define each value once.** The API port lived in two files and they disagreed.
- **Treat every dependency call as fallible.** Give it a timeout, a bounded retry and a decision about what the user gets when it fails. The timeouts must nest: database 2 s, proxy 5 s.
- **Roll out behind readiness.** New instances get traffic only when `/ready` passes, and old ones drain on SIGTERM.
- **Keep images and dependencies current.** Pinned versions with an update bot, a lockfile, and image scanning in CI.
- **Least privilege, no secrets in code.** A non-superuser database role with a connection limit, a non-root container, credentials from a secret store.
- **Do not run production on one Compose host.** At least two API instances on separate hosts behind a load balancer with health checks, and managed Postgres and Redis with failover.

## 7. Assumptions and what I left out

- "Stabilize" means the stack survives the failures of its own parts. I did not add features.
- Local credentials are in `.env` so the stack starts with one command. They are for local use only.
- Left out: TLS, a second API replica, a metrics stack, database backups, rate limiting, and a CI workflow for this folder.
