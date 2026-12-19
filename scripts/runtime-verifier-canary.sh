#!/usr/bin/env bash
set -euo pipefail
umask 077
[[ $EUID == 0 ]]

netns="lpvrfy-$$"
host_veth="lpvh$$"
guest_veth="lpvg$$"
created=false
linked=false
server=

cleanup() {
  if [[ -n $server ]]; then kill "$server" 2>/dev/null || true; wait "$server" 2>/dev/null || true; fi
  if [[ $linked == true ]]; then ip link delete "$host_veth" 2>/dev/null || true; fi
  if [[ $created == true ]]; then ip netns delete "$netns" 2>/dev/null || true; fi
}
trap cleanup EXIT
trap 'exit 0' INT TERM

ip -j -4 route show table all | python3 -c '
import ipaddress, json, sys
fixture = ipaddress.ip_network("198.19.255.0/30")
for route in json.load(sys.stdin):
    dst = route.get("dst", "default")
    if dst != "default" and ipaddress.ip_network(dst, strict=False).overlaps(fixture):
        raise SystemExit("Verifier canary network overlaps an existing route")
'
ip netns add "$netns"
created=true
ip link add "$host_veth" type veth peer name "$guest_veth"
linked=true
ip link set "$guest_veth" netns "$netns"
ip addr add 198.19.255.1/30 dev "$host_veth"
ip link set "$host_veth" up
ip -n "$netns" addr add 198.19.255.2/30 dev "$guest_veth"
ip -n "$netns" link set "$guest_veth" up
ip -n "$netns" link set lo up
ip -n "$netns" route add default via 198.19.255.1
ip netns exec "$netns" runuser -u loadpilot-verifier -- python3 /usr/local/lib/loadpilot-worker/verifier/runtime-verifier-canary.py &
server=$!
wait "$server"
