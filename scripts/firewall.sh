#!/usr/bin/env bash
set -euo pipefail
[[ $EUID == 0 ]]

# Permit local backend relay connections and the single worker's own IPv4 pods.
# Limit only the dedicated K3s API port; do not modify other input rules.
configure_api() {
  local firewall=$1 chain=LP_WORKER_K3S_API
  if ! "$firewall" -w -S "$chain" >/dev/null 2>&1; then
    "$firewall" -w -N "$chain"
  fi
  if ! "$firewall" -w -C "$chain" -i lo -j ACCEPT 2>/dev/null; then
    "$firewall" -w -I "$chain" 1 -i lo -j ACCEPT
  fi
  if [[ $firewall == iptables ]]; then
    for device in 'lxc+' cilium_host cilium_net; do
      if ! "$firewall" -w -C "$chain" -i "$device" -s 10.246.0.0/16 -j ACCEPT 2>/dev/null; then
        "$firewall" -w -I "$chain" 2 -i "$device" -s 10.246.0.0/16 -j ACCEPT
      fi
    done
  fi
  if ! "$firewall" -w -C "$chain" -j REJECT 2>/dev/null; then
    "$firewall" -w -A "$chain" -j REJECT
  fi
  if ! "$firewall" -w -C INPUT -p tcp --dport 16444 -j "$chain" 2>/dev/null; then
    "$firewall" -w -I INPUT 1 -p tcp --dport 16444 -j "$chain"
  fi
}

configure_api iptables
configure_api ip6tables
