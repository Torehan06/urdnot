#!/usr/bin/env bash
# Week 12: rehearse the three-server cluster in Docker, for free.
#   scripts/ha-local.sh up | kill <a|b|c> | start <a|b|c> | down
# Three k3s servers and HAProxy, which stands in for the cloud load balancer
# (same check: port 80 every 2 seconds, out after 2 failures). The site is on
# http://127.0.0.1:8088. Zones, disks and network are not simulated.
set -euo pipefail
cd "$(dirname "$0")/.."
image=rancher/k3s:v1.37.3-k3s1@sha256:80bfd663457d6bab8f12c97a6023bd681ceca2a3e9de8279e995665a33a2b956
lb=haproxy:3.4-alpine@sha256:eb760ad68bff4bef110822057c299adf13919dcf21bcd4883e16516e8c7f9388
state=infra/week12/local/docker
net=urdnot-ha
node() { echo "urdnot-ha-$1"; }

up() {
  mkdir -p "$state"; umask 077
  [ -s "$state/token" ] || openssl rand -hex 24 > "$state/token"
  docker network inspect "$net" >/dev/null 2>&1 || docker network create "$net" >/dev/null
  local port=6551 extra
  for n in a b c; do
    extra=(--server "https://$(node a):6443"); [ "$n" != a ] || extra=(--cluster-init)
    # All three share this machine's one disk, too slow for three etcd logs. Skipping
    # the flush is only acceptable here; the cloud servers keep it.
    docker run -d --restart unless-stopped --name "$(node $n)" --hostname "$(node $n)" --network "$net" --privileged \
      --tmpfs /run --tmpfs /var/run -v "$(node $n):/var/lib/rancher/k3s" \
      -p "127.0.0.1:$port:6443" -e K3S_TOKEN_FILE=/token -v "$PWD/$state/token:/token:ro" \
      -v "$PWD/infra/week12/shared/k3s-config.yaml:/etc/rancher/k3s/config.yaml:ro" \
      "$image" server "${extra[@]}" --tls-san 127.0.0.1 \
      --etcd-arg=unsafe-no-fsync=true >/dev/null
    port=$((port + 1))
    # etcd accepts one new member at a time.
    for _ in $(seq 1 60); do
      docker exec "$(node $n)" kubectl get --raw /readyz >/dev/null 2>&1 && break; sleep 2
    done
  done
  docker exec "$(node a)" cat /etc/rancher/k3s/k3s.yaml | sed 's/:6443/:6551/' > "$state/kubeconfig"
  {
    printf 'defaults\n mode tcp\n timeout connect 2s\n timeout client 60s\n timeout server 60s\n'
    printf 'frontend web\n bind :80\n default_backend nodes\nbackend nodes\n balance roundrobin\n'
    printf ' default-server check inter 2s fall 2 rise 2 on-marked-down shutdown-sessions init-addr last,libc,none resolvers docker\n'
    for n in a b c; do echo " server $n $(node $n):80"; done
    printf 'resolvers docker\n nameserver dns 127.0.0.11:53\n'
  } > "$state/haproxy.cfg"
  chmod 644 "$state/haproxy.cfg"
  docker run -d --name urdnot-ha-lb --network "$net" -p 127.0.0.1:8088:80 \
    -v "$PWD/$state/haproxy.cfg:/usr/local/etc/haproxy/haproxy.cfg:ro" "$lb" >/dev/null
  KUBECONFIG="$state/kubeconfig" kubectl get nodes
}

case "${1:-}" in
  up) up ;;
  kill) docker kill "$(node "${2:?server a, b or c}")" ;;   # like pulling the plug
  start) docker start "$(node "${2:?server a, b or c}")" ;;
  down)
    docker rm -f -v urdnot-ha-lb "$(node a)" "$(node b)" "$(node c)" >/dev/null
    docker volume rm "$(node a)" "$(node b)" "$(node c)" >/dev/null
    docker network rm "$net" >/dev/null ;;
  *) sed -n '3p' "$0"; exit 2 ;;
esac
