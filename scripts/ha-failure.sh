#!/usr/bin/env bash
# Week 12: break one thing while simulated users keep working, and measure it.
#   scripts/ha-failure.sh <api|database|redis|server> [seconds]
# api, database, redis   kill that Pod without warning (for the last two: the primary)
# server                 kill the whole server that runs the database primary
# Settings: SITE (default http://127.0.0.1:8088), KILL (command that kills server
# $1; default the Docker lab), USERS (50). The Kubernetes API of servers a, b, c is
# expected on 127.0.0.1 ports 6551, 6552, 6553. A killed server stays off.
set -euo pipefail
cd "$(dirname "$0")/.."
what="${1:?api, database, redis or server}" seconds="${2:-}"
[ -n "$seconds" ] || { seconds=75; [ "$what" != server ] || seconds=130; }
ns=urdnot-ha site="${SITE:-http://127.0.0.1:8088}" host=urdnot-ha.internal
state=infra/week12/local
out="$state/runs/$(date -u +%Y%m%dT%H%M%SZ)-$what"
mkdir -p "$out"
CLAN_SECRET="$(sed -n 's/.*clanSecret: "\(.*\)"/\1/p' "$state/values-secrets.yaml")"; export CLAN_SECRET
api=https://127.0.0.1:6551
kube() { kubectl --server "$api" --request-timeout=5s -n "$ns" "$@"; }
note() { echo "$(date -u +%H:%M:%S) $*" | tee -a "$out/timeline.txt"; }
redis_primary() {
  local i
  for i in 0 1 2; do
    kube exec "redis-ha-$i" -c sentinel -- timeout 2 redis-cli -p 26379 sentinel get-master-addr-by-name urdnot 2>/dev/null | head -1 | grep . && return
  done
}
db_primary() { kube get cluster urdnot-db -o jsonpath='{.status.currentPrimary}'; }
node_of() { kube get pod "$1" -o jsonpath='{.spec.nodeName}'; }

[ "$(kube get nodes --no-headers | grep -cw Ready)" = 3 ] || { echo "all three servers must be Ready first" >&2; exit 1; }
[ "$(kube get cluster urdnot-db -o jsonpath='{.status.readyInstances}')" = 3 ] || { echo "the database needs 3 ready instances first" >&2; exit 1; }
[ "$(kube get statefulset redis-ha -o jsonpath='{.status.readyReplicas}')" = 3 ] || { echo "Redis needs 3 ready copies first" >&2; exit 1; }
[ "$(curl -s -m 5 -o /dev/null -w '%{http_code}' -H "Host: $host" "$site/readyz")" = 200 ] || { echo "$site is not ready" >&2; exit 1; }
db="$(db_primary)" redis="$(redis_primary)"
note "before: database primary $db on $(node_of "$db"), Redis primary $redis on $(node_of "$redis")"

python3 scripts/ha-probe.py run --url "$site" --host "$host" --users "${USERS:-50}" --seconds "$seconds" --out "$out" > "$out/probe.log" 2>&1 &
probe=$!
trap 'kill $probe 2>/dev/null || true' EXIT
sleep 20
case "$what" in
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
python3 scripts/ha-probe.py verify --url "$site" --host "$host" --out "$out"
echo "saved in $out"
