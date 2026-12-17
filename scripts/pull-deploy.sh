#!/usr/bin/env bash
set -euo pipefail
umask 077

state=${WORKER_STATE_DIR:-/var/lib/loadpilot-worker}
checkout="$state/repository"
repo=git@github.com:xuanduong1605/loadpilot-worker.git
export WORKER_STATE_DIR="$state"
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
    for node in loadpilot-worker-control-plane loadpilot-worker-worker; do
      [[ $(docker inspect -f '{{index .Config.Labels "io.x-k8s.kind.cluster"}}' "$node") == loadpilot-worker ]]
      if [[ $(docker inspect -f '{{.State.Running}}' "$node") != true ]]; then
        docker start "$node" >/dev/null
      fi
    done
    echo "Validated revision $applied already applied"
    exit 0
  fi
  git -C "$checkout" merge-base --is-ancestor "$applied" "$candidate"
fi
git -C "$checkout" checkout --quiet --detach "$candidate"
relay=loadpilot-worker-relay.service
if systemctl is-active --quiet "$relay"; then
  unfinished_jobs() {
    "$state/bin/kubectl" --kubeconfig "$state/worker.kubeconfig" -n loadpilot-catalog-test get jobs -o json |
      python3 "$checkout/scripts/unfinished-jobs.py"
  }
  if [[ $(unfinished_jobs) != 0 ]]; then
    echo 'Worker has unfinished jobs. Deferring deployment.'
    exit 75
  fi
  # Prevent new remote jobs while reconciling. Existing unfinished jobs defer the update.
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
