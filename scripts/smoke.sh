#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/common.sh"
check_context
name="lp-smoke-$(date +%s)-$RANDOM"
canary="$name-canary"
canary_image=docker.io/library/busybox@sha256:5b0da975d434fb4475a57a353c505122dffbe8b066b7414a3a4391e20bc41028

cleanup() {
  kube -n "$NAMESPACE" delete jobs,networkpolicies,configmaps -l "loadpilot.dev/smoke=$name" --ignore-not-found --wait=true --timeout=60s >/dev/null 2>&1 || true
  docker rm -f "$canary" >/dev/null 2>&1 || true
}
trap cleanup EXIT

for node in "${NODES[@]}"; do
  docker exec "$node" crictl pull "$K6_IMAGE"
done
docker run --detach --name "$canary" --network kind --label "loadpilot.dev/smoke=$name" \
  "$canary_image" sh -c 'mkdir -p /www; echo loadpilot-worker-smoke > /www/index.html; exec httpd -f -p 8080 -h /www' >/dev/null
for attempt in {1..20}; do
  if docker exec "$canary" wget -qO- http://127.0.0.1:8080/ | grep -Fxq loadpilot-worker-smoke; then break; fi
  sleep 1
done
docker exec "$canary" wget -qO- http://127.0.0.1:8080/ | grep -Fxq loadpilot-worker-smoke
ip=$(docker inspect -f '{{(index .NetworkSettings.Networks "kind").IPAddress}}' "$canary")
[[ $ip =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]

kube -n "$NAMESPACE" create configmap "$name" --from-file="smoke.js=$ROOT/cluster/smoke-script.js" --dry-run=client -o yaml |
  kube label --local -f - "loadpilot.dev/smoke=$name" -o yaml |
  kube -n "$NAMESPACE" apply -f -
kube -n "$NAMESPACE" apply -f - <<EOF
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: $name
  labels:
    loadpilot.dev/smoke: $name
spec:
  podSelector:
    matchLabels:
      loadpilot.dev/smoke: $name
      loadpilot.dev/phase: allowed
  policyTypes: [Egress]
  egress:
    - to:
        - ipBlock:
            cidr: $ip/32
      ports:
        - protocol: TCP
          port: 8080
EOF

index=0
for node in "${NODES[@]}"; do
  for phase in allowed blocked; do
    index=$((index + 1))
    expect=false
    [[ $phase != allowed ]] || expect=true
    job="$name-$index"
    kube -n "$NAMESPACE" apply -f - <<EOF
apiVersion: batch/v1
kind: Job
metadata:
  name: $job
  labels:
    loadpilot.dev/smoke: $name
spec:
  backoffLimit: 0
  activeDeadlineSeconds: 90
  ttlSecondsAfterFinished: 120
  template:
    metadata:
      labels:
        loadpilot.dev/smoke: $name
        loadpilot.dev/phase: $phase
    spec:
      runtimeClassName: orderlab-gvisor
      serviceAccountName: runner
      automountServiceAccountToken: false
      restartPolicy: Never
      nodeSelector:
        kubernetes.io/hostname: $node
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        fsGroup: 65532
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: k6
          image: $K6_IMAGE
          imagePullPolicy: IfNotPresent
          command: [k6, run, /scripts/smoke.js]
          env:
            - name: SMOKE_URL
              value: http://$ip:8080/
            - name: EXPECT_ALLOWED
              value: '$expect'
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: [ALL]
          resources:
            requests:
              cpu: 100m
              memory: 128Mi
            limits:
              cpu: 500m
              memory: 256Mi
          volumeMounts:
            - name: script
              mountPath: /scripts
              readOnly: true
            - name: temp
              mountPath: /tmp
      volumes:
        - name: script
          configMap:
            name: $name
        - name: temp
          emptyDir:
            sizeLimit: 64Mi
EOF
    if ! kube -n "$NAMESPACE" wait --for=condition=complete "job/$job" --timeout=110s; then
      kube -n "$NAMESPACE" describe "job/$job"
      kube -n "$NAMESPACE" logs "job/$job" || true
      exit 1
    fi
    kube -n "$NAMESPACE" logs "job/$job"
    echo "PASS: $node $phase synthetic canary"
  done
done
cleanup
[[ $(kube -n "$NAMESPACE" get jobs,networkpolicies,configmaps -l "loadpilot.dev/smoke=$name" -o name) == '' ]]
[[ -z $(docker ps -aq --filter "name=^/$canary$") ]]
trap - EXIT
echo 'PASS: synthetic worker resources removed'
