# Week 11: monitoring runbook

Installing Prometheus and Grafana in the application namespace, validating recording and alerting rules offline, and checking per-Pod scraping and the Grafana dashboard against a running stack.

| Path | Contents |
| --- | --- |
| `kustomization.yaml` | Kustomize entry point: manifests plus hashed ConfigMaps for Prometheus and Grafana |
| `prometheus.yaml` | `ServiceAccount`, `Role` (`pods: [get, list, watch]`), `RoleBinding`, `Service`, 2 GiB PVC, and `Deployment` (`Recreate`) |
| `prometheus.yml` | Scrape configuration using Kubernetes Pod discovery (`own_namespace: true`) and `pod`/`ready` relabeling |
| `rules.yml` | Recording rules (`requests_per_second`, `error_ratio`, `duration_seconds:p95_5m`) and alerts (`UrdnotNoReadyTargets`, `UrdnotHighErrorRate`, `UrdnotSlowRequests`) |
| `rules.test.yml` | `promtool` unit-test fixtures covering five traffic, outage, and sparse-error scenarios |
| `grafana.yaml` | `Service` and hardened `Deployment` (`readOnlyRootFilesystem`, no service account token, `emptyDir` scratch/data) |
| `datasource.yaml` | Provisioned read-only `Urdnot Prometheus` datasource (`uid: urdnot-prometheus`) |
| `dashboards.yaml` | File dashboard provider pointing at `/etc/urdnot/dashboards` (`allowUiUpdates: false`) |
| `urdnot.json` | Read-only 6-panel `Urdnot API` dashboard (`uid: urdnot-api`) |
| `../../scripts/check-monitoring.sh` | Offline check: `kubectl kustomize`, `promtool check config`, `promtool test rules`, `jq`, and PromQL formatting |
| `../../scripts/monitoring-smoke.sh` | In-cluster smoke check: waits for rollouts, port-forwards Prometheus and Grafana, and checks targets, metrics, and dashboard health |

## Requirements

- A Kubernetes cluster running the `urdnot-api` release from [Week 7](../week7/README.md)–[Week 9](../week9/README.md) in a namespace such as `urdnot-staging` (or `urdnot` in CI).
- `kubectl` and `jq` for applying and running the smoke check.
- `promtool` (`v3.13.7`) for `scripts/check-monitoring.sh`.

## Offline checks

Run before applying anything to a cluster:

```sh
scripts/check-monitoring.sh
```

This renders the Kustomize bundle, validates `prometheus.yml` and `rules.yml`, runs all five fixture groups in `rules.test.yml`, verifies that `urdnot.json` has six panels wired to `urdnot-prometheus`, and checks every panel query with `promtool --experimental promql format`.

## Install

Create the `urdnot-grafana` Secret in the same namespace as `urdnot-api` first. `scripts/monitoring-smoke.sh` expects a hexadecimal password with no trailing newline:

```sh
namespace=urdnot-staging
openssl rand -hex 24 | tr -d '\n' |
  kubectl -n "$namespace" create secret generic urdnot-grafana \
    --from-file=password=/dev/stdin --dry-run=client -o yaml |
  kubectl apply -f -
kubectl -n "$namespace" apply -k infra/week11
kubectl -n "$namespace" rollout status deployment/urdnot-prometheus --timeout=4m
kubectl -n "$namespace" rollout status deployment/urdnot-grafana --timeout=4m
```

## Verify

`scripts/monitoring-smoke.sh` checks that `urdnot:requests_per_second:rate5m > 0`, so generate some `/api/` traffic first (for example with `scripts/smoke-test.sh` or a short `scripts/load-test.sh` run), then wait a scrape interval (`15s`) and run:

```sh
scripts/monitoring-smoke.sh urdnot-staging
```

It exits 0 only when every Ready `urdnot-api` Pod name appears in `up{job="urdnot-api",ready="true"} == 1` (proving per-Pod scraping rather than single-Service scraping), `urdnot:requests_per_second:rate5m > 0`, and Grafana reports both the 6-panel dashboard and a healthy `urdnot-prometheus` datasource.

## Open Prometheus and Grafana

```sh
kubectl -n urdnot-staging port-forward svc/urdnot-prometheus 9090:9090
```

Open `http://127.0.0.1:9090`:

- **Status → Targets**: each `urdnot-api` Pod appears as its own target with `pod` and `ready` labels.
- **Alerts**: shows `UrdnotNoReadyTargets`, `UrdnotHighErrorRate`, and `UrdnotSlowRequests` (`Inactive`, `Pending`, or `Firing`).
- **Graph**: query `urdnot:requests_per_second:rate5m`, `urdnot:error_ratio:rate5m`, or `urdnot:duration_seconds:p95_5m`.

In another terminal, open Grafana:

```sh
kubectl -n urdnot-staging get secret urdnot-grafana -o jsonpath='{.data.password}' | base64 -d; echo
kubectl -n urdnot-staging port-forward svc/urdnot-grafana 3000:3000
```

Open `http://127.0.0.1:3000`, log in as `admin` with the printed password, and open **Dashboards → Urdnot API**. The dashboard is provisioned read-only from `urdnot.json`.

## Trigger alerts on purpose

- **`UrdnotSlowRequests`** (`p95 > 500 ms` at `>= 1` req/s for `2m`): send sustained `/api/charge?ms=700` requests at more than one request per second for 3 minutes (for example via `scripts/load-test.sh` with `CHARGE_MS=700 VUS=4 THINK_MS=100 HOLD=3m EXPECT_SCALE_UP=0 WAIT_SCALE_DOWN=0`) and watch the alert move from `Inactive` → `Pending` → `Firing` and back after load stops.
- **`UrdnotNoReadyTargets`** (`for: 1m`): temporarily scale `urdnot-api` to 0 (disable or adjust HPA `minReplicas` first if staging autoscaling is on) or block readiness, confirm `UrdnotNoReadyTargets` fires after 1 minute, then restore the deployment.

## Clean up

```sh
kubectl -n urdnot-staging delete -k infra/week11
# Optional: remove the Grafana password secret and Prometheus TSDB volume
kubectl -n urdnot-staging delete secret urdnot-grafana pvc urdnot-prometheus
```

## Troubleshooting

| Symptom | Likely cause |
| --- | --- |
| `urdnot-grafana` stays in `CreateContainerConfigError` | `secret/urdnot-grafana` with key `password` was not created before `kubectl apply -k infra/week11`. |
| `scripts/monitoring-smoke.sh` times out | No `/api/` traffic was scraped in the last 5 minutes, an `urdnot-api` Pod is not `Ready`, or Prometheus has not completed a 15 s scrape yet. |
| `urdnot-prometheus` Pod stays `Pending` or fails to attach volume | `urdnot-prometheus` mounts a `ReadWriteOnce` PVC and uses `strategy: Recreate`; check `kubectl describe pvc urdnot-prometheus` for StorageClass or volume attachment issues. |
| `Status → Targets` in Prometheus is empty | Applied to a different namespace than `urdnot-api` (`own_namespace: true` only watches the namespace Prometheus runs in), or Pods lack `app.kubernetes.io/name=urdnot-api`, container `api`, and port `http`. |
| `scripts/monitoring-smoke.sh` fails with `Expected a hex Grafana password` | The `urdnot-grafana` Secret contains a trailing newline or non-hex characters; recreate it with `openssl rand -hex 24 \| tr -d '\n'`. |
