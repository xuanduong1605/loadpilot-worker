# Automatic signed runtime verification

The worker runs the same official signed runtime probes used by the existing manual operator procedure. The agent receives a reviewed execution scope from an enrolled controller, runs all ten phases using the dedicated local K3s cluster, and uploads the exact signed envelope. The controller remains responsible for admission and execution authorization. This document specifies the worker interface; the backend and web UI must implement their corresponding parts before automatic verification is available.

## One-time worker enrollment

The optional timer and canary service are installed during normal worker reconciliation. They stay disabled by default. Enrollment requires Java 21 or newer (a JDK for compiling the small bridge), OpenSSL, an official platform verifier artifact supplied by the controller maintainer, and its independently verified SHA-256. The artifact is external to this public repository. The worker verifies its checksum on every verifier invocation; the operator should use a compatible artifact for the controller's deployed plan, probe and receipt versions.

```bash
sudo apt-get install -y openjdk-21-jdk-headless openssl
cd /opt/loadpilot-worker
sudo scripts/enroll-runtime-verifier.sh /path/to/approved/platform.jar <verified-sha256>
```

The command compiles the Java bridge for the pinned verifier, stages the artifact in `/etc/loadpilot-verifier/platform.jar`, and generates an Ed25519 key only if the private key does not already exist. Register the printed Base64 X.509 SPKI public key with the controller under the selected `issuerKeyId`. Protect the private key under `/var/lib/loadpilot-verifier/issuer.pk8`; its public counterpart is the only signing key material sent to the controller.

Create `/etc/loadpilot-verifier/config.json` with the enrolled worker ID, issuer key ID, verified artifact checksum and explicit destination grants. An example (replace all example identifiers, checksum, and addresses):

```json
{
  "backendOrigin": "https://controller.example.com",
  "workerId": "worker-one",
  "issuerKeyId": "worker-one-runtime-v1",
  "verifierSha256": "0000000000000000000000000000000000000000000000000000000000000000",
  "grants": [
    {
      "targetId": "00000000-0000-4000-8000-000000000001",
      "connectionRevision": 1,
      "baseUrl": "http://192.0.2.80:8080",
      "destinationIp": "192.0.2.80"
    }
  ]
}
```

`grants` are exact allowlisted combinations of registered target identity, worker connection revision, reviewed base URL and pinned destination IP. They must be installed locally by the worker operator. A change to an approved destination or connection revision requires updating the grant; normal worker token renewal does not change the connection revision. The current bounded probe implementation accepts a maximum 300-second Job deadline, a 5-second request timeout and a 60-second startup bound. It enforces the existing runtime class, runner ServiceAccount, pinned k6 image and bounded resource settings.

Install a controller-issued, worker-specific bearer credential in `/etc/loadpilot-verifier/backend.token` (root-owned, mode `0600`). The token authorizes only verification-lease polling and result publication for that worker. The backend origin must be HTTPS with a certificate trusted by the host. No HTTP fallback, redirect or proxy forwarding is used. Protect both configuration files with root ownership and mode `0600`.

After enrolling the worker with a compatible backend, start polling:

```bash
sudo systemctl enable --now loadpilot-worker-verifier.timer
sudo systemctl status loadpilot-worker-verifier.timer
sudo journalctl -u loadpilot-worker-verifier.service -n 50 --no-pager
```

The timer invokes one verification attempt at a time every approximately 30 seconds when idle. The separate canary service binds only to a dedicated network namespace at `198.19.255.2:18092`; installation fails closed if that subnet overlaps an existing route. Its `/ready` and `/stall` endpoints exercise the allowed/blocked and timeout phases. The agent's fixed local canary is independent of the registered test application's private route, which still must be reachable.

For maintenance, stop the timer and let any current verification attempt finish before manually changing the cluster. The normal deployment updater holds the same local verification lock and defers during a verification. To disable verification and remove the canary network:

```bash
sudo systemctl disable --now loadpilot-worker-verifier.timer
sudo systemctl stop loadpilot-worker-verifier.service loadpilot-worker-verifier-canary.service
```

