#!/usr/bin/env bash
set -euo pipefail
umask 077

state=/var/lib/loadpilot-worker
checkout="$state/repository"
repo=https://github.com/xuanduong1605/loadpilot-worker.git
legacy_repo=git@github.com:xuanduong1605/loadpilot-worker.git
worker=loadpilot-worker-k3s.service
relay=loadpilot-worker-relay.service
export GIT_TERMINAL_PROMPT=0

mkdir -p "$state" "$checkout"
exec 9>"$state/deploy.lock"
flock -n 9 || exit 0
# A probe has short gaps with no Kubernetes Jobs. Do not restart/reconcile the
# cluster during any part of its signed verification sequence.
verification_lock=/var/lib/loadpilot-verifier-lock/operation.lock
if [[ -f $verification_lock ]]; then
  [[ ! -L $verification_lock ]]
  exec 8<>"$verification_lock"
  flock -n 8 || exit 75
fi
if [[ ! -d $checkout/.git ]]; then
  git -C "$checkout" init -q
  git -C "$checkout" remote add origin "$repo"
fi
origin=$(git -C "$checkout" remote get-url origin)
if [[ $origin == "$legacy_repo" ]]; then
  git -C "$checkout" remote set-url origin "$repo"
elif [[ $origin != "$repo" ]]; then
  echo 'Unexpected worker repository origin' >&2
  exit 1
fi
git -C "$checkout" fetch --no-tags origin 'refs/heads/deployment:refs/remotes/origin/deployment'
candidate=$(git -C "$checkout" rev-parse --verify 'refs/remotes/origin/deployment^{commit}')
if [[ -s $state/applied-revision ]]; then
  applied=$(cat "$state/applied-revision")
  if [[ $candidate == "$applied" ]]; then
    systemctl start "$worker"
    echo "Validated revision $applied already applied"
    exit 0
  fi
  git -C "$checkout" merge-base --is-ancestor "$applied" "$candidate"
fi
git -C "$checkout" checkout --quiet --detach "$candidate"

source "$checkout/scripts/common.sh"
if systemctl is-active --quiet "$relay"; then
  require_idle_worker
  trap 'systemctl start "$relay"' EXIT
  systemctl stop "$relay"
  # Catch a submission that raced the first check before the relay closed.
  require_idle_worker
fi
"$checkout/scripts/reconcile.sh"
printf '%s\n' "$candidate" > "$state/applied-revision.tmp"
mv "$state/applied-revision.tmp" "$state/applied-revision"
echo "Applied validated worker revision $candidate"
