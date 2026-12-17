# LoadPilot K3s execution worker

A native, single-node K3s cluster for LoadPilot's Kubernetes-based k6 execution jobs. The VPS backend and test target applications remain separate.

```mermaid
flowchart LR
    G[GitHub main] --> CI[GitHub Actions integration tests]
    CI --> D[Validated deployment branch]
    D -->|Read-only SSH key| L[Ubuntu systemd deployment timer]
    L --> K[Native K3s + Cilium + gVisor]
    V[LoadPilot VPS] -->|Private SSH relay| K
    K --> T[Approved test target]
```

| Component | Pinned version / configuration |
| --- | --- |
| K3s | v1.34.13+k3s1, bundled containerd, one node |
| Cilium | 1.20.4, Kubernetes IPAM, dedicated K3s CNI paths |
| gVisor | release-20261214.0, systrap, `orderlab-gvisor` RuntimeClass |
| k6 | Same image digest as the existing LoadPilot execution policy |
| Worker namespace | `loadpilot-catalog-test` |
| Worker API | TCP `16444`, host firewall permits loopback and local worker pods |

K3s runs as a systemd service on the Ubuntu host. It uses native containerd and requires administrator privileges for the initial installation. The namespace has restricted Pod Security, default-deny NetworkPolicy and separate runner/controller accounts.

## First-time manual deployment

Provision on a Linux x86_64 host with administrator authorization. This installer creates its own K3s data directory and systemd unit and refuses to adopt an existing Kubernetes installation. Review the Pod and Service CIDRs in `cluster/k3s.yaml`; they must be separate from the host's existing networks.

### 1. Install host tools

```bash
sudo -v
sudo apt-get update
sudo apt-get install -y git curl ca-certificates openssh-client python3 bzip2 iproute2 iptables conntrack socat
```

### 2. Set up the private repository key

```bash
sudo install -d -m 0700 /etc/loadpilot-worker
sudo test -f /etc/loadpilot-worker/github_key || sudo ssh-keygen -t ed25519 \
  -N '' -C loadpilot-worker-laptop -f /etc/loadpilot-worker/github_key
sudo cat /etc/loadpilot-worker/github_key.pub
```

Add the public key in this repository's Settings → Deploy keys. Leave write access disabled. Use GitHub's [published Ed25519 host key](https://docs.github.com/en/authentication/keeping-your-account-and-data-secure/githubs-ssh-key-fingerprints) to verify the server:

```bash
printf '%s\n' 'github.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl' |
  sudo tee /etc/loadpilot-worker/github_known_hosts >/dev/null
```

### 3. Retrieve the approved revision

Check that the GitHub Actions worker integration and publication jobs passed. Clone the `deployment` branch into a root-owned bootstrap checkout:

```bash
sudo env GIT_SSH_COMMAND='ssh -F /dev/null -i /etc/loadpilot-worker/github_key -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=yes -o UserKnownHostsFile=/etc/loadpilot-worker/github_known_hosts' \
  git clone --branch deployment git@github.com:xuanduong1605/loadpilot-worker.git /opt/loadpilot-worker
cd /opt/loadpilot-worker
sudo git rev-parse HEAD
```

If this directory already contains an earlier checkout, fetch and inspect the new deployment branch before checking out its commit. Keep the bootstrap checkout root-owned, since its scripts are executed with sudo.

### 4. Install and test K3s

```bash
cd /opt/loadpilot-worker
sudo scripts/reconcile.sh
```

The script downloads checksum-verified K3s, Helm, Cilium and gVisor, configures containerd's gVisor handler, enables the dedicated K3s systemd unit, installs Cilium and the restricted worker namespace, then verifies permissions and executes real k6 allowed/blocked canary requests. A temporary Linux network namespace also checks that the API refuses connections from a non-worker network.

Continue to VPS registration after the script reports `PASS` and removes the synthetic resources. Check the worker service and Kubernetes resources:

```bash
sudo systemctl status loadpilot-worker-k3s.service
sudo scripts/verify.sh

kube() {
  sudo env K3S_DATA_DIR=/var/lib/loadpilot-worker/k3s \
    /var/lib/loadpilot-worker/bin/k3s kubectl \
    --kubeconfig /var/lib/loadpilot-worker/worker.kubeconfig "$@"
}
kube get nodes
kube get runtimeclass
kube -n kube-system get daemonset cilium
```

One node named `loadpilot-worker` must be `Ready`, with active Cilium and the `orderlab-gvisor` RuntimeClass. For startup logs use `sudo journalctl -u loadpilot-worker-k3s.service -n 100 --no-pager`.

### 5. Connect to the VPS and register the worker

Provision a dedicated SSH relay identity and a VPS account restricted to remote forwarding on `127.0.0.1:16444`. The laptop holds the private relay key and the verified VPS host key. The file `/etc/loadpilot-worker/relay.env` contains `WORKER_RELAY=user@host`. The VPS listener must be available before enabling this connection.

The persistent relay is installed and started independently:

```bash
sudo install -m 0644 systemd/loadpilot-worker-relay.service /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now loadpilot-worker-relay.service
sudo systemctl status loadpilot-worker-relay.service
```

Obtain the new public cluster CA and a scoped controller token from the laptop:

```bash
kube config view --raw --minify -o jsonpath='{.clusters[0].cluster.certificate-authority-data}' | base64 -d > ~/loadpilot-worker-ca.pem
kube -n loadpilot-catalog-test create token loadpilot-controller --duration=1h
```

Register the worker in LoadPilot with `https://127.0.0.1:16444`, namespace `loadpilot-catalog-test`, the CA, and the token. Align the VPS execution grant with the new connection revision. The new node identity requires fresh, signed runtime admission evidence for reviewed load profiles. Keep tokens and kubeconfigs private and renew expiring credentials through the approved LoadPilot flow. A target API must be reachable through its explicitly approved destination from the laptop.

## Enable CI/CD after manual validation

```bash
cd /opt/loadpilot-worker
sudo scripts/install-host.sh
sudo systemctl status loadpilot-worker-deploy.timer
sudo journalctl -u loadpilot-worker-deploy.service -n 100 --no-pager
sudo cat /var/lib/loadpilot-worker/applied-revision
```

Pull requests and `main` changes provision native K3s on a disposable GitHub-hosted Ubuntu runner. After successful RBAC, firewall, runtime and allow/deny tests, the publication job fast-forwards `deployment` to the tested commit. The laptop timer fetches this revision with its read-only repository key and defers updates while any execution Jobs are unfinished. Once the update and smoke checks succeed, it records the applied revision. The laptop journal confirms actual deployment.

The K3s service is enabled during manual provisioning and starts after reboot. The optional deployment timer and relay service also start after reboot when enabled. K3s data, credentials, release state and administrative kubeconfig live outside the repository. Changing the immutable cluster configuration requires planned migration to preserve the registered worker identity.