Interrupting an in-flight task prevents receipt publication. When restarted, the worker reconciles its owned leftover probe resources before accepting another lease. The stable signer remains enrolled. Key rotation is an explicit maintenance operation, coordinated with the controller's trust registry and expiration of previous receipts.

## Worker/controller API version 1

All endpoints below are HTTPS and use `Authorization: Bearer <worker-specific token>`. The controller must authenticate the token independently of the supplied worker ID and enforce worker/target/project ownership. Request and receipt data have bounded sizes; logs should omit tokens, reviewed script contents and credential material.

### Claim verification work

`POST /api/workers/runtime-verification/v1/claim`

The worker sends:

```json
{
  "protocolVersion": 1,
  "workerId": "worker-one",
  "issuerKeyId": "worker-one-runtime-v1",
  "verifierSha256": "<installed artifact SHA-256>"
}
```

Return `204 No Content` when no work is ready. Return `200 OK` with one lease when an authorized queued request can run:

```json
{
  "protocolVersion": 1,
  "requestId": "<canonical UUID for the lease>",
  "leaseExpiresAt": "<UTC ISO-8601 timestamp at least 12 minutes ahead>",
  "profileSha256": "<canonical runtime profile SHA-256>",
  "review": {
    "sourcePlan": {"canonicalJson": "<exact plan JSON>", "sha256": "<exact plan checksum>"},
    "inputsCanonicalJson": "<exact finalized-input JSON>",
    "executionAvailable": false,
    "maximumEvidenceValiditySeconds": 900
  }
}
```

Use the same `RuntimeProbeScopeApi.Review` object currently exported for the manual `runtime-probe-tool` procedure. Generate it through the existing finalized-snapshot, source-approval and execution-grant validation. `profileSha256` is computed by the backend's existing `SignedRuntimeEvidence.profile`, not supplied by the browser. Match the artifact checksum and worker enrollment before issuing a lease. The agent independently checks the review hashes, worker binding including local CA, target grant, probe identity and manifest restrictions, then invokes the official verifier. The agent requests a receipt validity of up to 850 seconds from verification start, within the lease's reviewed validity bound of 600–900 seconds. Use a 15-minute initial lease for supported profiles. The receipt's exact signed valid-until time governs admission.

The controller must reserve the worker namespace while a lease is running and must not activate another experiment there during the probe sequence. If a regular experiment is already active, defer the lease. Coalesce pending verification by worker and canonical profile. Retry undelivered/failed/expired leases with a new request ID and bounded backoff; do not lease another worker's scope. A claim means the lease is verifying, even while the worker is waiting on a probe phase. No progress endpoint is required for version 1.

### Publish a result

`PUT /api/workers/runtime-verification/v1/leases/{requestId}/result`

Successful verification:

```json
{
  "status": "SUCCEEDED",
  "profileSha256": "<canonical runtime profile SHA-256>",
  "receiptBase64": "<Base64 of exact signed envelope file bytes>",
  "receiptSha256": "<SHA-256 of decoded envelope bytes>"
}
```

Failed verification:

```json
{"status":"FAILED","code":"VERIFICATION_FAILED"}
```

Interrupted attempts use `INTERRUPTED`. The agent never generates a success result from partial captures. On an unsuccessful result or expired lease, the backend records failure and leaves its runtime-admission gate enforced.

Accept a valid result with `200` or `204`. Treat a duplicate of the same result for the same lease as idempotent, since the worker durably stores pending results and retries them after network failures or restart. Reject conflicting results and expired/replaced leases. Return `410` when the lease is permanently no longer accepted so the worker can discard its pending result. Validate the decoded bytes and SHA-256, then verify the signature using the enrolled worker-specific public key, profile, fresh cluster state, node membership, verification identity and receipt lifetime with the existing signed runtime admission implementation. Only then atomically publish the envelope and mark the request successful. Do not allow an expired lease or stale receipt to overwrite a newer receipt. Store the receipt, request ID, issuer, digest, final status and timestamps for auditing. Keep the private signing key, scoped token and administrative kubeconfig on the worker.

