# LoadPilot Worker

Provisioning and deployment tools for an isolated, single-node Kubernetes worker that runs k6 load tests for LoadPilot. It is designed to run on a dedicated Linux machine and connect to a separate LoadPilot controller over a private network or SSH relay.

## Architecture

```mermaid
flowchart LR
    C[LoadPilot controller] -->|Authenticated Kubernetes API| R[Private SSH relay]
    R --> K
    subgraph W[Linux worker host]
        K[K3s + containerd] --> J[gVisor-sandboxed k6 Jobs]
        N[Cilium network policies] --- J
    end
    J --> T[Approved test targets]
    G[GitHub main] --> CI[Integration tests]
    CI --> D[Validated deployment branch]
    D -->|Optional automatic updates| K
```

- Native K3s cluster with one managed node and containerd.
- gVisor sandbox for k6 execution Jobs.
- Cilium network policies and a restricted runner namespace with separate service accounts for the controller and workload.
- Kubernetes API firewall that limits access to the host and authorized worker networking.
- Reproducible provisioning with pinned dependencies, verified download checksums, runtime checks, and live allow/deny smoke tests.
- Optional systemd deployment timer that tracks the CI-validated release branch.

## Components

| Component | Pinned version or default |
| --- | --- |
| K3s | `v1.34.13+k3s1` |
| Cilium | `1.20.4` |
| gVisor | `release-20261214.0` |
| k6 | Grafana k6 image pinned by digest |
| Kubernetes API | `https://127.0.0.1:16444` |
| Worker node | `loadpilot-worker` |
| Runner namespace | `loadpilot-catalog-test` |
| RuntimeClass | `orderlab-gvisor` |

The namespace and RuntimeClass names are compatibility defaults for the LoadPilot execution controller. The worker's runtime configuration is under [`cluster/`](cluster/).

## Requirements

- A dedicated Linux x86-64 host. Ubuntu is used for CI and the installation examples.
- Administrator privileges for installing K3s, configuring network policies and firewall rules, and managing systemd services.
- Internet access to retrieve pinned runtime dependencies and container images.
- Network access to the test destinations approved by the controller.

Review the Pod and Service CIDRs in [`cluster/k3s.yaml`](cluster/k3s.yaml) against the host's network before installation. The provisioning scripts use their own K3s data directory and refuse to adopt an existing Kubernetes installation.

## Manual installation

### 1. Install prerequisites

```bash
sudo apt-get update
sudo apt-get install -y git curl ca-certificates openssh-client python3 bzip2 iproute2 iptables conntrack socat
```

### 2. Retrieve a validated revision

The `deployment` branch contains revisions that have passed integration CI. Clone it into a root-owned installation directory:

```bash
sudo git clone --branch deployment \
  https://github.com/xuanduong1605/loadpilot-worker.git /opt/loadpilot-worker
cd /opt/loadpilot-worker
sudo git rev-parse HEAD
```

For an existing installation, review the new revision before updating the checkout. The provisioning scripts run with administrator privileges.

### 3. Provision and verify the worker

```bash
sudo scripts/reconcile.sh
sudo scripts/verify.sh
```

The reconciliation script installs the runtimes, configures containerd and Cilium, starts K3s, applies access and network policies, and runs live smoke tests. Successful verification confirms the managed node, gVisor, Cilium, controller RBAC, Kubernetes API firewall, and allowed/blocked k6 canary behavior.

Inspect the installed worker:

```bash
sudo systemctl status loadpilot-worker-k3s.service
sudo journalctl -u loadpilot-worker-k3s.service -n 100 --no-pager

kube() {
  sudo env K3S_DATA_DIR=/var/lib/loadpilot-worker/k3s \
    /var/lib/loadpilot-worker/bin/k3s kubectl \
    --kubeconfig /var/lib/loadpilot-worker/worker.kubeconfig "$@"
}

kube get nodes
kube get runtimeclass
kube -n kube-system get daemonset cilium
```

## Connect to LoadPilot

The controller needs private access to the worker's Kubernetes API and credentials for the restricted controller ServiceAccount.

### Private SSH relay

The included relay unit creates an outbound SSH connection from the worker to the controller host and exposes the worker API only on the controller's loopback interface. Provision a dedicated SSH account on the controller host with remote forwarding restricted to `127.0.0.1:16444`. Authenticate it with a dedicated key and verify the controller host's SSH key.

Place the configuration on the worker under `/etc/loadpilot-worker/`:

