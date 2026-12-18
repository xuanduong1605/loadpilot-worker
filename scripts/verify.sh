#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/common.sh"
check_context
systemctl is-active "$SERVICE"
kube get --raw=/readyz
kube wait --for=condition=Ready "node/$NODE" --timeout=120s
kube rollout status daemonset/cilium -n kube-system --timeout=120s
[[ $(kube get runtimeclass orderlab-gvisor -o jsonpath='{.handler}') == orderlab-runsc ]]
[[ $(kube get namespace "$NAMESPACE" -o jsonpath='{.metadata.labels.pod-security\.kubernetes\.io/enforce}') == restricted ]]
[[ $(kube -n "$NAMESPACE" get serviceaccount runner -o jsonpath='{.automountServiceAccountToken}') == false ]]
kube -n "$NAMESPACE" get networkpolicy default-deny -o json | python3 -c '
import json, sys
spec = json.load(sys.stdin)["spec"]
assert not spec.get("ingress") and not spec.get("egress")
assert spec["podSelector"] == {} and set(spec["policyTypes"]) == {"Ingress", "Egress"}
'

controller="system:serviceaccount:$NAMESPACE:loadpilot-controller"
kube auth can-i create jobs --as="$controller" -n "$NAMESPACE" --quiet
kube auth can-i get pods --subresource=log --as="$controller" -n "$NAMESPACE" --quiet
kube auth can-i create networkpolicies --as="$controller" -n "$NAMESPACE" --quiet
# Exercise the real TokenRequest without printing or storing the credential.
kube -n "$NAMESPACE" --as="$controller" create token loadpilot-controller --duration=1h >/dev/null
for account in runner default; do
  decision=$(kube auth can-i create "serviceaccounts/$account" --subresource=token --as="$controller" -n "$NAMESPACE") || true
  if [[ $decision != no ]]; then
    echo "Expected token creation for $account to be denied" >&2
    exit 1
  fi
done
echo 'PASS: controller can renew its own token and cannot mint runner or default tokens'
if kube auth can-i get secrets --as="$controller" -n "$NAMESPACE" --quiet ||
   kube auth can-i create pods --as="$controller" -n "$NAMESPACE" --quiet ||
   kube auth can-i create jobs --as="$controller" -n default --quiet; then
  echo 'Controller has unexpected permissions' >&2
  exit 1
fi
[[ $(kube get node "$NODE" -o jsonpath='{.metadata.labels.orderlab\.dev/sandbox}') == "$GVISOR_LABEL" ]]
"$GVISOR_DEST/runsc" --version | grep -F "$GVISOR_RELEASE"
k3s crictl --runtime-endpoint unix:///run/k3s/containerd/containerd.sock info | python3 -c '
import json, sys
runtime = json.load(sys.stdin)["config"]["containerd"]
assert runtime["defaultRuntimeName"] == "runc"
assert runtime["runtimes"]["orderlab-runsc"]["runtimeType"] == "io.containerd.runsc.v1"
'
iptables -w -C INPUT -p tcp --dport 16444 -j LP_WORKER_K3S_API
ip6tables -w -C INPUT -p tcp --dport 16444 -j LP_WORKER_K3S_API
echo 'PASS: single K3s node, Cilium, gVisor, API firewall and scoped controller access'
