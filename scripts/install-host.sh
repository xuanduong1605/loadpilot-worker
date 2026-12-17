#!/usr/bin/env bash
set -euo pipefail
root=$(cd -- "$(dirname -- "$0")/.." && pwd)
[[ $EUID == 0 ]] || { echo 'Run with sudo on the Ubuntu worker host.' >&2; exit 1; }
[[ $(uname -s) == Linux && $(uname -m) == x86_64 ]] || { echo 'Linux x86_64 required.' >&2; exit 1; }

for command in git curl ssh python3 bzip2 flock ip iptables ip6tables; do
  command -v "$command" >/dev/null || { echo "Install missing host prerequisite: $command" >&2; exit 1; }
done
install -d -m 0700 /etc/loadpilot-worker /var/lib/loadpilot-worker
install -d -m 0755 /usr/local/lib/loadpilot-worker
if [[ ! -s /etc/loadpilot-worker/github_key || ! -s /etc/loadpilot-worker/github_known_hosts ]]; then
  echo 'Provision the read-only GitHub deployment key and verified host key first.' >&2
  exit 1
fi
chmod 0600 /etc/loadpilot-worker/github_key
install -m 0755 "$root/scripts/pull-deploy.sh" /usr/local/lib/loadpilot-worker/pull-deploy.sh
install -m 0644 "$root/systemd/loadpilot-worker-deploy.service" "$root/systemd/loadpilot-worker-deploy.timer" "$root/systemd/loadpilot-worker-relay.service" /etc/systemd/system/
systemctl daemon-reload
systemctl enable --now loadpilot-worker-deploy.timer
systemctl start --no-block loadpilot-worker-deploy.service
if [[ -s /etc/loadpilot-worker/relay.env && -s /etc/loadpilot-worker/relay_key && -s /etc/loadpilot-worker/relay_known_hosts ]]; then
  chmod 0600 /etc/loadpilot-worker/relay_key
  systemctl enable --now loadpilot-worker-relay.service
else
  echo 'Worker deployment timer enabled; VPS relay credentials still need provisioning.'
fi
