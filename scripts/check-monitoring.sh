#!/usr/bin/env bash
# Offline after installing promtool, kubectl and jq. No Kubernetes context needed.
set -euo pipefail
cd "$(dirname "$0")/../infra/week11"
kubectl kustomize . >/dev/null
promtool check config prometheus.yml
promtool test rules rules.test.yml
kubectl kustomize ../week12/monitoring >/dev/null
promtool check rules ../week12/monitoring/slo.yml
promtool test rules ../week12/monitoring/slo.test.yml
jq -e '.uid == "urdnot-api" and (.panels | length == 6) and
  all(.panels[]; .datasource.uid == "urdnot-prometheus" and (.targets | length > 0))' urdnot.json >/dev/null
jq -r '.panels[].targets[].expr' urdnot.json |
  while IFS= read -r expr; do
    promtool --experimental promql format "$expr" >/dev/null
  done
echo "Dashboard and PromQL checks passed"
