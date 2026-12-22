#!/usr/bin/env bash
# Week 12: cut the server that holds the Redis primary, a DNS Pod and the Kubernetes
# leader, all at once, and measure how long the app on the other two can't read sessions.
#   scripts/ha-local.sh up && docker build -t urdnot-api:test . && scripts/redis-failover-test.sh
# Fails if sessions are away for more than GOAL seconds (default 30), or if the server's
# Redis doesn't come back as a copy once the server is on again. Logs go to infra/week12/local/redis-failover/.
set -euo pipefail
cd "$(dirname "$0")/.."
goal="${GOAL:-30}" watch="${WATCH:-150}" ns=urdnot-ha
export KUBECONFIG=infra/week12/local/docker/kubeconfig
out=infra/week12/local/redis-failover; rm -rf "$out"; mkdir -p "$out"
api=https://127.0.0.1:6551
kube() { kubectl --server "$api" --request-timeout=10s "$@"; }
sentinel() { kube -n "$ns" exec "redis-ha-$1" -c sentinel -- timeout 3 redis-cli -p 26379 "${@:2}"; }
wait_for() { # seconds, then a command that must succeed
  local end=$((SECONDS + $1)); shift
  until "$@" >/dev/null 2>&1; do [ $SECONDS -lt $end ] || { echo "timed out: $*" >&2; return 1; }; sleep 2; done
}

for node in a b c; do
  docker save urdnot-api:test | docker exec -i "urdnot-ha-$node" ctr -n k8s.io images import - >/dev/null
done
wait_for 120 kube -n kube-system get deployment coredns
kube -n kube-system scale deployment coredns --replicas=3
kube create namespace "$ns"
kube -n "$ns" apply -f infra/week12/k8s/redis.yaml
kubectl -n "$ns" rollout status statefulset/redis-ha --timeout=300s
# The same Sentinel list as the real deployment.
sentinels="$(sed -n 's/^  redisSentinels: "\(.*\)"$/\1/p' infra/week12/values-ha.yaml)"
sed "s/FROM_VALUES_HA/$sentinels/" infra/week12/test/sessions.yaml | kube -n "$ns" apply -f -
kubectl -n "$ns" rollout status daemonset/sessions --timeout=180s
kubectl -n kube-system rollout status deployment/coredns --timeout=180s

# Sentinel names the primary by Pod name or by the address of the Pod's Service.
primary() {
  local answer i
  answer="$(sentinel "$1" sentinel get-master-addr-by-name urdnot | head -1)"
  for i in 0 1 2; do
    case "$answer" in "redis-ha-$i" | "$(kube -n "$ns" get service "redis-ha-$i" -o jsonpath='{.spec.clusterIP}')") echo "$i" ;; esac
  done
}
# What every Sentinel must know before it can replace a primary.
complete() { local i; for i in 0 1 2; do sentinel "$i" info sentinel | grep -q 'status=ok,.*slaves=2,sentinels=3' || return 1; done; }
wait_for 120 complete

# Worst case: move the primary to the server that also leads the control plane.
victim="$(kube -n kube-system get lease kube-controller-manager -o jsonpath='{.spec.holderIdentity}' | cut -d_ -f1)"
pod="$(kube -n "$ns" get pods -l app.kubernetes.io/name=redis-ha -o jsonpath="{.items[?(@.spec.nodeName=='$victim')].metadata.name}")"
target="${pod##*-}"
moved() { [ "$(primary 0)$(primary 1)$(primary 2)" = "$target$target$target" ]; }
priority() { kube -n "$ns" exec "redis-ha-$1" -c redis -- redis-cli config set replica-priority "$2" >/dev/null; }
if ! moved; then
  for i in 0 1 2; do priority "$i" "$([ "$i" = "$target" ] && echo 1 || echo 100)"; done
  sleep 12 # Sentinel reads the priorities every 10 seconds
  sentinel 0 sentinel failover urdnot
  wait_for 60 moved
  for i in 0 1 2; do priority "$i" 100; done
fi
wait_for 120 complete
sleep 20

kube -n kube-system get pods -l k8s-app=kube-dns -o wide
since="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
sleep 10
[ "$victim" != urdnot-ha-a ] || api=https://127.0.0.1:6552
cut="$(date +%s.%N)"
docker kill "$victim" >/dev/null
echo "$(date -u +%H:%M:%S) cut $victim: Redis primary $pod, DNS Pod and control-plane leader"
sleep "$watch"

for i in 0 1 2; do
  [ "$i" = "$target" ] || kube -n "$ns" logs "redis-ha-$i" -c sentinel --since-time="$since" > "$out/sentinel-$i.log"
done
for pod in $(kube -n "$ns" get pods -l app=sessions -o jsonpath="{range .items[?(@.spec.nodeName!='$victim')]}{.metadata.name}{' '}{end}"); do
  kube -n "$ns" logs "$pod" -c prober --since-time="$since" > "$out/$pod.txt"
done
# The old primary must follow the new one now, or the next failure finds no spare.
docker start "$victim" >/dev/null
follows() { kube -n "$ns" exec "redis-ha-$target" -c redis -- redis-cli info replication | tr -d '\r' | grep -qx "$1"; }
rejoined=no
if wait_for 240 follows role:slave && wait_for 60 follows master_link_status:up && wait_for 60 complete; then rejoined=yes; fi
echo "old primary is back as a copy: $rejoined"

echo "Sentinel: $(cat "$out"/sentinel-*.log | grep -c 'Failed to resolve' || true) failed name lookups, $(cat "$out"/sentinel-*.log | grep -c '+tilt' || true) freezes (TILT)"
# Away: from the cut until the last failed answer arrived.
awk -v rejoined="$rejoined" -v cut="$cut" -v goal="$goal" -v watch="$watch" '
  FNR == 1 { files++; name[files] = FILENAME }
  $1 >= cut - 1 { n[files]++; if ($2 != 200) { bad[files]++; end = $1 + $3 - cut; if (end > away[files]) away[files] = end } }
  END {
    if (files != 2) { print "expected 2 surviving apps, got " files + 0; exit 1 }
    for (f = 1; f <= files; f++) {
      if (n[f] < watch * 4) { print "too few answers: " n[f] + 0; failed = 1 }
      if (away[f] > goal) failed = 1
      printf "app %d: sessions away for %.1f s, %d of %d reads failed\n", f, away[f], bad[f], n[f]
    }
    if (rejoined != "yes") failed = 1
    print (failed ? "FAILED" : "passed") ", goal " goal " s"; exit failed
  }' "$out"/sessions-*.txt
