#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/common.sh"

[[ $(uname -s) == Linux && $(uname -m) == x86_64 ]] || { echo 'Linux x86_64 required' >&2; exit 1; }

download https://github.com/kubernetes-sigs/kind/releases/download/v0.30.0/kind-linux-amd64 \
  517ab7fc89ddeed5fa65abf71530d90648d9638ef0c4cde22c2c11f8097b8889 "$STATE_DIR/cache/kind-v0.30.0"
download https://dl.k8s.io/release/v1.34.0/bin/linux/amd64/kubectl \
  cfda68cba5848bc3b6c6135ae2f20ba2c78de20059f68789c090166d6abc3e2c "$STATE_DIR/cache/kubectl-v1.34.0"
download https://get.helm.sh/helm-v3.19.0-linux-amd64.tar.gz \
  a7f81ce08007091b86d8bd696eb4d86b8d0f2e1b9f6c714be62f82f96a594496 "$STATE_DIR/cache/helm-v3.19.0.tar.gz"
install -m 0755 "$STATE_DIR/cache/kind-v0.30.0" "$STATE_DIR/bin/kind"
install -m 0755 "$STATE_DIR/cache/kubectl-v1.34.0" "$STATE_DIR/bin/kubectl"
tar -xzf "$STATE_DIR/cache/helm-v3.19.0.tar.gz" -C "$STATE_DIR/cache" linux-amd64/helm
install -m 0755 "$STATE_DIR/cache/linux-amd64/helm" "$STATE_DIR/bin/helm"

download https://helm.cilium.io/cilium-1.20.4.tgz \
  505abff8385811df1a949776fc42e9f10697989a332acc86d6e8933efcb855ed "$STATE_DIR/cache/cilium-1.20.4.tgz"
download "https://github.com/google/gvisor/releases/download/$GVISOR_RELEASE/gvisor-x86_64.tar.bz2" \
  6f6b1a8f0f4665a403238135167d0d990bfaeaff5544abf68f5e0d822b35484a "$STATE_DIR/cache/gvisor-$GVISOR_RELEASE.tar.bz2"
kind version
kubectl version --client
helm version --short
