#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/common.sh"
check_context
kube get --raw=/readyz
kube wait --for=condition=Ready nodes --all --timeout=120s
kube rollout status daemonset/cilium -n kube-system --timeout=120s
[[ $(kube get runtimeclass orderlab-gvisor -o jsonpath='{.handler}') == orderlab-runsc ]]
[[ $(kube get namespace "$NAMESPACE" -o jsonpath='{.metadata.labels.pod-security\.kubernetes\.io/enforce}') == restricted ]]
[[ $(kube -n "$NAMESPACE" get serviceaccount runner -o jsonpath='{.automountServiceAccountToken}') == false ]]
[[ $(kube -n "$NAMESPACE" get networkpolicy default-deny -o json | python3 -c 'import json,sys; s=json.load(sys.stdin)["spec"]; print(not s.get("ingress") and not s.get("egress") and s["podSelector"]=={} and set(s["policyTypes"])=={"Ingress","Egress"})') == True ]]

controller="system:serviceaccount:$NAMESPACE:loadpilot-controller"
kube auth can-i create jobs --as="$controller" -n "$NAMESPACE" --quiet
kube auth can-i get pods --subresource=log --as="$controller" -n "$NAMESPACE" --quiet
kube auth can-i create networkpolicies --as="$controller" -n "$NAMESPACE" --quiet
if kube auth can-i get secrets --as="$controller" -n "$NAMESPACE" --quiet ||
   kube auth can-i create pods --as="$controller" -n "$NAMESPACE" --quiet ||
   kube auth can-i create jobs --as="$controller" -n default --quiet; then
  echo 'Controller has unexpected permissions' >&2
  exit 1
fi
for node in "${NODES[@]}"; do
  [[ $(kube get node "$node" -o jsonpath='{.metadata.labels.orderlab\.dev/sandbox}') == runsc-20261102-0 ]]
  docker exec "$node" "$GVISOR_DEST/runsc" --version | grep -F "$GVISOR_RELEASE"
done
echo 'PASS: two worker nodes, Cilium, gVisor, restricted namespace and scoped controller access'
