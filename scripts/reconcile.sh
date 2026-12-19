#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/common.sh"
[[ $EUID == 0 ]] || { echo 'Run this K3s installation with sudo.' >&2; exit 1; }

verification_lock=/var/lib/loadpilot-verifier-lock/operation.lock
if [[ -f $verification_lock ]]; then
  [[ ! -L $verification_lock ]]
  # The updater may have already acquired this same open file description.
  if [[ $(readlink /proc/$$/fd/8 2>/dev/null || true) != "$verification_lock" ]]; then
    exec 8<>"$verification_lock"
  fi
  flock -n 8 || exit 75
fi

for command in curl git python3 bzip2 ip iptables ip6tables ss systemctl; do
  command -v "$command" >/dev/null || { echo "Missing host prerequisite: $command" >&2; exit 1; }
done
install -d -m 0700 "$STATE_DIR" "$CONFIG_DIR"
install -d -m 0755 /usr/local/lib/loadpilot-worker

config_digest=$(sha256sum "$ROOT/cluster/k3s.yaml" | cut -d ' ' -f 1)
if [[ -f $STATE_DIR/cluster-config.sha256 ]]; then
  if [[ $(cat "$STATE_DIR/cluster-config.sha256") != "$config_digest" ]]; then
    echo 'Existing cluster configuration differs. Plan the cluster migration before applying it.' >&2
    exit 1
  fi
  if [[ -s $KUBECONFIG ]]; then
    systemctl start "$SERVICE"
    kube get --raw=/readyz >/dev/null
    check_context
    namespace=$(kube get namespace "$NAMESPACE" --ignore-not-found -o name)
    if [[ -n $namespace ]]; then
      require_idle_worker
    fi
  fi
else
  if systemctl is-active --quiet k3s.service k3s-agent.service kubelet.service ||
     [[ -s $KUBECONFIG || -d $STATE_DIR/k3s/server/db || -n $(ss -H -ltn 'sport = :16444') ]]; then
    echo 'An existing Kubernetes installation or listener conflicts with the dedicated worker.' >&2
    exit 1
  fi
fi

runtime_digest=$({ printf '%s\n' "$K3S_RELEASE" "$GVISOR_RELEASE"; cat "$ROOT/cluster/config-v3.toml.tmpl" "$ROOT/cluster/gvisor-options.toml" "$ROOT/systemd/loadpilot-worker-k3s.service"; } | sha256sum | cut -d ' ' -f 1)
"$ROOT/scripts/install-tools.sh"
"$ROOT/scripts/install-runtime.sh"
install_if_changed "$ROOT/cluster/k3s.yaml" "$CONFIG_DIR/k3s.yaml" 0600
install_if_changed "$ROOT/scripts/firewall.sh" /usr/local/lib/loadpilot-worker/firewall.sh 0755
install_if_changed "$ROOT/systemd/loadpilot-worker-k3s.service" "/etc/systemd/system/$SERVICE" 0644
printf '%s\n' "$config_digest" > "$STATE_DIR/cluster-config.sha256"
systemctl daemon-reload
systemctl enable "$SERVICE"
if systemctl is-active --quiet "$SERVICE"; then
  if [[ ! -f $STATE_DIR/runtime-config.sha256 || $(cat "$STATE_DIR/runtime-config.sha256") != "$runtime_digest" ]]; then
    systemctl restart "$SERVICE"
  fi
else
  systemctl start "$SERVICE"
fi
/usr/local/lib/loadpilot-worker/firewall.sh

for attempt in {1..90}; do
  if kube get --raw=/readyz >/dev/null 2>&1 && kube get node "$NODE" >/dev/null 2>&1; then break; fi
  sleep 2
done
kube get --raw=/readyz
check_context
printf '%s\n' "$runtime_digest" > "$STATE_DIR/runtime-config.sha256"

helm upgrade --install cilium "$STATE_DIR/cache/cilium-1.20.4.tgz" \
  --namespace kube-system --values "$ROOT/cluster/cilium-values.yaml" --atomic --timeout 8m
kube rollout status daemonset/cilium -n kube-system --timeout=300s
kube wait --for=condition=Ready "node/$NODE" --timeout=300s
kube label node "$NODE" "orderlab.dev/sandbox=$GVISOR_LABEL" --overwrite
kube apply -f "$ROOT/cluster/runtime-class.yaml"
kube apply -f "$ROOT/cluster/access.yaml"
"$ROOT/scripts/verify.sh"
"$ROOT/scripts/smoke.sh"
"$ROOT/scripts/install-runtime-verifier.sh"
# An existing timer executes the installed updater, not the Git checkout.
if [[ -f /usr/local/lib/loadpilot-worker/pull-deploy.sh ]]; then
  install_if_changed "$ROOT/scripts/pull-deploy.sh" /usr/local/lib/loadpilot-worker/pull-deploy.sh 0755
fi