| File | Contents |
| --- | --- |
| `relay.env` | `WORKER_RELAY=worker-relay@controller.example.com` (replace with the controller address) |
| `relay_key` | Dedicated SSH private key, mode `0600` |
| `relay_known_hosts` | Verified SSH host key for the controller |

With the corresponding remote SSH account configured, install and enable the relay:

```bash
sudo install -m 0644 systemd/loadpilot-worker-relay.service /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now loadpilot-worker-relay.service
sudo systemctl status loadpilot-worker-relay.service
```

### Register the worker

Export the cluster CA and request a scoped, short-lived token. Keep both files outside the repository in a private directory:

```bash
umask 077
mkdir -p ~/.local/state/loadpilot-worker-registration
kube config view --raw --minify \
  -o jsonpath='{.clusters[0].cluster.certificate-authority-data}' | base64 -d \
  > ~/.local/state/loadpilot-worker-registration/worker-ca.pem
kube -n loadpilot-catalog-test create token loadpilot-controller --duration=1h \
  > ~/.local/state/loadpilot-worker-registration/worker-token
```

Register the worker in LoadPilot using the API endpoint as seen from the controller (for the included relay, `https://127.0.0.1:16444`), the runner namespace, the CA, and the controller token. Configure the matching execution grant and complete any runtime admission verification required by the controller. Ensure the approved test destinations are reachable from the worker.

The controller can request a new token only for its own ServiceAccount in the runner namespace. Anyone holding a valid controller token can extend access by renewing it. Protect it as a persistent credential.

On a LoadPilot backend with renewal support, set `EXECUTION_WORKER_TOKEN_RENEWAL_ENABLED=true` and restart the backend. Save a fresh one-hour token in the worker settings, then select **Renew token now** and verify the expiry advances. By default the scheduler checks every five minutes and requests another hour when 30 minutes or less remain. If the token expires during an outage, repeat the bootstrap with a fresh token.

## Automatic signed runtime verification (opt-in)

The worker includes a verifier agent, a private synthetic canary, and a systemd timer. The agent uses the official LoadPilot `runtime-probe-tool` from an independently provisioned, checksum-pinned platform artifact. It executes all required probe phases against the actual worker, captures live evidence and publishes a signed receipt using a stable Ed25519 key kept on this host. The controller must implement the [verification API and enrollment contract](docs/runtime-verification.md) before the timer is enabled. Existing worker execution and token-renewal flows are independent.

Reconciliation installs the agent but does not enable its timer. When the controller supports this feature, enroll once with an approved verifier artifact, the local destination grants and a dedicated HTTPS API credential. No per-experiment laptop command is necessary after enrollment. See [setup, API, and maintenance](docs/runtime-verification.md).

## CI and automatic deployment

The [GitHub Actions workflow](.github/workflows/worker.yml) tests changes on a disposable Ubuntu runner, including real execution and network-isolation checks. Successful changes to `main` advance the `deployment` branch. Pull requests are tested without publishing deployment revisions.

Repository maintainers can enable the optional systemd deployment timer after manually validating the worker. The updater fetches the public repository over HTTPS without a deployment key. Existing installations migrate the original GitHub SSH origin automatically. Forks should set the repository URL in [the updater](scripts/pull-deploy.sh) before installation.

### Enable and verify automatic updates

```bash
cd /opt/loadpilot-worker
sudo scripts/install-host.sh
sudo systemctl status loadpilot-worker-deploy.timer
sudo journalctl -u loadpilot-worker-deploy.service -n 100 --no-pager
sudo cat /var/lib/loadpilot-worker/applied-revision
```

The updater fetches the validated branch, defers reconciliation while execution Jobs are unfinished, and records the applied revision after successful reconciliation. The K3s service, relay, and deployment timer start automatically at boot when enabled.

## Repository layout

| Path | Purpose |
| --- | --- |
| [`cluster/`](cluster/) | Cluster networking, access policies, container runtime and smoke-test configuration |
| [`scripts/`](scripts/) | Provisioning, reconciliation, verification, and deployment scripts |
| [`systemd/`](systemd/) | K3s, relay, and deployment units |
| [`.github/workflows/`](.github/workflows/) | CI integration and validated revision publication |

Host configuration, runtime data, and administrative credentials are stored outside the Git checkout under `/etc/loadpilot-worker` and `/var/lib/loadpilot-worker`. Changes to immutable cluster settings require a planned migration to preserve the registered worker identity.
