#!/usr/bin/env bash
set -euo pipefail
umask 077

state=/var/lib/loadpilot-worker
checkout="$state/repository"
repo=git@github.com:xuanduong1605/loadpilot-worker.git
worker=loadpilot-worker-k3s.service
relay=loadpilot-worker-relay.service
export GIT_SSH_COMMAND='ssh -F /dev/null -i /etc/loadpilot-worker/github_key -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=yes -o UserKnownHostsFile=/etc/loadpilot-worker/github_known_hosts'

mkdir -p "$state" "$checkout"
exec 9>"$state/deploy.lock"
flock -n 9 || exit 0
if [[ ! -d $checkout/.git ]]; then
  git -C "$checkout" init -q
  git -C "$checkout" remote add origin "$repo"
fi
[[ $(git -C "$checkout" remote get-url origin) == "$repo" ]]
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

unfinished_jobs() {
  K3S_DATA_DIR="$state/k3s" "$state/bin/k3s" kubectl --kubeconfig "$state/worker.kubeconfig" -n loadpilot-catalog-test get jobs -o json |
    python3 "$checkout/scripts/unfinished-jobs.py"
}

if systemctl is-active --quiet "$relay"; then
  if [[ $(unfinished_jobs) != 0 ]]; then
    echo 'Worker has unfinished jobs. Deferring deployment.'
    exit 75
  fi
  trap 'systemctl start "$relay"' EXIT
  systemctl stop "$relay"
  if [[ $(unfinished_jobs) != 0 ]]; then
    echo 'A job started before the relay closed. Deferring deployment.'
    exit 75
  fi
fi
"$checkout/scripts/reconcile.sh"
printf '%s\n' "$candidate" > "$state/applied-revision.tmp"
mv "$state/applied-revision.tmp" "$state/applied-revision"
echo "Applied validated worker revision $candidate"
