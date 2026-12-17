#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/common.sh"

[[ $EUID == 0 && $(uname -s) == Linux && $(uname -m) == x86_64 ]] || { echo 'Root access on Linux x86_64 required' >&2; exit 1; }
install -d -m 0700 "$STATE_DIR" "$STATE_DIR/bin" "$STATE_DIR/cache" "$CONFIG_DIR"

download 'https://github.com/k3s-io/k3s/releases/download/v1.34.13%2Bk3s1/k3s' \
  b9a7c47aab81db66d0253378ddea0d06f8a6dca4dace7a26db3f00fa2f0e3717 "$STATE_DIR/cache/k3s-$K3S_RELEASE"
download https://get.helm.sh/helm-v3.19.0-linux-amd64.tar.gz \
  a7f81ce08007091b86d8bd696eb4d86b8d0f2e1b9f6c714be62f82f96a594496 "$STATE_DIR/cache/helm-v3.19.0.tar.gz"
install_if_changed "$STATE_DIR/cache/k3s-$K3S_RELEASE" "$STATE_DIR/bin/k3s" 0755
tar -xzf "$STATE_DIR/cache/helm-v3.19.0.tar.gz" -C "$STATE_DIR/cache" linux-amd64/helm
install_if_changed "$STATE_DIR/cache/linux-amd64/helm" "$STATE_DIR/bin/helm" 0755

download https://helm.cilium.io/cilium-1.20.4.tgz \
  505abff8385811df1a949776fc42e9f10697989a332acc86d6e8933efcb855ed "$STATE_DIR/cache/cilium-1.20.4.tgz"
download "https://github.com/google/gvisor/releases/download/$GVISOR_RELEASE/gvisor-x86_64.tar.bz2" \
  b5bd0807826324586e85176de56cecbcd19ef8504fa406f063336c91921c191e "$STATE_DIR/cache/gvisor-$GVISOR_RELEASE.tar.bz2"
k3s --version
helm version --short
