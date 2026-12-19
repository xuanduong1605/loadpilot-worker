#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/common.sh"
[[ $EUID == 0 ]]

user=loadpilot-verifier
lib=/usr/local/lib/loadpilot-worker/verifier
if ! id "$user" >/dev/null 2>&1; then
  useradd --system --user-group --home-dir /var/lib/loadpilot-verifier --shell /usr/sbin/nologin "$user"
fi
install -d -m 0755 "$lib"
install -d -m 0700 -o "$user" -g "$user" /var/lib/loadpilot-verifier
install -d -m 0750 -o root -g "$user" /etc/loadpilot-verifier /var/lib/loadpilot-verifier-lock
lock=/var/lib/loadpilot-verifier-lock/operation.lock
if [[ ! -e $lock ]]; then
  install -m 0660 -o root -g "$user" /dev/null "$lock"
fi
[[ -f $lock && ! -L $lock ]]
for name in runtime-verifier.py runtime-verifier-canary.py runtime-verifier-canary.sh runtime-verifier-auth.sh; do
  install_if_changed "$ROOT/scripts/$name" "$lib/$name" 0755
done
install_if_changed "$ROOT/scripts/RuntimeVerifierBridge.java" "$lib/RuntimeVerifierBridge.java" 0644
if [[ -f /etc/loadpilot-verifier/platform.jar && -f $lib/RuntimeVerifierBridge.class ]]; then
  temporary=$(mktemp -d "$lib/bridge.XXXXXX")
  trap 'rm -f -- "$temporary/RuntimeVerifierBridge.class"; rmdir "$temporary"' EXIT
  javac --release 21 -d "$temporary" "$lib/RuntimeVerifierBridge.java"
  install_if_changed "$temporary/RuntimeVerifierBridge.class" "$lib/RuntimeVerifierBridge.class" 0644
fi
for name in loadpilot-worker-verifier.service loadpilot-worker-verifier.timer loadpilot-worker-verifier-canary.service; do
  install_if_changed "$ROOT/systemd/$name" "/etc/systemd/system/$name" 0644
done
systemctl daemon-reload
# Enrollment deliberately enables the timer after the artifact and backend are ready.
