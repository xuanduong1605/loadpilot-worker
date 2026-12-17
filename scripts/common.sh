#!/usr/bin/env bash
# Shared paths for a single dedicated worker cluster.
set -euo pipefail
ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
STATE_DIR=${WORKER_STATE_DIR:-"$ROOT/.worker-state"}
mkdir -p "$STATE_DIR/bin" "$STATE_DIR/cache"
export PATH="$STATE_DIR/bin:$PATH"
export KUBECONFIG="$STATE_DIR/worker.kubeconfig"
CLUSTER=loadpilot-worker
NAMESPACE=loadpilot-catalog-test
NODES=(loadpilot-worker-control-plane loadpilot-worker-worker)
K6_IMAGE=docker.io/grafana/k6@sha256:3ddc8b1a33a2c3d8edc6e99b6a762ae36cba08788463458f5e6a7703e14eb77d
GVISOR_RELEASE=release-20261102.0
GVISOR_DEST=/opt/loadpilot/gvisor/$GVISOR_RELEASE

download() {
  local url=$1 sha=$2 file=$3
  if [[ ! -f $file ]] || ! printf '%s  %s\n' "$sha" "$file" | sha256sum --check --status; then
    local tmp
    tmp=$(mktemp "$STATE_DIR/cache/download.XXXXXX")
    if ! curl --fail --show-error --silent --location --retry 3 "$url" --output "$tmp" ||
       ! printf '%s  %s\n' "$sha" "$tmp" | sha256sum --check --status; then
      rm -f -- "$tmp"
      echo "Download verification failed: $url" >&2
      return 1
    fi
    mv -- "$tmp" "$file"
  fi
}

kube() {
  kubectl --context "kind-$CLUSTER" "$@"
}

check_context() {
  [[ $(kube config view --minify -o jsonpath='{.clusters[0].cluster.server}') == https://127.0.0.1:16444 ]]
  [[ $(kube config current-context) == "kind-$CLUSTER" ]]
  for node in "${NODES[@]}"; do
    [[ $(kube get node "$node" -o jsonpath='{.metadata.labels.loadpilot\.dev/managed-by}') == loadpilot-worker ]]
  done
}