## Backend implementation plan

1. Add an enrolled worker verifier record (worker identity, project/target authorization, credential hash, signer ID and public key, approved verifier artifact version). Publish a separately downloadable approved verifier artifact and checksum from release CI. No deployed backend secrets belong in the verifier artifact.
2. Introduce a durable request/lease record keyed by worker and execution profile, and the two API endpoints above. Reuse the existing reviewed-snapshot export, signed receipt validation, runtime admission and worker concurrency checks. Distinguish queued, verifying, succeeded, failed and expired requests.
3. When admission is missing, expired or otherwise requires re-verification, enqueue the exact profile if the authorized actor requests verification. A scheduler refreshes actively used profiles before expiry, reserving an idle worker; allow multiple profiles to queue with fair limits. Avoid renewing during occupied execution windows. Choose lead time based on measured probe duration and receipt expiry, e.g. about five minutes with a 15-minute maximum validity policy. A successful receipt is still subject to normal admission checks at run start. Never bypass admission to make retries work.
4. Register the worker's stable public key in the trust configuration once. Prefer the current supported trusted-key file option and an explicitly validated reload/atomic update, not a process restart or a new trusted public key per receipt. Keep receipt files and trusted keys in separate directories. The upload handler must validate and compare-and-set the profile receipt under concurrency before making it available to admission.
5. Add integration tests covering actual trusted and untrusted signatures, spoofed worker/target, stale or superseded leases, idempotent retry, occupied namespace, receipt expiry, changed cluster identity/worker binding and fail-closed start. Exercise the backend and worker together on a disposable cluster with a compatible verifier before enabling in the live deployment.

## Frontend implementation plan

- On finalized input review, read execution readiness as today. If a verification-capable enrolled worker needs evidence, provide **Verify worker automatically** and optionally initiate it when the user reaches the ready-to-review state. The equivalent backend mutation is scoped to the reviewed snapshot and authorized user. Never send raw scopes, token material or keys from the browser to the laptop.
- Poll the request status and show **Queued**, **Verifying**, **Ready to start**, **Verification failed** or **Expired**. Version 1 can show elapsed time and a status rather than inventing percentage progress. Verify the same snapshot/profile identity when displaying success. Surface the expiry and useful retry reason. Preserve the manual operator download path for unenrolled workers.
- Refresh readiness after successful receipt validation, then enable the existing approval checkbox and Start experiment action. Do not automatically start load tests as a side-effect of verification. Use the same readiness handling for repeat runs; for adaptive and optimization trials the backend must generate and verify each exact single-run profile before that trial is scheduled.
- Test with Playwright: expired receipt → automatic request → verified → run → repeat; failure and retry; concurrent users coalescing work; backend restart during a lease; scope or worker changes while review is open. Display actionable errors for missing enrollment, target route unavailable or insufficient validity.

## Safety and operational boundaries

The agent has no listener accepting arbitrary remote jobs. It polls one fixed HTTPS origin, uses a distinct bearer credential, and cannot accept an arbitrary command, key, kubeconfig, report path or destination from a lease. It runs as an unprivileged host account with a short-lived scoped controller token; the fixed privileged preparation helper issues that token from the local cluster and reuses it only while it has adequate lifetime. Every probe resource is restricted to the dedicated namespace and exact generated names, labels, expected image, runtime class, service account, mounted files, and egress destination. Cleanup uses UID preconditions for owned named resources and waits for their removal before the official publication step. Failure or crash reconciliation blocks further work if ownership or cleanup cannot be established. Transient verifier material is kept in systemd's private runtime directory, and the durable lease/result state and signer are private to the worker user.

The worker deployment pipeline installs the units and verifies the orchestration/bridge in CI. The live end-to-end automatic protocol cannot be exercised until the controller implements the endpoints and supplies a compatible verifier artifact. Existing manually published signed evidence is unaffected.
