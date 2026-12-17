#!/usr/bin/env bash
set -euo pipefail
umask 077
source "$(dirname "$0")/common.sh"
"$ROOT/scripts/install-tools.sh"

config_digest=$(sha256sum "$ROOT/cluster/kind.yaml" | cut -d ' ' -f 1)
if kind get clusters | grep -Fxq "$CLUSTER"; then
  if [[ ! -f $STATE_DIR/cluster-config.sha256 || $(cat "$STATE_DIR/cluster-config.sha256") != "$config_digest" ]]; then
    echo 'Existing cluster configuration differs. A planned worker cluster migration is required.' >&2
    exit 1
  fi
  for node in "${NODES[@]}"; do
    [[ $(docker inspect -f '{{index .Config.Labels "io.x-k8s.kind.cluster"}}' "$node") == "$CLUSTER" ]]
    docker start "$node" >/dev/null
  done
  [[ -s $KUBECONFIG ]] || kind export kubeconfig --name "$CLUSTER" --kubeconfig "$KUBECONFIG"
else
  if [[ -f $STATE_DIR/cluster-config.sha256 ]]; then
    echo 'Previously provisioned cluster is missing. Recovery requires a new worker identity.' >&2
    exit 1
  fi
  kind create cluster --name "$CLUSTER" --config "$ROOT/cluster/kind.yaml" --kubeconfig "$KUBECONFIG" --wait 0s
  printf '%s\n' "$config_digest" > "$STATE_DIR/cluster-config.sha256"
fi

for attempt in {1..60}; do
  if kube get --raw=/readyz >/dev/null 2>&1; then break; fi
  sleep 2
done
kube get --raw=/readyz
check_context

# Defer changes while any LoadPilot job is pending or running. The laptop timer retries.
if kube get namespace "$NAMESPACE" >/dev/null 2>&1; then
  unfinished=$(kube -n "$NAMESPACE" get jobs -o json | python3 "$ROOT/scripts/unfinished-jobs.py")
  if [[ $unfinished != 0 ]]; then
    echo 'Worker has unfinished jobs. Deferring this deployment.' >&2
    exit 75
  fi
fi

helm upgrade --install cilium "$STATE_DIR/cache/cilium-1.20.4.tgz" \
  --kube-context "kind-$CLUSTER" --namespace kube-system \
  --values "$ROOT/cluster/cilium-values.yaml" --atomic --timeout 8m
kube rollout status daemonset/cilium -n kube-system --timeout=300s
kube wait --for=condition=Ready nodes --all --timeout=300s
"$ROOT/scripts/install-runtime.sh"
kube apply -f "$ROOT/cluster/access.yaml"
"$ROOT/scripts/verify.sh"
"$ROOT/scripts/smoke.sh"
