# Week 12 runbook: three servers

The architecture, results and limits are in the [main README](../../README.md#surviving-a-lost-server).

| Path | What it is |
|---|---|
| `gcp/` | Terraform: three VMs in three zones, load balancer, firewall, backup bucket |
| `shared/` | k3s installer (pinned, checksummed) and the settings all servers share |
| `k8s/` | Replicated Postgres, Redis with Sentinel, Traefik on every server |
| `backup/` | Continuous Postgres backup to the bucket, and the restore drill |
| `monitoring/` | Week 11 stack plus the 99.9% target, burn-rate alerts and a dashboard |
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

Restore drill: `kubectl -n urdnot-ha apply -f infra/week12/backup/restore.yaml`, time it
until `kubectl -n urdnot-ha get cluster urdnot-db-restore` is healthy, and compare the rows.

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
