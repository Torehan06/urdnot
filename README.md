# Urdnot

Urdnot is a small Python 3.12 FastAPI web service called `urdnot-api`.
It is the application layer for a 12-week DevOps curriculum that takes a service from bare Linux to Kubernetes with CI/CD and observability.

| Environment variable | Default | Purpose |
| --- | --- | --- |
| `HOST` | `127.0.0.1` | Listen address; loopback-only for use behind a reverse proxy. |
| `PORT` | `8000` | HTTP listen port. |
| `DATABASE_URL` | Unset | Postgres connection URL; unset or empty uses an in-memory dict. |
| `REDIS_URL` | Unset | Redis connection URL for the counter and for sessions; unset or empty keeps both in the process's memory. |
| `REDIS_SENTINELS` | Unset | Comma-separated `host:port` list of Redis Sentinels. When set (with `REDIS_URL`), the app asks them for the current primary on each new connection and follows a failover. |
| `REDIS_SENTINEL_MASTER` | `urdnot` | Name the Sentinels use for the primary. |
| `SESSION_TTL_SECONDS` | `3600` | A session expires this many seconds after its last request. Read at startup; must be at least 1. |
| `APP_VERSION` | `0.1.0` | Version displayed on the home page. |
| `APP_REVISION` | `unknown` | Git commit the image was built from, displayed on the home page. The Dockerfile sets it from the `REVISION` build argument. |
| `LOG_LEVEL` | `info` | Diagnostic log level; request access records always emit at info. |
| `CLAN_NAME` | `Urdnot` | Clan name displayed on the home page; read at request time. |
| `CLAN_SECRET` | `shiagur` | Required value of `X-Clan-Secret` when creating a record; read at request time. The default is for local development only; override it in any deployment. |
| `CLAN_SECRET_FILE` | Unset | Path to a file holding the clan secret. When set, it takes precedence over `CLAN_SECRET` and is read on every request, so a rotated Kubernetes Secret volume takes effect without a restart. Surrounding whitespace is ignored. A missing, unreadable or empty file makes record creation return 503. |

## Run locally

From the repository root, using Python 3.12:

```sh
python3.12 -m venv app/.venv
. app/.venv/bin/activate
python -m pip install -r app/requirements.txt
python -m app
```

