#!/usr/bin/env bash
# Read-only cluster checks. Run after some /api/ traffic has been scraped.
set -euo pipefail
namespace="${1:?usage: scripts/monitoring-smoke.sh <namespace>}"
k=(kubectl -n "$namespace")
for deployment in urdnot-prometheus urdnot-grafana; do
  "${k[@]}" rollout status "deployment/$deployment" --timeout=4m
done
# Let kubectl pick free ports. Confirm both binds before sending credentials.
work="$(mktemp -d)"
cleanup() {
  for pid in ${prom_pid:-} ${grafana_pid:-}; do
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
  done
  rm -f "$work/prom" "$work/grafana"
  rmdir "$work"
}
trap cleanup EXIT
"${k[@]}" port-forward --address 127.0.0.1 svc/urdnot-prometheus :9090 >"$work/prom" &
prom_pid=$!
"${k[@]}" port-forward --address 127.0.0.1 svc/urdnot-grafana :3000 >"$work/grafana" &
grafana_pid=$!
for attempt in {1..30}; do
  kill -0 "$prom_pid" && kill -0 "$grafana_pid" || exit 1
  if [[ -s "$work/prom" && -s "$work/grafana" ]]; then break; fi
  sleep 1
done
bound_port() {
  sed -nE '1s/^Forwarding from 127[.]0[.]0[.]1:([0-9]+) -> .*/\1/p' "$1"
}
prom_port="$(bound_port "$work/prom")"
grafana_port="$(bound_port "$work/grafana")"
[[ -n "$prom_port" && -n "$grafana_port" ]] || { echo "Port-forward failed" >&2; exit 1; }

# Compare Pod names, not just counts. A single Service scrape cannot pass.
pods="$("${k[@]}" get pods -l app.kubernetes.io/name=urdnot-api -o json |
  jq -ce '[.items[] | select(.metadata.deletionTimestamp == null)
    | select(any(.status.conditions[]?; .type == "Ready" and .status == "True"))
    | .metadata.name] | sort | select(length > 0)')"
query() {
  curl -q --noproxy 127.0.0.1 -fsSG --max-time 5 "http://127.0.0.1:$prom_port/api/v1/query" --data-urlencode "query=$1"
}
# Read the generated hex password via stdin so curl arguments contain no secret.
grafana() {
  printf 'user = "admin:%s"\n' "$password" |
    curl -q --noproxy 127.0.0.1 -fsS --max-time 5 --config - "http://127.0.0.1:$grafana_port/api/$1"
}
password="$("${k[@]}" get secret urdnot-grafana -o jsonpath='{.data.password}' | base64 -d)"
[[ "$password" =~ ^[[:xdigit:]]+$ ]] || { echo "Expected a hex Grafana password" >&2; exit 1; }
for attempt in {1..30}; do
  kill -0 "$prom_pid" && kill -0 "$grafana_pid" || exit 1
  if query 'up{job="urdnot-api",ready="true"} == 1' |
      jq -e --argjson expected "$pods" '([.data.result[].metric.pod] | sort) == $expected' >/dev/null &&
    query 'urdnot:requests_per_second:rate5m > 0' | jq -e '.data.result | length == 1' >/dev/null &&
    grafana dashboards/uid/urdnot-api | jq -e '.dashboard.panels | length == 6' >/dev/null &&
    grafana datasources/uid/urdnot-prometheus/health | jq -e '.status == "OK"' >/dev/null; then
    echo "Scraping $pods, recording API traffic and serving the Grafana dashboard"
    exit 0
  fi
  sleep 3
done
echo "Monitoring check timed out. Expected Ready targets $pods and recent API traffic." >&2
exit 1
