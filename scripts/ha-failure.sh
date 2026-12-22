#!/usr/bin/env bash
# Week 12: break one thing while simulated users keep working, and measure it.
#   scripts/ha-failure.sh <healthy|api|database|redis|server> [seconds]
# healthy                break nothing: what the same users see on a good day
# api, database, redis   kill that Pod without warning (for the last two: the primary)
# server                 kill a whole server, the worst one: the primaries of the database and
#                        of Redis are first moved to the server that leads the control plane
# Settings: SITE (default http://127.0.0.1:8088), KILL (command that kills server
# $1; default the Docker lab), USERS (50), RETRY (what users do when a request fails:
# none, backoff or jitter; default jitter). The Kubernetes API of servers a, b, c is
# expected on 127.0.0.1 ports 6551, 6552, 6553. A killed server stays off.
set -euo pipefail
cd "$(dirname "$0")/.."
what="${1:?healthy, api, database, redis or server}" seconds="${2:-}"
[ -n "$seconds" ] || case "$what" in healthy | api) seconds=45 ;; server) seconds=150 ;; *) seconds=75 ;; esac
ns=urdnot-ha site="${SITE:-http://127.0.0.1:8088}" host=urdnot-ha.internal retry="${RETRY:-jitter}"
state=infra/week12/local
out="$state/runs/$(date -u +%Y%m%dT%H%M%SZ)-$what-$retry"
mkdir -p "$out"
CLAN_SECRET="$(sed -n 's/.*clanSecret: "\(.*\)"/\1/p' "$state/values-secrets.yaml")"; export CLAN_SECRET
api=https://127.0.0.1:6551
kube() { kubectl --server "$api" --request-timeout=5s -n "$ns" "$@"; }
note() { echo "$(date -u +%H:%M:%S) $*" | tee -a "$out/timeline.txt"; }
redis_primary() { # Sentinel answers with the address of the primary's Service
  local i address
  for i in 0 1 2; do
    address="$(kube exec "redis-ha-$i" -c sentinel -- timeout 2 redis-cli -p 26379 sentinel get-master-addr-by-name urdnot 2>/dev/null | head -1)" || continue
    [ -n "$address" ] || continue
    kube get services -o jsonpath='{range .items[*]}{.spec.clusterIP} {.metadata.name}{"\n"}{end}' | awk -v a="$address" '$1 == a {print $2; found = 1} END {exit !found}' && return
  done
  return 1
}
db_primary() { kube get cluster urdnot-db -o jsonpath='{.status.currentPrimary}'; }
node_of() { kube get pod "$1" -o jsonpath='{.spec.nodeName}'; }
leader() { kube -n kube-system get lease kube-controller-manager -o jsonpath='{.spec.holderIdentity}' | cut -d_ -f1 | cut -d. -f1; }
move_database() { # to the instance on server $1, as "kubectl cnpg promote" does it
  local target
  target="$(kube get pods -l cnpg.io/cluster=urdnot-db -o jsonpath="{.items[?(@.spec.nodeName=='$1')].metadata.name}")"
  [ "$target" != "$(db_primary)" ] || return 0
  kube patch cluster urdnot-db --subresource=status --type=merge -p "{\"status\":{\"targetPrimary\":\"$target\",\"targetPrimaryTimestamp\":\"$(date -u +%Y-%m-%dT%H:%M:%SZ)\",\"phase\":\"Switchover in progress\",\"phaseReason\":\"Switching over to $target\"}}" >/dev/null
  for _ in $(seq 1 60); do
    sleep 2
    [ "$(kube get cluster urdnot-db -o jsonpath='{.status.currentPrimary} {.status.readyInstances} {.status.phase}')" != "$target 3 Cluster in healthy state" ] || return 0
  done
  echo "the database did not move to $target" >&2; return 1
}
move_redis() { # to the copy on server $1: Sentinel prefers the lowest priority number
  local target i
  target="$(kube get pods -l app.kubernetes.io/name=redis-ha -o jsonpath="{.items[?(@.spec.nodeName=='$1')].metadata.name}")"
  [ "$target" != "$(redis_primary)" ] || return 0
  for i in 0 1 2; do
    kube exec "redis-ha-$i" -c redis -- redis-cli config set replica-priority "$([ "redis-ha-$i" = "$target" ] && echo 1 || echo 100)" >/dev/null
  done
  sleep 12 # Sentinel reads the priorities every 10 seconds
  kube exec "$target" -c sentinel -- redis-cli -p 26379 sentinel failover urdnot >/dev/null
  for _ in $(seq 1 30); do
    sleep 2
    [ "$(redis_primary)" != "$target" ] || break
  done
  for i in 0 1 2; do kube exec "redis-ha-$i" -c redis -- redis-cli config set replica-priority 100 >/dev/null; done
  [ "$(redis_primary)" = "$target" ] || { echo "Redis did not move to $target" >&2; return 1; }
  sleep 10 # let the other copies follow the new primary
}

