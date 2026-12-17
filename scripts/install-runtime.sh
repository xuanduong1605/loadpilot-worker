#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/common.sh"
check_context

archive="$STATE_DIR/cache/gvisor-$GVISOR_RELEASE.tar.bz2"
printf '%s  %s\n' 6f6b1a8f0f4665a403238135167d0d990bfaeaff5544abf68f5e0d822b35484a "$archive" | sha256sum -c
staged=$(mktemp -d "$STATE_DIR/cache/gvisor.XXXXXX")
trap 'rm -rf -- "$staged"' EXIT
tar -xjf "$archive" -C "$staged" --no-same-owner
(
  cd "$staged"
  find . -type f -print0 | sort -z | xargs -0 sha256sum
) > "$STATE_DIR/cache/gvisor-files.sha256"

for node in "${NODES[@]}"; do
  config=/etc/containerd/config.toml
  shim=/usr/local/bin/containerd-shim-runsc-v1
  docker exec "$node" grep -q 'default_runtime_name = "runc"' "$config"
  if docker exec "$node" grep -q '^# LoadPilot worker gVisor handler$' "$config"; then
    docker exec "$node" cat "$config" | tail -n "$(wc -l < "$ROOT/cluster/gvisor-containerd.toml")" | cmp - "$ROOT/cluster/gvisor-containerd.toml"
  else
    if docker exec "$node" grep -q 'containerd.runtimes.orderlab-runsc]' "$config"; then
      echo "Unmanaged gVisor handler on $node" >&2
      exit 1
    fi
    docker exec "$node" mkdir -p "$GVISOR_DEST"
    docker cp "$staged/." "$node:$GVISOR_DEST/"
    docker exec "$node" chmod -R a+rX "$GVISOR_DEST"
    docker exec "$node" chmod 0755 "$GVISOR_DEST/runsc" "$GVISOR_DEST/containerd-shim-runsc-v1"
    docker exec "$node" sh -c 'if [ -e "$1" ] || [ -L "$1" ]; then [ "$(readlink "$1")" = "$2" ]; else ln -s "$2" "$1"; fi' sh "$shim" "$GVISOR_DEST/containerd-shim-runsc-v1"
    docker cp "$ROOT/cluster/gvisor-options.toml" "$node:/etc/containerd/orderlab-runsc.toml"
    docker exec "$node" cp "$config" "$config.loadpilot-backup"
    docker exec -i "$node" sh -c 'printf "\n" >> "$1"; cat >> "$1"' sh "$config" < "$ROOT/cluster/gvisor-containerd.toml"
    if ! docker exec "$node" containerd config dump >/dev/null || ! docker exec "$node" systemctl restart containerd; then
      docker exec "$node" cp "$config.loadpilot-backup" "$config"
      docker exec "$node" systemctl restart containerd
      exit 1
    fi
  fi
  docker exec -i -w "$GVISOR_DEST" "$node" sha256sum --check --status < "$STATE_DIR/cache/gvisor-files.sha256"
  docker exec "$node" cat /etc/containerd/orderlab-runsc.toml | cmp - "$ROOT/cluster/gvisor-options.toml"
  docker exec "$node" "$GVISOR_DEST/runsc" --version | grep -F "$GVISOR_RELEASE"
  docker exec "$node" crictl info | python3 -c 'import json,sys; c=json.load(sys.stdin)["config"]["containerd"]; assert c["defaultRuntimeName"]=="runc" and c["runtimes"]["orderlab-runsc"]["runtimeType"]=="io.containerd.runsc.v1"'
  kube label node "$node" orderlab.dev/sandbox=runsc-20261102-0 --overwrite
  docker update --restart=unless-stopped "$node" >/dev/null
done
kube apply -f "$ROOT/cluster/runtime-class.yaml"
kube wait --for=condition=Ready nodes --all --timeout=180s
