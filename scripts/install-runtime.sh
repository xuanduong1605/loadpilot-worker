#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/common.sh"
[[ $EUID == 0 ]]

archive="$STATE_DIR/cache/gvisor-$GVISOR_RELEASE.tar.bz2"
printf '%s  %s\n' b5bd0807826324586e85176de56cecbcd19ef8504fa406f063336c91921c191e "$archive" | sha256sum --check
staged=$(mktemp -d "$STATE_DIR/cache/gvisor.XXXXXX")
trap 'rm -rf -- "$staged"' EXIT
tar -xjf "$archive" -C "$staged" --no-same-owner
(
  cd "$staged"
  find . -type f -print0 | sort -z | xargs -0 sha256sum
) > "$STATE_DIR/cache/gvisor-files.sha256"

install -d -m 0755 "$GVISOR_ROOT" "$GVISOR_DEST"
if [[ ! -f $GVISOR_DEST/runsc ]] || ! (cd "$GVISOR_DEST" && sha256sum --check --status < "$STATE_DIR/cache/gvisor-files.sha256"); then
  cp -a "$staged/." "$GVISOR_DEST/"
fi
chmod -R a+rX "$GVISOR_DEST"
chmod 0755 "$GVISOR_DEST/runsc" "$GVISOR_DEST/containerd-shim-runsc-v1"
(cd "$GVISOR_DEST" && sha256sum --check --status < "$STATE_DIR/cache/gvisor-files.sha256")
if [[ -e $GVISOR_ROOT/current && ! -L $GVISOR_ROOT/current ]]; then
  echo 'Unexpected gVisor current path' >&2
  exit 1
fi
ln -sfn "$GVISOR_DEST" "$GVISOR_ROOT/current"
install -d -m 0700 "$STATE_DIR/k3s/agent/etc/containerd"
install -d -m 0755 "$STATE_DIR/k3s/data/cni" "$STATE_DIR/k3s/agent/etc/cni/net.d"
install_if_changed "$ROOT/cluster/config-v3.toml.tmpl" "$STATE_DIR/k3s/agent/etc/containerd/config-v3.toml.tmpl" 0600
install_if_changed "$ROOT/cluster/gvisor-options.toml" "$CONFIG_DIR/gvisor-options.toml" 0600
"$GVISOR_DEST/runsc" --version | grep -F "$GVISOR_RELEASE"