[ "$(kube get nodes --no-headers | grep -cw Ready)" = 3 ] || { echo "all three servers must be Ready first" >&2; exit 1; }
[ "$(kube get cluster urdnot-db -o jsonpath='{.status.readyInstances}')" = 3 ] || { echo "the database needs 3 ready instances first" >&2; exit 1; }
[ "$(kube get statefulset redis-ha -o jsonpath='{.status.readyReplicas}')" = 3 ] || { echo "Redis needs 3 ready copies first" >&2; exit 1; }
curl -fsS -m 5 --retry 3 --retry-all-errors -o /dev/null -H "Host: $host" "$site/readyz" || { echo "$site is not ready" >&2; exit 1; }
if [ "$what" = server ]; then worst="$(leader)"; move_database "$worst"; move_redis "$worst"; fi
db="$(db_primary)" redis="$(redis_primary)"
note "before: database primary $db on $(node_of "$db"), Redis primary $redis on $(node_of "$redis"), control plane led by $(leader)"

python3 scripts/ha-probe.py run --url "$site" --host "$host" --users "${USERS:-50}" --seconds "$seconds" --retry "$retry" --out "$out" > "$out/probe.log" 2>&1 &
probe=$!
trap 'kill $probe 2>/dev/null || true' EXIT
sleep 20
case "$what" in
  healthy) note "no failure" ;;
  api) pod="$(kube get pod -l app.kubernetes.io/name=urdnot-api -o jsonpath='{.items[0].metadata.name}')"
    note "FAILURE: kill API Pod $pod"; kube delete pod "$pod" --force --grace-period=0 >/dev/null 2>&1 ;;
  database) note "FAILURE: kill database primary $db"; kube delete pod "$db" --force --grace-period=0 >/dev/null 2>&1 ;;
  redis) note "FAILURE: kill Redis primary $redis"; kube delete pod "$redis" --force --grace-period=0 >/dev/null 2>&1 ;;
  server)
    victim="$(node_of "$db")"; letter="${victim##*-}"
    [ "$letter" != a ] || api=https://127.0.0.1:6552
    note "FAILURE: kill server $victim"
    if [ -n "${KILL:-}" ]; then $KILL "$letter"; else scripts/ha-local.sh kill "$letter" >/dev/null; fi ;;
  *) echo "unknown failure: $what" >&2; exit 2 ;;
esac
last=""
while kill -0 $probe 2>/dev/null; do
  now="database primary $(db_primary 2>/dev/null || echo ?), Redis primary $(redis_primary || echo ?), servers Ready $(kube get nodes --no-headers 2>/dev/null | grep -cw Ready || true), API Pods Ready $(kube get deployment urdnot-api -o jsonpath='{.status.readyReplicas}' 2>/dev/null || echo ?)"
  [ "$now" = "$last" ] || note "$now"
  last="$now"; sleep "${POLL:-2}"
done
trap - EXIT
wait $probe || { cat "$out/probe.log"; exit 1; }
cat "$out/summary.txt"
verdict=0
python3 scripts/ha-probe.py verify --url "$site" --host "$host" --out "$out" || verdict=$?
echo "saved in $out"
exit "$verdict"
