#!/usr/bin/env bash
set -euo pipefail
umask 077
[[ $EUID == 0 ]]

# Administrative credentials are used only here, against the fixed local API.
auth=/run/loadpilot-worker-verifier-auth
install -d -m 0750 -o root -g loadpilot-verifier "$auth"
export K3S_DATA_DIR=/var/lib/loadpilot-worker/k3s
kubectl=(/var/lib/loadpilot-worker/bin/k3s kubectl --kubeconfig /var/lib/loadpilot-worker/worker.kubeconfig)
[[ $("${kubectl[@]}" config view --minify -o 'jsonpath={.clusters[0].cluster.server}') == https://127.0.0.1:16444 ]]
[[ $("${kubectl[@]}" get nodes -o name) == node/loadpilot-worker ]]
[[ $("${kubectl[@]}" get node loadpilot-worker -o 'jsonpath={.metadata.labels.loadpilot\.dev/managed-by}') == loadpilot-worker ]]

if [[ -s $auth/token && -s $auth/ca.pem ]] && python3 - "$auth/token" <<'PY'
import base64, json, pathlib, sys, time
try:
    payload = pathlib.Path(sys.argv[1]).read_text().strip().split('.')[1]
    claims = json.loads(base64.urlsafe_b64decode(payload + '=' * (-len(payload) % 4)))
    sys.exit(0 if claims['exp'] > time.time() + 1800 else 1)
except (ValueError, IndexError, KeyError, TypeError):
    sys.exit(1)
PY
then
  exit 0
fi
token=$(mktemp "$auth/token.XXXXXX")
ca=$(mktemp "$auth/ca.XXXXXX")
trap 'rm -f -- "$token" "$ca"' EXIT
"${kubectl[@]}" config view --raw --flatten --minify -o 'jsonpath={.clusters[0].cluster.certificate-authority-data}' | base64 -d > "$ca"
"${kubectl[@]}" -n loadpilot-catalog-test create token loadpilot-controller --duration=1h > "$token"
[[ -s $token && -s $ca ]]
chown root:loadpilot-verifier "$token" "$ca"
chmod 0640 "$token" "$ca"
mv -fT "$ca" "$auth/ca.pem"
mv -fT "$token" "$auth/token"
