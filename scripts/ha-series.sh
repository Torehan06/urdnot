#!/usr/bin/env bash
# Week 12: repeat every failure with every retry mode, and compare them.
#   scripts/ha-series.sh <rounds> [failure...]      default: api redis database server
# One round breaks each thing three times: users who never retry, who retry with growing
# waits, and who add jitter. The order changes every round, so that no mode always gets
# the freshest cluster. Between runs it waits until all spares are back.
# Settings: those of ha-failure.sh, START (command that starts server $1 again) and
# FIRST_ROUND (to go on after an interruption, such as this computer going to sleep).
# DELETES all records before each run, or listing them to look for losses gets slow.
set -euo pipefail
cd "$(dirname "$0")/.."
rounds="${1:?number of rounds}"; shift
[ $# -gt 0 ] || set -- api redis database server
start="${START:-scripts/ha-local.sh start}"
modes=(none backoff jitter)
state=infra/week12/local
kube() { kubectl --server https://127.0.0.1:6551 --request-timeout=10s -n urdnot-ha "$@"; }
status() { kube get "$1" "$2" -o "jsonpath={.status.$3}" 2>/dev/null; }
api_servers() { kube get pods -l app.kubernetes.io/name=urdnot-api --field-selector=status.phase=Running -o jsonpath='{range .items[*]}{.spec.nodeName}{"\n"}{end}' | sort -u | grep -c .; }
complete() {
  [ "$(kube get nodes --no-headers 2>/dev/null | grep -cw Ready)" = 3 ] &&
    [ "$(status cluster urdnot-db readyInstances)" = 3 ] &&
    [ "$(status cluster urdnot-db phase)" = "Cluster in healthy state" ] &&
    [ "$(status statefulset redis-ha readyReplicas)" = 3 ] &&
    [ "$(status deployment urdnot-api unavailableReplicas)" = "" ]
}
settle() {
  local good=0
  for _ in $(seq 1 120); do
    if complete; then good=$((good + 1)); else good=0; fi
    # The operator shuts off a database copy that no longer fits the new primary, and
    # leaves replacing it to a person. Here the script is that person.
    # shellcheck disable=SC2016 # $name belongs to the template
    lost="$(kube get cluster urdnot-db -o go-template='{{range $name, $_ := .status.divergedInstances}}{{$name}} {{end}}' 2>/dev/null || true)"
    for copy in $lost; do
      echo "$(date -u +%H:%M:%S) database copy $copy diverged, rebuilding it"
      kube delete pvc "$copy" --wait=false >/dev/null; kube delete pod "$copy" >/dev/null
    done
    [ "$good" -lt 3 ] || break
    sleep 3
  done
  [ "$good" -ge 3 ] || { echo "the cluster did not become complete again" >&2; return 1; }
  # A server that was away comes back without an API Pod. Spread them again.
  if [ "$(api_servers)" != 3 ]; then
    kube rollout restart deployment urdnot-api >/dev/null
    kube rollout status deployment urdnot-api --timeout=120s >/dev/null
  fi
  kube exec "$(status cluster urdnot-db currentPrimary)" -c postgres -- psql -qd urdnot -c 'TRUNCATE hollows'
}

list="$state/series-$(date -u +%Y%m%dT%H%M%SZ).txt"
for round in $(seq "${FIRST_ROUND:-1}" "$rounds"); do
  for what in "$@"; do
    for i in 0 1 2; do
      mode="${modes[$(((round + i) % 3))]}"
      settle
      log="$(mktemp)"
      result=ok; RETRY="$mode" scripts/ha-failure.sh "$what" > "$log" 2>&1 || result=FAILED
      echo "$(date -u +%H:%M:%S) round $round, $what, $mode: $result, $(grep '^confirmed' "$log" || tail -1 "$log")"
      folder="$(sed -n 's/^saved in //p' "$log")"; [ -z "$folder" ] || echo "$folder" >> "$list"
      [ "$result" = ok ] || cp "$log" "$state/failed-$round-$what-$mode.txt"
      killed="$(sed -n 's/.*FAILURE: kill server .*-\([abc]\)$/\1/p' "$log")"
      rm -f "$log"
      [ -z "$killed" ] || $start "$killed" >/dev/null
    done
  done
done
echo "runs listed in $list"
# shellcheck disable=SC2046 # folder names have no spaces
python3 scripts/ha-probe.py compare $(cat "$list")
