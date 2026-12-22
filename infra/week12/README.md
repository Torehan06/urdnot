# Week 12 runbook: three servers

The architecture, results and limits are in the [main README](../../README.md#surviving-a-lost-server).

| Path | What it is |
|---|---|
| `gcp/` | Terraform: three VMs in three zones, load balancer, firewall, backup bucket |
| `shared/` | k3s installer (pinned, checksummed) and the settings all servers share |
| `k8s/` | Replicated Postgres, Redis with Sentinel, Traefik on every server |
| `backup/` | Continuous Postgres backup to the bucket, and the restore drill |
| `monitoring/` | Week 11 stack plus the 99.9% target, burn-rate alerts and a dashboard |
| `test/` | The app and a prober for `scripts/redis-failover-test.sh` |
| `values-ha.yaml` | What the Week 7 chart does differently here |
| `local/` | Git-ignored: kubeconfig, passwords, join token, measurements |

## Google Cloud (billable)

Copy `gcp/terraform.tfvars.example` to `gcp/terraform.tfvars` and fill it in. The
website and SSH are open to your address only.

```sh
terraform -chdir=infra/week12/gcp init
terraform -chdir=infra/week12/gcp plan -out=ha.tfplan
terraform -chdir=infra/week12/gcp apply ha.tfplan
export PROJECT=your-project
scripts/ha-gcp.sh up
export KUBECONFIG="$PWD/infra/week12/local/gcp/kubeconfig"
export BACKUP_BUCKET="$(terraform -chdir=infra/week12/gcp output -raw backup_bucket)" MONITORING=1
scripts/ha-deploy.sh ghcr.io/torehan06/urdnot-api <tag> <digest>
```

The image must contain the Week 12 app change. Until CI has published one, build it with
`docker build --platform linux/amd64 -t urdnot-api:week12 .`, copy it with
`scripts/ha-gcp.sh image urdnot-api:week12`, and deploy `docker.io/library/urdnot-api week12`.

## Break things

```sh
export SITE="http://$(terraform -chdir=infra/week12/gcp output -raw web_ip)"
scripts/ha-failure.sh api
scripts/ha-failure.sh redis
scripts/ha-failure.sh database
KILL="scripts/ha-gcp.sh kill" scripts/ha-failure.sh server
scripts/ha-gcp.sh start <a|b|c>   # the server the script named
```

Each run saves every request, a timeline and a summary in `local/runs/`. Wait until all
three servers and database instances are ready before the next one; the script checks.

`RETRY` sets what the simulated users do when a request gets no answer, or a 429, 502, 503
or 504: `none`, `backoff` (try again after 0.25, 0.5, 1, 2 and 4 seconds) or `jitter`
(the default: the same waits, each multiplied by a random 0.5 to 1.5). `USERS` sets how many
there are. All tries of one write carry the same `Idempotency-Key`, so it is stored once.

Compare the three under every failure, five times each. This takes about 2.5 hours and
deletes all records before each run:

```sh
export USERS=200 KILL="scripts/ha-gcp.sh kill" START="scripts/ha-gcp.sh start"
scripts/ha-series.sh 5
```

It ends with a table of medians and ranges. `scripts/ha-probe.py compare <run folders>`
prints it again.

If a computer that goes to sleep interrupts it, continue with `FIRST_ROUND`. If the operator
shuts off a database copy that no longer fits the new primary (`ReplicasHealthy` is false),
the series rebuilds it. By hand: delete the copy's PVC and then its Pod.

Redis, Sentinel and the app use the addresses of the Services `redis-ha-0` to `redis-ha-2`,
because Sentinel stops working while DNS doesn't answer. If you delete those Services, their
addresses change: delete the StatefulSet and its PVCs too (everyone is logged out), then
deploy again and restart the API Pods. The same goes for a cluster from before this change.

The app also reaches the database by the address of the Service `urdnot-db-rw`. If you delete
and recreate the database cluster, restart the API Pods.

Restore drill: check with `kubectl -n urdnot-ha get backup` that a base backup completed.
Then `kubectl -n urdnot-ha apply -f infra/week12/backup/restore.yaml`, time it until
`kubectl -n urdnot-ha get cluster urdnot-db-restore` is healthy, and compare the rows.

## Tear down

```sh
terraform -chdir=infra/week12/gcp plan -destroy -out=destroy.tfplan
terraform -chdir=infra/week12/gcp apply destroy.tfplan
```

This deletes the backup bucket and its backups too.

## Rehearse in Docker (free)

`scripts/ha-local.sh up` starts the same cluster in containers, on
`http://127.0.0.1:8088`. Use it to try the setup, not to measure it. On a laptop with
Docker limited to 4 GB, the servers ran out of CPU under load and restarted themselves.

Losing the Redis primary and DNS together needs neither Postgres nor the site, only `up`:

```sh
docker build -t urdnot-api:test .
scripts/redis-failover-test.sh
```

GitHub Actions runs this five times whenever this part changes. Use a new cluster for each run.
