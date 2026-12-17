#!/usr/bin/env bash
set -euo pipefail
umask 077
ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
STATE_DIR=/var/lib/loadpilot-worker
CONFIG_DIR=/etc/loadpilot-worker
SERVICE=loadpilot-worker-k3s.service
NODE=loadpilot-worker
NAMESPACE=loadpilot-catalog-test
K3S_RELEASE=v1.34.13+k3s1
GVISOR_RELEASE=release-20261214.0
GVISOR_LABEL=runsc-20261214-0
GVISOR_ROOT=/usr/local/lib/loadpilot-worker/gvisor
GVISOR_DEST="$GVISOR_ROOT/$GVISOR_RELEASE"
K6_IMAGE=docker.io/grafana/k6@sha256:3ddc8b1a33a2c3d8edc6e99b6a762ae36cba08788463458f5e6a7703e14eb77d
export KUBECONFIG="$STATE_DIR/worker.kubeconfig"
export K3S_DATA_DIR="$STATE_DIR/k3s"
export PATH="$STATE_DIR/bin:$PATH"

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

install_if_changed() {
  local source=$1 destination=$2 mode=$3
  if [[ ! -f $destination ]] || ! cmp -s "$source" "$destination"; then
    local temporary
    temporary=$(mktemp "${destination}.XXXXXX")
    install -m "$mode" "$source" "$temporary"
    mv -fT "$temporary" "$destination"
  fi
}

kube() {
  "$STATE_DIR/bin/k3s" kubectl --kubeconfig "$KUBECONFIG" "$@"
}

check_context() {
  local endpoint nodes owner
  endpoint=$(kube config view --minify -o jsonpath='{.clusters[0].cluster.server}')
  nodes=$(kube get nodes -o name)
  owner=$(kube get node "$NODE" -o jsonpath='{.metadata.labels.loadpilot\.dev/managed-by}')
  if [[ $endpoint != https://127.0.0.1:16444 || $nodes != "node/$NODE" || $owner != loadpilot-worker ]]; then
    printf 'Unexpected worker context: endpoint=%s nodes=%s owner=%s\n' "$endpoint" "$nodes" "$owner" >&2
    return 1
  fi
}

require_idle_worker() {
  local unfinished
  unfinished=$(kube -n "$NAMESPACE" get jobs -o json | python3 "$ROOT/scripts/unfinished-jobs.py") || return 1
  if [[ $unfinished != 0 ]]; then
    echo 'Worker has unfinished jobs. Deferring deployment.' >&2
    exit 75
  fi
}
