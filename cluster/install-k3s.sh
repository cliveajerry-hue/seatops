#!/usr/bin/env bash
# Runs on a node as root. seatops.sh pipes it over SSH, with K3S_TOKEN set on the line before it.
# fetch             download k3s and its installer, and check both hashes
# start N HOSTNAME  start k3s on node N. Node 1 starts the cluster, the others join it
set -euo pipefail

RELEASE='v1.37.4%2Bk3s1'
BINARY_SHA256=ad6b0a993104a25431e33689048daa021c446e0dbe084da22ab3efe4cea65107
INSTALLER_SHA256=ed01f89fd977bf20ac1516bbebf8370bf3ddbaa55dac8aba610956a4c78cc00b
INSTALLER=/usr/local/lib/k3s-install.sh

fetch() { # URL FILE SHA256
  if echo "$3  $2" | sha256sum -c --status 2>/dev/null; then return; fi
  curl -fsSL --retry 5 --retry-all-errors -o "$2.new" "$1"
  echo "$3  $2.new" | sha256sum -c --quiet
  chmod 755 "$2.new"
  mv "$2.new" "$2"
}

main() {
  case $1 in
    fetch)
      fetch "https://github.com/k3s-io/k3s/releases/download/$RELEASE/k3s" /usr/local/bin/k3s "$BINARY_SHA256"
      fetch "https://raw.githubusercontent.com/k3s-io/k3s/$RELEASE/install.sh" "$INSTALLER" "$INSTALLER_SHA256"
      ;;
    start)
      local role="cluster-init: true"
      if [ "$2" != 1 ]; then
        : "${K3S_TOKEN:?a joining node needs the token of node 1}"
        role="server: https://10.0.1.11:6443"
      fi
      mkdir -p /etc/rancher/k3s
      printf '%s\nnode-ip: 10.0.1.1%s\ntls-san: ["%s"]\n' "$role" "$2" "$3" >/etc/rancher/k3s/config.yaml
      INSTALL_K3S_SKIP_DOWNLOAD=true sh "$INSTALLER" server
      systemctl start k3s # the installer skips this when nothing changed
      ;;
  esac
}

# This script arrives on stdin, so nothing it runs may read from there.
main "$@" </dev/null
