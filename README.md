# LoadPilot execution worker

Dedicated infrastructure for LoadPilot's Kubernetes-based k6 execution worker. The LoadPilot backend, target applications and their databases run independently.

## Architecture

```mermaid
flowchart LR
    G[GitHub main] --> CI[GitHub Actions integration tests]
    CI --> D[Validated deployment branch]
    D -->|Read-only SSH deploy key| L[Ubuntu laptop systemd timer]
    L --> K[Dedicated two-node Kubernetes cluster]
    V[LoadPilot backend on VPS] -->|Private SSH relay| K
    K --> T[Approved test target]
```

The laptop runs a dedicated kind cluster with pinned Kubernetes, Cilium and gVisor versions. LoadPilot creates short-lived k6 Jobs as required. The Kubernetes API listens on loopback only. The namespace uses restricted Pod Security, a default-deny NetworkPolicy and separate runner and controller identities.

## CI/CD

The `Worker CI/CD` GitHub Actions workflow runs on pull requests and changes to `main`. It provisions a disposable worker on a GitHub-hosted Ubuntu runner, verifies Kubernetes and Cilium readiness, the active gVisor runtime, controller permissions, and executes real k6 allow/deny checks on both nodes against a disposable HTTP canary. No laptop, VPS or production target credentials are required for CI.

After successful CI on `main`, the publish job advances the `deployment` branch to the tested commit. It only fast-forwards. The laptop polls this branch approximately once a minute, using a read-only GitHub deploy key, and records the applied commit only after a successful reconciliation and smoke test. It defers an update while any execution Jobs are unfinished. GitHub's publish success means a revision is eligible for deployment. The laptop journal and applied revision confirm the actual rollout.

## Local integration test

On a dedicated Linux x86_64 test machine with Docker, curl, Git, Python 3, OpenSSH, bzip2 and standard GNU utilities:

```bash
scripts/reconcile.sh
scripts/verify.sh
```

The first command downloads verified pinned tools into `.worker-state`, creates the worker cluster, installs the network and sandbox runtime, and executes the smoke checks. A kubeconfig is stored only in `.worker-state`. The worker API uses `127.0.0.1:16444`. If a cluster with the same name already exists, use an isolated test host or its managed state directory.

## Ubuntu laptop provisioning

Install the host prerequisites if needed:

```bash
sudo apt-get update
sudo apt-get install -y docker.io git curl ca-certificates openssh-client python3 bzip2
sudo systemctl enable --now docker.service
```

Create `/etc/loadpilot-worker` with mode `0700`. Provision a dedicated SSH key at `/etc/loadpilot-worker/github_key` and add its public key to this repository as a **read-only** deploy key. Install GitHub's independently verified SSH host key(s) in `/etc/loadpilot-worker/github_known_hosts`.

The initial checkout or release files must be obtained from the trusted `deployment` branch after CI succeeds. From that checkout, run:

```bash
sudo scripts/install-host.sh
sudo systemctl status loadpilot-worker-deploy.timer
sudo journalctl -u loadpilot-worker-deploy.service -n 100 --no-pager
sudo cat /var/lib/loadpilot-worker/applied-revision
```

The service owns its checkout and state under `/var/lib/loadpilot-worker`; container restart policies restore the worker nodes after Docker restarts. A failed deployment leaves the last successful revision marker intact and is retried by the timer. Immutable cluster configuration changes require planned migration so the existing Kubernetes CA and worker identity are preserved.

## LoadPilot VPS connection

Provision a separate SSH tunnel identity with a VPS account restricted to the exact remote loopback listener `127.0.0.1:16444`. Put the private key in `/etc/loadpilot-worker/relay_key`, the verified VPS host key in `/etc/loadpilot-worker/relay_known_hosts`, and the SSH account/host in `/etc/loadpilot-worker/relay.env` as `WORKER_RELAY=user@host`.

```bash
sudo systemctl enable --now loadpilot-worker-relay.service
sudo systemctl status loadpilot-worker-relay.service
```

From the backend, connect to `https://127.0.0.1:16444` using the new cluster CA and scoped `loadpilot-controller` credential. The VPS execution grant must match the registered worker connection revision, CA and namespace `loadpilot-catalog-test`. Keep target destinations explicitly approved. LoadPilot's signed runtime evidence and scoped credential lifecycle still apply to each reviewed execution profile.

## Operational checks

```bash
sudo env WORKER_STATE_DIR=/var/lib/loadpilot-worker \
  /var/lib/loadpilot-worker/repository/scripts/verify.sh
sudo journalctl -u loadpilot-worker-relay.service -n 50 --no-pager
```

Kubeconfigs, service-account tokens, private keys, host-specific settings and signed runtime evidence are stored outside Git. The approved destination and backend configuration remain managed by LoadPilot.
