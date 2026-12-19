#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/common.sh"
[[ $EUID == 0 ]]
check_context
name="lp-smoke-$(date +%s)-$RANDOM"
netns="lp-smoke-$$"
host_veth="lph$$"
guest_veth="lpg$$"
canary_ip=192.0.2.10
host_ip=192.0.2.9
fixture_dir=$(mktemp -d "$STATE_DIR/cache/smoke.XXXXXX")
http_pid=
netns_created=false
veth_created=false

cleanup() {
  kube -n "$NAMESPACE" delete jobs,networkpolicies,configmaps -l "loadpilot.dev/smoke=$name" --ignore-not-found --wait=true --timeout=60s >/dev/null 2>&1 || true
  if [[ -n $http_pid ]]; then
    kill "$http_pid" 2>/dev/null || true
    wait "$http_pid" 2>/dev/null || true
  fi
  if [[ $veth_created == true ]]; then
    ip link delete "$host_veth" 2>/dev/null || true
  fi
  if [[ $netns_created == true ]]; then
    ip netns delete "$netns" 2>/dev/null || true
  fi
  rm -rf -- "$fixture_dir"
}
trap cleanup EXIT

# Use an external-to-Kubernetes canary for the same IP-based policy as LoadPilot jobs.
ip -j -4 route show table all | python3 -c '
import ipaddress, json, sys
fixture = ipaddress.ip_network("192.0.2.8/30")
for route in json.load(sys.stdin):
    destination = route.get("dst", "default")
    if destination != "default" and ipaddress.ip_network(destination, strict=False).overlaps(fixture):
        raise SystemExit(f"Canary network overlaps existing route {destination}")
'
ip netns add "$netns"
netns_created=true
ip link add "$host_veth" type veth peer name "$guest_veth"
veth_created=true
ip link set "$guest_veth" netns "$netns"
ip addr add "$host_ip/30" dev "$host_veth"
ip link set "$host_veth" up
ip -n "$netns" addr add "$canary_ip/30" dev "$guest_veth"
ip -n "$netns" link set "$guest_veth" up
ip -n "$netns" link set lo up
ip -n "$netns" route add default via "$host_ip"
printf '%s\n' loadpilot-worker-smoke > "$fixture_dir/index.html"
ip netns exec "$netns" python3 -m http.server 8080 --bind "$canary_ip" --directory "$fixture_dir" > "$fixture_dir/http.log" 2>&1 &
http_pid=$!
for attempt in {1..20}; do
  if curl --noproxy '*' --silent --fail --max-time 2 "http://$canary_ip:8080/" | grep -Fxq loadpilot-worker-smoke; then break; fi
  sleep 1
done
curl --noproxy '*' --silent --fail --max-time 2 "http://$canary_ip:8080/" | grep -Fxq loadpilot-worker-smoke

kube config view --raw --minify -o jsonpath='{.clusters[0].cluster.certificate-authority-data}' | base64 -d > "$fixture_dir/ca.pem"
api_result=0
ip netns exec "$netns" curl --noproxy '*' --silent --show-error --connect-timeout 3 --max-time 5 \
  --cacert "$fixture_dir/ca.pem" --connect-to "127.0.0.1:16444:$host_ip:16444" \
  https://127.0.0.1:16444/readyz -o /dev/null || api_result=$?
if [[ $api_result != 7 && $api_result != 28 ]]; then
  echo "API firewall test failed (curl exit $api_result)" >&2
  exit 1
fi
echo 'PASS: non-worker network cannot reach the Kubernetes API'

k3s crictl --image-endpoint unix:///run/k3s/containerd/containerd.sock pull "$K6_IMAGE"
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
            cidr: $canary_ip/32
      ports:
        - protocol: TCP
          port: 8080
EOF

for phase in allowed blocked; do
  expect=false
  [[ $phase != allowed ]] || expect=true
  job="$name-$phase"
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
      enableServiceLinks: false
      dnsPolicy: None
      dnsConfig:
        nameservers: [127.0.0.1]
      restartPolicy: Never
      nodeSelector:
        kubernetes.io/hostname: $NODE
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
          command: [k6, run, --no-usage-report, /scripts/smoke.js]
          env:
            - name: SMOKE_URL
              value: http://$canary_ip:8080/
            - name: EXPECT_ALLOWED
              value: '$expect'
            - name: TMPDIR
              value: /output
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
              mountPath: /output
      volumes:
        - name: script
          configMap:
            name: $name
        - name: temp
          emptyDir:
            sizeLimit: 64Mi
EOF
  completed=false
  for attempt in {1..55}; do
    conditions=$(kube -n "$NAMESPACE" get "job/$job" -o jsonpath='{range .status.conditions[?(@.status=="True")]}{.type}{" "}{end}')
    if [[ $conditions == *'Complete '* ]]; then
      completed=true
      break
    fi
    if [[ $conditions == *'Failed '* ]]; then break; fi
    sleep 2
  done
  if [[ $completed != true ]]; then
    kube -n "$NAMESPACE" describe "job/$job"
    kube -n "$NAMESPACE" describe pods -l "job-name=$job"
    kube -n "$NAMESPACE" logs "job/$job" || true
    exit 1
  fi
  kube -n "$NAMESPACE" logs "job/$job"
  echo "PASS: $NODE $phase synthetic canary"
done

trap - EXIT
cleanup
remaining=$(kube -n "$NAMESPACE" get jobs,networkpolicies,configmaps -l "loadpilot.dev/smoke=$name" -o name)
[[ -z $remaining ]]
namespaces=$(ip netns list)
if grep -Fqw "$netns" <<< "$namespaces"; then
  echo "Smoke network namespace still exists: $netns" >&2
  exit 1
fi
echo 'PASS: synthetic worker resources removed'