Open [the home page](http://127.0.0.1:8000/). Its large hostname makes it easy to see which replica answered a request. No Postgres or Redis is needed to start the service or use every endpoint.

**Set `HOST=0.0.0.0` when running inside a container.** The default remains `127.0.0.1` for the initial Linux and reverse-proxy exercises. Use `python -m app` as the process entry point to apply the environment settings, JSON logging, and graceful shutdown behavior.

All configuration comes from environment variables. `CLAN_NAME` and `CLAN_SECRET` are looked up for each request, so no image rebuild is needed. Changing deployment or shell environment variables does not modify an already running process's environment; restart or roll out the process with the new values. The one exception is `CLAN_SECRET_FILE`: the file is re-read on every request, so changing its contents takes effect immediately.

## Endpoints

The light naming theme comes from the krogan clans in Mass Effect. The Hollows hold records of the dead; each record contains `id`, `name`, `text`, and a UTC `created_at` timestamp.

| Method and path | Behavior |
| --- | --- |
| `GET /` | Tiny HTML page with clan name, prominent hostname, version, revision, uptime, storage mode, counter mode, and session mode. |
| `GET /healthz` | Always 200 when served; checks no dependencies. |
| `GET /readyz` | 200 when ready. Checks only configured backends; failures return 503 with `failing_dependencies`, e.g. `["postgres", "redis"]`. |
| `GET /metrics` | Prometheus exposition, including `http_requests_total{path,status}` and `http_request_duration_seconds{path}` histogram. |
| `GET /api/hollows` | List records. |
| `POST /api/hollows` | Create `{ "name": "...", "text": "..." }`; returns 201, or 403 for a missing/incorrect `X-Clan-Secret`. With an `Idempotency-Key` header (1–255 characters, such as a UUID) the request is safe to repeat: the same key returns the first record with `Idempotent-Replayed: true` instead of storing another one, and 422 if the name or text differs. |
| `GET /api/headbutts` | Increment and return `{ "count": 1 }`; Redis uses `INCR urdnot-api:headbutts`. |
| `POST /api/session` | Log in with `{ "name": "..." }` (1–64 characters); returns 201 and sets the `urdnot_session` cookie. No password: the point is where session state lives. |
| `GET /api/session` | The session for the cookie: `name`, `visits` (counts these requests), `served_by` (hostname of the replica that answered), `store` (`redis` or `in-process`). 401 without a valid session. |
| `DELETE /api/session` | Log out; returns 204. |
| `GET /api/charge?ms=200` | Burn CPU and return `requested_ms`, actual wall-clock `duration_ms`, and `cpu_ms`. Accepts 1–10000 ms; default 200. |

```sh
curl -fsS http://127.0.0.1:8000/healthz
curl -fsS http://127.0.0.1:8000/readyz
curl -fsS 'http://127.0.0.1:8000/api/charge?ms=200'
curl -fsS -X POST http://127.0.0.1:8000/api/hollows \
  -H 'Content-Type: application/json' \
  -H 'X-Clan-Secret: shiagur' \
  -d '{"name":"Shiagur","text":"Remembered in the Hollows."}'
curl -fsS http://127.0.0.1:8000/api/hollows
curl -fsS http://127.0.0.1:8000/api/headbutts
curl -fsS -c cookies.txt -X POST http://127.0.0.1:8000/api/session \
  -H 'Content-Type: application/json' -d '{"name":"Wrex"}'
curl -fsS -b cookies.txt http://127.0.0.1:8000/api/session
```

## Operating behavior

Startup logs identify the selected storage, counter, and session modes. In-memory records, counters, and sessions are per-process, reset on restart, and are not shared across replicas: without Redis, a session created on one replica gets 401 from every other one. With `REDIS_URL` set the process holds no user state, so replicas can be added and removed freely (Week 9). The session cookie is `HttpOnly` and `SameSite=Lax`; Redis stores a SHA-256 of its value with a sliding expiry. Configured backends never silently fall back: their affected application endpoints return 503 during an outage, while liveness remains independent.

The `hollows` table is created on startup when Postgres is configured. If startup cannot reach Postgres, the process still starts; readiness and record requests retry initialization after recovery. Use a database role allowed to create this table. There is no migration framework.

Logs go to stdout as one JSON object per line. Each request produces one access record containing `method`, `path`, `status`, and `duration_ms`. Metric paths use route templates, with `unmatched` for unknown routes to bound label cardinality. Scrapes include completed requests; the current scrape is counted after its response. Run one service process per container so metrics and fallback state belong to that replica.

The charge handler runs real Python computation in a worker thread and measures its CPU budget with thread CPU time. The event loop remains available for health checks. Under concurrency or CPU throttling, wall time can exceed the requested CPU time; one Python process primarily saturates one core because of the GIL.

On SIGTERM, the entry point tells Uvicorn to stop accepting connections, waits for in-flight requests and application cleanup, and exits with status 0. Allow enough termination grace time for the active workload.

The repository contains the application, its infrastructure and the runbooks. The completed Ubuntu, Bash, Nginx, SSH, DNS, and firewall lab configuration is documented in [infra/week1](infra/week1/README.md). The `app/` directory holds the service; `infra/` holds server and deployment configuration, one folder per curriculum week. [`compose.yaml`](compose.yaml) runs the service with Postgres and Redis (Week 3). [`.github/workflows/ci.yml`](.github/workflows/ci.yml) tests every push and pull request and publishes the image on `main` (Week 4). [`infra/week5`](infra/week5/README.md) deploys the service, Postgres, and Redis to Kubernetes (Week 5). [`infra/week6`](infra/week6/README.md) is an overlay on top of it: an Ingress for `urdnot.localhost` and a clan secret mounted as a file that can be rotated without a restart (Week 6). [`infra/week7`](infra/week7/README.md) packages all of it as a Helm chart with a values file per environment (Week 7). [`infra/week8`](infra/week8/README.md) and [`scripts/deploy.sh`](scripts/deploy.sh) deploy a published image with `helm upgrade`, by hand or from the pipeline (Week 8). [`infra/week9`](infra/week9/README.md) and [`scripts/load-test.sh`](scripts/load-test.sh) put load on the service with k6 and watch the chart's HorizontalPodAutoscaler add and remove Pods (Week 9). [`infra/week10`](infra/week10/README.md) and [`scripts/check-terraform.sh`](scripts/check-terraform.sh) provision isolated single-node k3s labs on AWS and Google Cloud with Terraform (Week 10). [`infra/week11`](infra/week11/README.md), [`scripts/check-monitoring.sh`](scripts/check-monitoring.sh) and [`scripts/monitoring-smoke.sh`](scripts/monitoring-smoke.sh) deploy Prometheus and Grafana into the application namespace to scrape every API Pod, test alerting rules, and serve a provisioned dashboard (Week 11).

## Run in a container

```sh
docker build -t urdnot-api:0.1.0 .
docker run --rm -p 8000:8000 --stop-timeout 30 -e CLAN_SECRET="$(openssl rand -hex 16)" urdnot-api:0.1.0
```

The image runs as a non-root user, listens on `0.0.0.0:8000`, and reports health via `/healthz`.

## Run with Postgres and Redis (Compose)

```sh
cp .env.example .env    # replace every value, e.g. with: openssl rand -hex 24
docker compose up -d --build --wait
curl -fsS localhost:8000/readyz
docker compose down     # keeps data; `down -v` also deletes the pgdata and redisdata volumes
```

`.env` is git-ignored and only feeds Compose interpolation. `POSTGRES_PASSWORD` (required, URL-safe, because it is placed inside `DATABASE_URL`) and `CLAN_SECRET` (required) must be set. `CLAN_NAME`, `LOG_LEVEL`, and `REVISION` (image label) are optional. Compose sets the service's `DATABASE_URL` and `REDIS_URL` itself. Only the API is published, on `127.0.0.1:8000`. Postgres and Redis are reachable only on the Compose network.

## Run on Kubernetes

```sh
kubectl config current-context    # make sure this is the cluster you mean
{ echo "POSTGRES_PASSWORD=$(openssl rand -hex 24)"; echo "CLAN_SECRET=$(openssl rand -hex 24)"; } > infra/week5/secrets.env
kubectl apply -k infra/week5
kubectl -n urdnot rollout status deployment/urdnot-api
kubectl -n urdnot port-forward svc/urdnot-api 8000:80
```

`infra/week5/secrets.env` is git-ignored and becomes the `urdnot-secrets` Secret. The API runs as 2 replicas of the published `ghcr.io/torehan06/urdnot-api` image, pinned by tag and digest. Postgres and Redis are single-replica StatefulSets with PersistentVolumeClaims. Liveness probes use `/healthz` and readiness probes use `/readyz`. See [infra/week5/README.md](infra/week5/README.md) for the runbook.

`kubectl apply -k infra/week6` deploys the same stack plus an Ingress for `http://urdnot.localhost` and mounts the clan secret as a file, so it can be rotated without a restart. It needs an Ingress controller and an image that supports `CLAN_SECRET_FILE`. See [infra/week6/README.md](infra/week6/README.md).

## Run with Helm

```sh
cp infra/week7/values-local.yaml.example infra/week7/values-local.yaml    # replace both secrets
helm upgrade --install urdnot infra/week7/urdnot -n urdnot-dev --create-namespace \
  -f infra/week7/values-dev.yaml -f infra/week7/values-local.yaml --wait
curl -fsS http://dev.urdnot.localhost/healthz
```

The chart in [`infra/week7/urdnot`](infra/week7/urdnot) deploys the same objects as `infra/week6`. `values-dev.yaml` (1 replica, debug logging) and `values-staging.yaml` (2 to 5 replicas, set by a HorizontalPodAutoscaler) each install a separate environment into its own namespace. `values-local.yaml` is git-ignored and holds the secrets. See [infra/week7/README.md](infra/week7/README.md) for the runbook.

## Tests

`app/requirements.txt` holds runtime dependencies only; test tooling is in `app/requirements-dev.txt`. From the repository root with the virtual environment active:

```sh
python -m pip install -r app/requirements-dev.txt
python -m pytest app/tests -q
```

Tests clear backend environment variables and need no running Postgres or Redis. They cover fallback endpoints, authentication, request-time configuration, sessions (in-process, and Redis through a small fake), metrics/logging, CPU work, and simulated configured-backend outages.

## CI/CD

GitHub Actions runs [`.github/workflows/ci.yml`](.github/workflows/ci.yml) on every push to `main` and on every pull request. `test` runs the unit tests. `smoke` builds the image, starts the Compose stack with a generated `.env`, and runs [`scripts/smoke-test.sh`](scripts/smoke-test.sh) against it. `k8s` lints the Helm chart in [`infra/week7`](infra/week7) and rehearses a deployment on a kind cluster: it installs the previous release, upgrades to the freshly built image with [`scripts/deploy.sh`](scripts/deploy.sh) while [`scripts/rollout-probe.sh`](scripts/rollout-probe.sh) counts lost requests (there must be none), runs the smoke test through a port-forward, and checks that a broken image is rolled back. On `main`, after all three pass, `publish` pushes `ghcr.io/torehan06/urdnot-api:sha-<commit>` and `:main` for `linux/amd64` and `linux/arm64`, and `deploy` then upgrades a test cluster to exactly that image, again with zero lost requests. See [infra/week8/README.md](infra/week8/README.md). Run the same smoke test locally against a running stack:

```sh
set -a; . ./.env; set +a
scripts/smoke-test.sh          # BASE_URL defaults to http://127.0.0.1:8000
```

## Cloud labs

[`infra/week10`](infra/week10/README.md) has independent Terraform roots for AWS and Google
Cloud. Run `scripts/check-terraform.sh` for credential-free checks. Follow the
[cloud runbook](infra/week10/README.md) for an approved, billable single-node
k3s lab, the SSH tunnel, staging deployment and teardown. CI uses mock providers
and keeps its existing temporary kind deployment.

## Surviving a lost server

[`infra/week12`](infra/week12/README.md) runs the service on three servers in three
Google Cloud zones. `scripts/ha-failure.sh` breaks one part while simulated users keep
working and counts what they lost.

```mermaid
flowchart TB
  users[Users] --> lb[Load balancer: one address]
  lb --> a & b & c
  subgraph a[Server, zone a]
    a1[Traefik, API, Postgres, Redis]
  end
  subgraph b[Server, zone b]
    b1[Traefik, API, Postgres, Redis]
  end
  subgraph c[Server, zone c]
    c1[Traefik, API, Postgres, Redis]
  end
  a & b & c -->|database backups| bucket[(Storage bucket)]
```

- **Three k3s servers**, because the control plane needs a majority to survive a loss.
- **Postgres** has one primary and two copies. A write is confirmed only once a second server has it.
- **Redis** has one primary and two copies, with Sentinel choosing a new primary. It copies
  after answering, so a crash can lose the last moments of sessions and counts.
- **Backups** go to a bucket outside the cluster.

Measured on 2026-12-22 with 200 simulated users outside the cluster. Every failure was
repeated 15 times, the restore three times. The times count first tries only, so retries can't hide an outage:

| Failure | Goal | Median (range) | Goal met |
|---|---|---|---|
| API Pod | No failed requests | 0 failed (0–6 of about 4200) | 13 of 15 |
| Redis primary | Sessions back within 15 s | 9.7 s (5.9–17.4) | 10 of 15 |
| Postgres primary | Writes back within 45 s | 33.6 s (27.8–38.6) | 15 of 15 |
| Whole server | Pages back within 30 s | 2.6 s (1.3–30.4) | 14 of 15 |
| Whole server | Writes back within 60 s | **79.9 s** (68.7 to over 118) | **0 of 15** |
| Restore from backup | Under 10 minutes | 34 s (34–35), all 1186 rows identical | 3 of 3 |

The server that was cut off always led both the cluster and the database, which is the worst
case. **None of the 30,879 confirmed writes was lost, and none was stored twice.**

### What retries change

Each failure was run five times with users who never retry, five times with users who try
again up to five times with growing waits, and five times with random jitter added to those
waits. Share of requests that failed on the first try → in the end, as medians, with the range
of the end result:

| Failure | Requests | No retries | Growing waits | Growing waits and jitter |
|---|---|---|---|---|
| Redis primary | Sessions | 10.7% (7.8–22.3) | 8.2 → 5.4% (0–6.9) | 6.4 → 0.0% (0–6.9) |
| Postgres primary | Writes | 37.7% (30.9–41.6) | 35.9 → 17.1% (13.7–28.8) | 36.4 → 20.1% (14.4–27.3) |
| Whole server | Pages | 1.3% (1.1–2.3) | 1.3 → 0% | 1.6 → 0% |
| Whole server | Writes | 44.9% (37.7–52.4) | 27.1 → 18.6% (5.6–73.3) | 35.5 → 21.5% (9.9–39.1) |

- **Retries hide short outages, not long ones.** They cover about 10 seconds. With them,
  nobody saw a failed page when a server died, but many writes still failed.
- **Jitter spreads the load; it did not clearly save more requests.** After a Redis failure
  the busiest 0.1 seconds had 41 retries without jitter (38–55) and 27 with it (23–32). In
  the other failures, users fail at different moments anyway, and jitter made no difference.
- **Retrying a write needs an idempotency key.** 498 retried writes had already been stored
  and only the answer was lost. Without the key, each would now be there twice.

### What the repeats exposed

- **One of 15 power cuts did not heal by itself.** The remaining database copy no longer
  matched the new primary, so the operator shut it off. Writes waited until the dead server
  was back, and the copy had to be rebuilt by hand.
- **Sessions stayed away for 70 to over 128 seconds** in the five runs where the server also held
  the Redis primary. Sentinel froze while looking up a name through DNS, which had lost a
  server too. Fixed afterwards, see below.
- **The first backup had failed unnoticed**, so there was nothing to restore from.
  `scripts/ha-deploy.sh` now repeats it until one completes; the restores above came after that.

### Losing the Redis primary and DNS together

[`scripts/redis-failover-test.sh`](scripts/redis-failover-test.sh) repeats the session outage on three
servers in Docker: it cuts the one that holds the Redis primary, a DNS Pod and the Kubernetes
leader, and reads a session five times a second on the other two. Five runs of each version
in GitHub Actions:

| Redis, Sentinel and the app find each other by | Sessions away | Sentinel freezes |
|---|---|---|
| Names | 73 to over 150 s | 2 or 3 per run |
| Addresses, but the app still by names | 10.4 to 11.6 s | None |
| **Addresses** | **6.8 to 7.1 s** | **None** |

The test runs on every change to this part.

The fix was then repeated on Google Cloud: each of the four failures once with each kind of
retry, 12 runs in all. This time the server that was cut off always held the Redis primary too.
Sentinel never froze and named a new primary about 10 seconds after each cut. None of the
6,529 confirmed writes was lost or stored twice.

Those runs showed a second, shorter slowdown of sessions, 20 to 48 seconds after a cut, when
users retry. The app still looked up the database by name. The likely cause is that writes
waiting for DNS used up the app's threads, so session requests had to queue. With the database's
address instead, two more cuts did not show it:

| Server lost, users retry with | Database by | Sessions in trouble, first tries | Writes in trouble |
|---|---|---|---|
| Growing waits | Name | 24.1 s | 84.6 s |
| Growing waits and jitter | Name | 10.3 s | 76.2 s |
| Growing waits | Address | 9.4 s | 77.2 s |
| Growing waits and jitter | Address | 7.6 s | 69.1 s |

That is one run per row, so read it as a sign, not a measurement. Writes still miss their goal of
60 seconds. The larger tables above show the setup before both changes.

Limits:

- Simulated users in one place, for one to three minutes at a time. The target of 99.9% over
  30 days has not been tested.
- The failures followed each other within minutes, which is harder on the cluster than real life.
- Everything is in one region, including the backups.
- Prometheus and Grafana run once, so losing their server also loses monitoring.

## Monitoring

[`infra/week11`](infra/week11/README.md) adds Prometheus and Grafana to discover and scrape every `urdnot-api` Pod in the namespace, evaluate recording and alerting rules, and serve a provisioned read-only dashboard:

```sh
scripts/check-monitoring.sh
openssl rand -hex 24 | tr -d '\n' |
  kubectl -n urdnot-staging create secret generic urdnot-grafana \
    --from-file=password=/dev/stdin --dry-run=client -o yaml |
  kubectl apply -f -
kubectl -n urdnot-staging apply -k infra/week11
scripts/monitoring-smoke.sh urdnot-staging
```
