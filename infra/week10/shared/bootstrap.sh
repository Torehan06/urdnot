#!/bin/bash
# EC2 user data runs on first boot. Compute Engine runs this on every boot.
set -euo pipefail
if systemctl is-enabled --quiet k3s; then
  systemctl start k3s
  exit 0
fi

# Both VM types are x86-64 Ubuntu. On EC2 it may take a moment for the
# Elastic IP to attach and give the instance an outbound route.
version='v1.37.3+k3s1'
download() {
  curl --fail --silent --show-error --location --retry 12 --retry-all-errors \
    --retry-delay 10 --connect-timeout 10 --max-time 180 "$1" -o "$2"
  echo "$3  $2" | sha256sum --check -
}
work="$(mktemp -d)"
cd "$work"
download "https://github.com/k3s-io/k3s/releases/download/$version/k3s" k3s \
  08ff1663d3e1aa392785c3d8928a33b296ccb6753037e00b490ce35a9810ec3c
download "https://raw.githubusercontent.com/k3s-io/k3s/$version/install.sh" install.sh \
  ed01f89fd977bf20ac1516bbebf8370bf3ddbaa55dac8aba610956a4c78cc00b
install -m 0755 k3s /usr/local/bin/k3s
INSTALL_K3S_SKIP_DOWNLOAD=true sh install.sh server --secrets-encryption --write-kubeconfig-mode=600
