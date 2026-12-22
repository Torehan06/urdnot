#!/usr/bin/env bash
# Week 12: run the three Google Cloud servers made by infra/week12/gcp.
#   scripts/ha-gcp.sh up            start k3s on all three and open the tunnels
#   scripts/ha-gcp.sh image <ref>   copy a local linux/amd64 image to all three
#   scripts/ha-gcp.sh kill <a|b|c>  cut the power, no clean shutdown
#   scripts/ha-gcp.sh start <a|b|c> switch it on again and reopen the tunnels
# Needs PROJECT, and ZONE_PREFIX if not europe-west3. SSH uses KEY (~/.ssh/id_ed25519).
set -euo pipefail
pids=()
cd "$(dirname "$0")/.."
: "${PROJECT:?Google Cloud project}"
region="${ZONE_PREFIX:-europe-west3}" key="${KEY:-$HOME/.ssh/id_ed25519}"
state=infra/week12/local/gcp
mkdir -p "$state"; umask 077
export CLOUDSDK_CORE_DISABLE_PROMPTS=1

cloud() { gcloud compute instances "$1" "urdnot-ha-$2" --project "$PROJECT" --zone "$region-$2" "${@:3}" </dev/null; }
address() { cloud describe "$1" --format "value(networkInterfaces[0].$2)"; }
public() { address "$1" 'accessConfigs[0].natIP'; }

# Trust only the host key that the server itself printed on its console.
hostkey() {
  local k
  for _ in $(seq 1 24); do
    k="$(cloud get-serial-port-output "$1" 2>/dev/null | tr -d '\r' |
      sed -n '/BEGIN SSH HOST KEY KEYS/,/END SSH HOST KEY KEYS/p' | grep -o 'ssh-ed25519 [A-Za-z0-9+/=]*' | tail -1)" || true
    [ -z "$k" ] || { echo "urdnot-ha-$1 $k" > "$state/known_hosts.$1"; return; }
    sleep 5
  done
  echo "no host key on the console of urdnot-ha-$1" >&2; return 1
}
remote() { # server, command...
  local n="$1"; shift
  ssh -i "$key" -o IdentitiesOnly=yes -o ConnectTimeout=6 -o StrictHostKeyChecking=yes \
    -o UserKnownHostsFile="$state/known_hosts.$n" -o HostKeyAlias="urdnot-ha-$n" \
    -o ServerAliveInterval=5 -o ServerAliveCountMax=3 "ubuntu@$(cat "$state/ip.$n")" "$@"
}
tunnel() { # each server's Kubernetes API on its own local port: a 6551, b 6552, c 6553
  local n="$1" port
  case "$n" in a) port=6551 ;; b) port=6552 ;; c) port=6553 ;; esac
  [ ! -s "$state/tunnel.$n" ] || kill "$(cat "$state/tunnel.$n")" 2>/dev/null || true
  ssh -N -i "$key" -o IdentitiesOnly=yes -o ExitOnForwardFailure=yes -o StrictHostKeyChecking=yes \
    -o UserKnownHostsFile="$state/known_hosts.$n" -o HostKeyAlias="urdnot-ha-$n" \
    -o ServerAliveInterval=5 -o ServerAliveCountMax=3 \
    -L "127.0.0.1:$port:127.0.0.1:6443" "ubuntu@$(cat "$state/ip.$n")" </dev/null >/dev/null 2>&1 &
  echo $! > "$state/tunnel.$n"
}
launch() { # server, extra k3s arguments
  # Without --node-name k3s uses Google's full host name, which can exceed the 63
  # characters a Kubernetes label allows. The server then never registers.
  remote "$1" 'sudo mkdir -p /etc/rancher/k3s && sudo tee /etc/rancher/k3s/config.yaml >/dev/null' < infra/week12/shared/k3s-config.yaml
  remote "$1" 'sudo sh -c "umask 077; cat > /etc/rancher/k3s/token"' < "$state/token"
  remote "$1" "sudo env INSTALL_K3S_SKIP_DOWNLOAD=true INSTALL_K3S_EXEC='server --node-name urdnot-ha-$1 --token-file /etc/rancher/k3s/token --tls-san 127.0.0.1 --node-ip $(address "$1" networkIP) $2' /opt/urdnot/install.sh" >/dev/null
}

case "${1:-}" in
  up)
    [ -s "$state/token" ] || openssl rand -hex 24 > "$state/token"
    for n in a b c; do (public "$n" > "$state/ip.$n"; hostkey "$n"
      for _ in $(seq 1 40); do remote "$n" test -x /opt/urdnot/install.sh 2>/dev/null && exit 0; sleep 3; done
      echo "k3s was not installed on urdnot-ha-$n" >&2; exit 1) & pids+=($!); done
    for p in "${pids[@]}"; do wait "$p"; done
    first="$(address a networkIP)"
    launch a --cluster-init
    # etcd accepts one new member at a time.
    for n in b c; do launch "$n" "--server https://$first:6443"; done
    remote a sudo cat /etc/rancher/k3s/k3s.yaml | sed 's/:6443/:6551/' > "$state/kubeconfig"
    for n in a b c; do tunnel "$n"; done
    for _ in $(seq 1 30); do
      [ "$(KUBECONFIG="$state/kubeconfig" kubectl get nodes --no-headers 2>/dev/null | wc -l)" -ge 3 ] && break; sleep 2
    done
    KUBECONFIG="$state/kubeconfig" kubectl wait --for=condition=Ready node --all --timeout=90s ;;
  image)
    docker save --platform linux/amd64 "${2:?image}" | gzip > "$state/image.tgz"
    for n in a b c; do remote "$n" 'gunzip | sudo k3s ctr -n k8s.io images import -' < "$state/image.tgz" & done; wait ;;
  kill)
    remote "${2:?server a, b or c}" 'sudo sh -c "echo 1 > /proc/sys/kernel/sysrq; (sleep 1; echo o > /proc/sysrq-trigger) >/dev/null 2>&1 &"' ;;
  start)
    n="${2:?server a, b or c}"
    cloud start "$n" >/dev/null
    public "$n" > "$state/ip.$n" # a stopped server gets a new public address
    for _ in $(seq 1 30); do remote "$n" true 2>/dev/null && break; sleep 3; done
    tunnel "$n" ;;
  *) sed -n '3,6p' "$0"; exit 2 ;;
esac
