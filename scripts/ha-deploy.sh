#!/usr/bin/env bash
# Week 12: install everything on a running three-server cluster ($KUBECONFIG).
#   scripts/ha-deploy.sh <image repository> <tag> [digest]
# BACKUP_BUCKET=name also sets up backups and MONITORING=1 the Week 11 stack.
set -euo pipefail
cd "$(dirname "$0")/.."
repository="${1:?image repository}" tag="${2:?image tag}" digest="${3:-}"
ns=urdnot-ha
state=infra/week12/local
mkdir -p "$state"; umask 077

spread() { # deployment, replicas: never two copies on one server
  local app; app="$(kubectl -n cnpg-system get deployment "$1" -o jsonpath='{.spec.selector.matchLabels}')"
  kubectl -n cnpg-system patch deployment "$1" --type merge -p "{\"spec\":{\"replicas\":$2,\"template\":{\"spec\":{\"topologySpreadConstraints\":[{\"maxSkew\":1,\"topologyKey\":\"kubernetes.io/hostname\",\"whenUnsatisfiable\":\"DoNotSchedule\",\"labelSelector\":{\"matchLabels\":$app},\"matchLabelKeys\":[\"pod-template-hash\"]}]}}}}"
}

fetch() { # url, sha256: a release manifest that must not change under us
  local file="$state/$(basename "$1")"
  [ -s "$file" ] || curl -fsSL --retry 5 -o "$file" "$1"
  echo "$2  $file" | shasum -a 256 -c - >&2
  echo "$file"
}
operator="$(fetch https://github.com/cloudnative-pg/cloudnative-pg/releases/download/v1.31.0/cnpg-1.31.0.yaml \
  8c21ba315125dc9b32f7c7e91dd25afd417b13865d5d4b1fd924b3387a404520)"
# Two operator Pods: failover must not wait for the operator itself to be rescheduled.
sed 's/^  replicas: 1$/  replicas: 2/' "$operator" | kubectl apply --server-side --force-conflicts -f - >/dev/null
kubectl apply -f infra/week12/k8s/traefik.yaml
if [ -n "${BACKUP_BUCKET:-}" ]; then
  certs="$(fetch https://github.com/cert-manager/cert-manager/releases/download/v1.22.0/cert-manager.yaml \
    31988d40b809e2a07393c3fbcb954601bc262fb50e2c6bfb394f8acf57a348fd)"
  kubectl apply --server-side -f "$certs" >/dev/null
fi

spread cnpg-controller-manager 2
kubectl -n cnpg-system rollout status deployment cnpg-controller-manager --timeout=180s

# k3s runs one DNS Pod. Without DNS the app finds neither database nor Redis.
kubectl -n kube-system scale deployment coredns --replicas=3
kubectl create namespace "$ns" --dry-run=client -o yaml | kubectl apply -f -
values="$state/values-secrets.yaml"
[ -s "$values" ] || printf 'secrets:\n  postgresPassword: "%s"\n  clanSecret: "%s"\n' \
  "$(openssl rand -hex 24)" "$(openssl rand -hex 24)" > "$values"
password="$(sed -n 's/.*postgresPassword: "\(.*\)"/\1/p' "$values")"
kubectl -n "$ns" apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Secret
metadata: {name: urdnot-db-app}
type: kubernetes.io/basic-auth
stringData: {username: urdnot, password: "$password"}
YAML

retry() { for _ in $(seq 1 20); do "$@" 2>/dev/null && return; sleep 3; done; "$@"; }
retry kubectl -n "$ns" apply -f infra/week12/k8s/postgres.yaml
retry kubectl -n "$ns" apply -f infra/week12/k8s/retry.yaml
kubectl -n "$ns" apply -f infra/week12/k8s/redis.yaml
kubectl -n "$ns" wait --for=condition=Ready cluster/urdnot-db --timeout=300s
kubectl -n "$ns" rollout status statefulset/redis-ha --timeout=180s

if [ -n "${BACKUP_BUCKET:-}" ]; then
  kubectl -n cert-manager wait --for=condition=Available deployment --all --timeout=180s
  plugin="$(fetch https://github.com/cloudnative-pg/plugin-barman-cloud/releases/download/v0.16.0/manifest.yaml \
    aee614683892dd4b44ff9f7afaca55254f1c28de17abbaa0552bf2e1228f7155)"
  # The operator asks this plugin before every action, failover included. With one
  # copy, losing its server also blocked the database takeover.
  apply_plugin() { sed 's/^  replicas: 1$/  replicas: 3/' "$plugin" | kubectl apply --server-side --force-conflicts -f - >/dev/null; }
  retry apply_plugin
  spread barman-cloud 3
  kubectl -n cnpg-system rollout status deployment/barman-cloud --timeout=180s
  # WAL archiving on first, then the first base backup.
  kubectl -n "$ns" patch cluster urdnot-db --type merge -p '{"spec":{"plugins":[{"name":"barman-cloud.cloudnative-pg.io","isWALArchiver":true,"parameters":{"barmanObjectName":"urdnot-backup"}}]}}'
  # A backup requested before the operator has loaded the plugin fails for good.
  for _ in $(seq 1 60); do
    kubectl -n "$ns" get cluster urdnot-db -o jsonpath='{.status.pluginStatus[*].name}' | grep -q barman && break; sleep 3
  done
  sed "s/BACKUP_BUCKET/$BACKUP_BUCKET/" infra/week12/backup/store.yaml | kubectl -n "$ns" apply -f -
  kubectl -n "$ns" wait --for=condition=Ready cluster/urdnot-db --timeout=300s
  # The scheduled backup may still have come too early, and nothing repeats it before the
  # next day. Without a base backup the archived WAL can't be restored, so insist on one.
  base_backup() {
    kubectl -n "$ns" delete backup urdnot-db-first --ignore-not-found >/dev/null
    kubectl -n "$ns" apply -f infra/week12/backup/first.yaml
    kubectl -n "$ns" wait --for=jsonpath='{.status.phase}'=completed backup/urdnot-db-first --timeout=60s
  }
  retry base_backup
fi

helm upgrade --install urdnot infra/week7/urdnot -n "$ns" -f infra/week7/values-staging.yaml \
  -f infra/week12/values-ha.yaml -f "$values" --set-string "api.image.repository=$repository" \
  --set-string "api.image.tag=$tag" --set-string "api.image.digest=$digest" --wait --timeout 3m >/dev/null
kubectl -n kube-system rollout status daemonset/traefik --timeout=180s

if [ -n "${MONITORING:-}" ]; then
  kubectl -n "$ns" get secret urdnot-grafana >/dev/null 2>&1 ||
    openssl rand -hex 24 | tr -d '\n' | kubectl -n "$ns" create secret generic urdnot-grafana --from-file=password=/dev/stdin
  kubectl -n "$ns" apply -k infra/week12/monitoring
  kubectl -n "$ns" rollout status deployment/urdnot-prometheus --timeout=2m
  kubectl -n "$ns" rollout status deployment/urdnot-grafana --timeout=2m
fi
kubectl -n "$ns" get pods -o wide
