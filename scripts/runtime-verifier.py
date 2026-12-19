#!/usr/bin/env python3
"""Worker-side leased execution of the official signed runtime-probe tool."""

import base64
import hashlib
import ipaddress
import json
import os
from pathlib import Path
from datetime import datetime, timezone, timedelta
import queue
import re
import ssl
import subprocess
import tempfile
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid


NAMESPACE = 'loadpilot-catalog-test'
NODE = 'loadpilot-worker'
ORIGIN = 'https://127.0.0.1:16444'
IMAGE = 'docker.io/grafana/k6@sha256:3ddc8b1a33a2c3d8edc6e99b6a762ae36cba08788463458f5e6a7703e14eb77d'
CANARY = {'origin': 'http://198.19.255.2:18092', 'ip': '198.19.255.2',
          'readyPath': '/ready', 'stallPath': '/stall'}
PHASES = ('BASELINE_BEFORE', 'CLOCK', 'ALLOWED', 'BLOCKED', 'TIMEOUT', 'VALID_GUARD',
          'LATE_GUARD', 'EXPIRED_GUARD', 'DEADLINE', 'BASELINE_AFTER')
FAILURE_PHASES = {'LATE_GUARD', 'EXPIRED_GUARD', 'DEADLINE'}
KINDS = {'ConfigMap': ('v1', 'configmaps'), 'NetworkPolicy': ('networking.k8s.io/v1', 'networkpolicies'),
         'Job': ('batch/v1', 'jobs')}
API = '/api/workers/runtime-verification/v1'
MAX_BODY = 2 * 1024 * 1024
MAX_RUN_SECONDS = 720
NAME = re.compile(r'[A-Za-z0-9_-]{1,64}\Z')
SHA256 = re.compile(r'[a-f0-9]{64}\Z')


class Refused(RuntimeError):
    pass


def require(condition, message):
    if not condition:
        raise Refused(message)


def digest(data):
    return hashlib.sha256(data).hexdigest()


def now():
    return datetime.now(timezone.utc)


def instant(value):
    date = datetime.fromisoformat(value.replace('Z', '+00:00'))
    require(date.tzinfo is not None, 'Lease expiry must have a timezone')
    return date


def identifier(value):
    require(isinstance(value, str) and str(uuid.UUID(value)) == value, 'Invalid request identity')
    return value


def strict_json(data):
    def unique(pairs):
        values = {}
        for key, value in pairs:
            require(key not in values, 'Duplicate JSON key')
            values[key] = value
        return values
    def invalid_number(_):
        raise Refused('Invalid JSON number')
    return json.loads(data, object_pairs_hook=unique, parse_constant=invalid_number)


def json_bytes(value):
    return json.dumps(value, separators=(',', ':'), ensure_ascii=False, allow_nan=False).encode()


def read_file(path, maximum=MAX_BODY):
    require(path.is_file() and not path.is_symlink(), 'Expected a private regular file')
    with path.open('rb') as handle:
        data = handle.read(maximum + 1)
    require(0 < len(data) <= maximum, 'Unexpected file size')
    return data


def atomic_json(path, value):
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as handle:
        temporary = Path(handle.name)
        handle.write(json_bytes(value))
        handle.flush()
        os.fsync(handle.fileno())
    os.replace(temporary, path)
    if os.name == 'posix':
        directory = os.open(path.parent, os.O_DIRECTORY)
        try:
            os.fsync(directory)
        finally:
            os.close(directory)


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


class Client:
    def __init__(self, origin, token, ca=None):
        parsed = urllib.parse.urlsplit(origin)
        require(parsed.scheme == 'https' and parsed.hostname and not parsed.username and not parsed.password
                and not parsed.path and not parsed.query and not parsed.fragment, 'Expected a fixed HTTPS origin')
        require(token and not any(ch.isspace() for ch in token), 'Invalid API token')
        self.origin = origin
        self.token = token
        context = ssl.create_default_context(cadata=ca) if ca else ssl.create_default_context()
        self.opener = urllib.request.build_opener(urllib.request.ProxyHandler({}), NoRedirect(),
                                                  urllib.request.HTTPSHandler(context=context))

    def request(self, method, path, data=None, accepted=(200, 201, 204)):
        require(path.startswith('/') and not path.startswith('//'), 'Invalid API path')
        body = None if data is None else json_bytes(data)
        headers = {'Authorization': 'Bearer ' + self.token, 'Accept': 'application/json',
                   'Content-Type': 'application/json'}
        request = urllib.request.Request(self.origin + path, body, headers, method=method)
        try:
            response = self.opener.open(request, timeout=15)
        except urllib.error.HTTPError as error:
            if error.code not in accepted:
                raise Refused(f'API refused {method} (HTTP {error.code})') from None
            response = error
        with response:
            require(response.code in accepted, f'Unexpected API status {response.code}')
            if response.code in (204, 404, 410):
                return None
            raw = response.read(MAX_BODY + 1)
            require(len(raw) <= MAX_BODY, 'API response exceeded limit')
            return strict_json(raw) if raw else None


def validate_review(request, config, ca):
    identifier(request['requestId'])
    require(request['protocolVersion'] == 1 and SHA256.fullmatch(request['profileSha256']), 'Unsupported lease')
    require(instant(request['leaseExpiresAt']) >= now() + timedelta(seconds=MAX_RUN_SECONDS), 'Lease too short')
    review = request['review']
    require(review['executionAvailable'] is False and 600 <= review['maximumEvidenceValiditySeconds'] <= 900,
            'Unexpected review authority or validity')
    canonical = review['sourcePlan']['canonicalJson']
    inputs_canonical = review['inputsCanonicalJson']
    require(digest(canonical.encode()) == review['sourcePlan']['sha256'], 'Review plan checksum differs')
    plan = strict_json(canonical)
    inputs = strict_json(inputs_canonical)
    require(digest(inputs_canonical.encode()) == plan['snapshotSha256'], 'Review inputs checksum differs')
    binding = plan['clusterBinding']
    require(binding['origin'] == ORIGIN and binding['addresses'] == ['127.0.0.1']
            and binding['namespace'] == NAMESPACE and binding['caSha256'] == digest(ca.encode()),
            'Review is not bound to this worker API')
    policy = plan['policy']
    require(policy['namespace'] == NAMESPACE and policy['runtimeClass'] == 'orderlab-gvisor'
            and policy['serviceAccount'] == 'runner' and policy['imageDigest'] == IMAGE,
            'Unexpected runtime policy')
    require(inputs['mode'] == 'SINGLE_RUN' and inputs['target']['id'] == binding['targetId'], 'Invalid reviewed target')
    destination = plan['destination']
    address = ipaddress.ip_address(destination['ip'])
    require(not (address.is_loopback or address.is_link_local or address.is_multicast or address.is_unspecified),
            'Prohibited target address')
    grant = {'targetId': binding['targetId'], 'connectionRevision': binding['connectionRevision'],
             'baseUrl': inputs['target']['baseUrl'], 'destinationIp': destination['ip']}
    require(grant in config['grants'], 'Review is outside local worker grants')
    url = urllib.parse.urlsplit(grant['baseUrl'])
    require(url.scheme in ('http', 'https') and url.hostname == destination['host']
            and (url.port or (443 if url.scheme == 'https' else 80)) == destination['port']
            and not url.username and not url.password and not url.query and not url.fragment,
            'Reviewed origin and destination differ')
    require(destination['ip'] != CANARY['ip'], 'Target overlaps verification canary')
    require(1 <= plan['requiredSourcePolicy']['requestTimeoutMs'] <= 5000
            and 1 <= plan['workerClock']['startupTimeoutSeconds'] <= 60
            and 5 <= plan['job']['spec']['activeDeadlineSeconds'] <= 300, 'Profile exceeds local verifier time budget')
    return plan


def verify_manifest(manifest, request, plan, probe_id, phase, node):
    items = manifest['items']
    require([item['kind'] for item in items] == list(KINDS), 'Unexpected probe resource types')
    name = items[0]['metadata']['name']
    require(re.fullmatch(r'lpp-' + probe_id.replace('-', '')[:16] + r'-[0-9]+-[a-f0-9]{8}', name),
            'Unexpected probe resource name')
    labels = items[0]['metadata']['labels']
    require(labels == {'app.kubernetes.io/name': 'loadpilot-runtime-probe', 'loadpilot.dev/probe': probe_id,
                       'loadpilot.dev/probe-phase': phase.lower(),
                       'loadpilot.dev/probe-node': digest(node['uid'].encode())[:16]}, 'Unexpected probe labels')
    for item in items:
        meta = item['metadata']
        require(item['apiVersion'] == KINDS[item['kind']][0] and meta['name'] == name
                and meta['namespace'] == NAMESPACE and meta['labels'] == labels
                and meta['annotations']['loadpilot.dev/runtime-profile'] == request['profileSha256']
                and meta['annotations']['loadpilot.dev/probe-node-uid'] == node['uid']
                and not meta.get('ownerReferences') and not meta.get('finalizers'), 'Manifest escaped probe identity')
    files, network, job = items
    require(files['immutable'] is True and set(files['data']) == {'entry.js', 'scenario.js', 'options.json'}, 'Unexpected probe inputs')
    spec = network['spec']
    require(spec['podSelector']['matchLabels'] == labels and not spec['podSelector'].get('matchExpressions')
            and set(spec['policyTypes']) == {'Ingress', 'Egress'} and not spec.get('ingress'), 'Unexpected probe network selector')
    destination = plan['destination'] if phase in ('ALLOWED', 'BLOCKED') else {'ip': CANARY['ip'], 'port': 18092}
    egress = spec.get('egress', [])
    if phase in ('ALLOWED', 'BLOCKED', 'BASELINE_BEFORE', 'BASELINE_AFTER', 'TIMEOUT'):
        cidr = str(ipaddress.ip_network(destination['ip']))
        require(len(egress) == 1 and egress[0]['ports'] == [{'port': destination['port'], 'protocol': 'TCP'}]
                and egress[0]['to'] == [{'ipBlock': {'cidr': cidr, 'except': []}}], 'Unexpected probe egress')
    else:
        require(not egress, 'Probe must have no egress')
    spec = job['spec']
    require(set(spec) <= {'activeDeadlineSeconds', 'backoffLimit', 'completions', 'parallelism',
                          'podReplacementPolicy', 'suspend', 'template'}, 'Unexpected probe job fields')
    require(spec['backoffLimit'] == 0 and spec['parallelism'] == spec['completions'] == 1
            and not spec.get('suspend') and 5 <= spec['activeDeadlineSeconds'] <= 300,
            'Unexpected probe job execution bounds')
    template = spec['template']
    require(template['metadata']['labels'] == labels, 'Unexpected probe pod labels')
    pod = template['spec']
    permitted_pod_fields = {'activeDeadlineSeconds', 'affinity', 'automountServiceAccountToken', 'containers',
                            'dnsConfig', 'dnsPolicy', 'enableServiceLinks', 'hostAliases', 'hostIPC',
                            'hostNetwork', 'hostPID', 'nodeSelector', 'restartPolicy', 'runtimeClassName',
                            'securityContext', 'serviceAccountName', 'terminationGracePeriodSeconds', 'volumes'}
    require(all(field in permitted_pod_fields or not value for field, value in pod.items()), 'Unexpected probe pod fields')
    require(pod['runtimeClassName'] == 'orderlab-gvisor' and pod['serviceAccountName'] == 'runner'
            and pod['automountServiceAccountToken'] is False and pod['enableServiceLinks'] is False
            and pod['restartPolicy'] == 'Never' and pod['dnsPolicy'] == 'None'
            and not any(pod.get(field) for field in ('nodeName', 'hostNetwork', 'hostPID', 'hostIPC',
                                                     'initContainers', 'ephemeralContainers', 'imagePullSecrets', 'resourceClaims')),
            'Unexpected probe pod security settings')
    require(pod['affinity']['nodeAffinity']['requiredDuringSchedulingIgnoredDuringExecution']['nodeSelectorTerms'] ==
            [{'matchExpressions': [], 'matchFields': [{'key': 'metadata.name', 'operator': 'In', 'values': [NODE]}]}],
            'Unexpected probe scheduling')
    require(pod['dnsConfig']['nameservers'] == ['127.0.0.1'] and not pod['dnsConfig'].get('searches')
            and not pod['dnsConfig'].get('options'), 'Unexpected probe DNS configuration')
    require(pod['securityContext'] == {'fsGroup': 65532, 'runAsNonRoot': True,
                                      'seccompProfile': {'type': 'RuntimeDefault'},
                                      'supplementalGroups': [], 'sysctls': []}, 'Unexpected probe pod security context')
    require(5 <= pod['activeDeadlineSeconds'] <= spec['activeDeadlineSeconds']
            and 0 <= pod['terminationGracePeriodSeconds'] <= 60 and not pod.get('nodeSelector'),
            'Unexpected probe pod execution bounds')
    for alias in pod.get('hostAliases', []):
        require(alias['ip'] == plan['destination']['ip'] and alias['hostnames'] == [plan['destination']['host']],
                'Unexpected probe host alias')
    require(len(pod['containers']) == 1 and len(pod['volumes']) == 2, 'Unexpected probe containers or volumes')
    volumes = {volume['name']: volume for volume in pod['volumes']}
    require(volumes == {'input': {'name': 'input', 'configMap': {'name': name, 'defaultMode': 292, 'items': []}},
                        'output': {'name': 'output', 'emptyDir': {'sizeLimit': '64Mi'}}}, 'Unexpected probe volume mounts')
    container = pod['containers'][0]
    permitted_container_fields = {'args', 'command', 'env', 'image', 'imagePullPolicy', 'name', 'resources',
                                  'securityContext', 'terminationMessagePath', 'terminationMessagePolicy', 'volumeMounts'}
    require(all(field in permitted_container_fields or not value for field, value in container.items()),
            'Unexpected probe container fields')
    require(container['image'] == IMAGE and container['name'] == 'k6' and container['command'] == ['k6']
            and container['args'] == ['--log-format=raw', '--log-output=' + ('stdout' if phase == 'CLOCK' else 'none'),
                                      'run', '--quiet', '--no-usage-report', '--config', '/input/options.json', '/input/entry.js']
            and not container.get('envFrom') and not container.get('volumeDevices') and not container.get('ports'),
            'Unexpected probe executable')
    require(container['imagePullPolicy'] == 'IfNotPresent'
            and container['terminationMessagePath'] == '/output/loadpilot-probe.json'
            and container['terminationMessagePolicy'] == 'File', 'Unexpected probe runtime configuration')
    require(container['env'] == [{'name': 'K6_NO_COLOR', 'value': 'true'}, {'name': 'K6_ADDRESS', 'value': ''},
                                 {'name': 'TMPDIR', 'value': '/output'}]
            and container['volumeMounts'] == [{'mountPath': '/input', 'name': 'input', 'readOnly': True},
                                               {'mountPath': '/output', 'name': 'output'}], 'Unexpected probe container environment')
    security = container['securityContext']
    require(security['allowPrivilegeEscalation'] is False and security['readOnlyRootFilesystem'] is True
            and security['runAsNonRoot'] is True and security['runAsUser'] == security['runAsGroup'] == 65532
            and security['capabilities'] == {'add': [], 'drop': ['ALL']}
            and security['seccompProfile'] == {'type': 'RuntimeDefault'}
            and not any(value for field, value in security.items() if field not in
                        {'allowPrivilegeEscalation', 'readOnlyRootFilesystem', 'runAsNonRoot', 'runAsUser',
                         'runAsGroup', 'capabilities', 'seccompProfile'}), 'Unexpected probe container security context')
    # Restrict inherited execution resource settings to bounded worker profiles.
    for limits in (container['resources']['requests'], container['resources']['limits']):
        require(set(limits) == {'cpu', 'memory', 'ephemeral-storage'}
                and re.fullmatch(r'[0-9]+m', limits['cpu']) and int(limits['cpu'][:-1]) <= 1000
                and re.fullmatch(r'[0-9]+Mi', limits['memory']) and int(limits['memory'][:-2]) <= 1024
                and limits['ephemeral-storage'] == '64Mi', 'Probe resource budget exceeded')
    return name, labels


def resource_path(kind, name=''):
    api, resource = KINDS[kind]
    prefix = '/api/' if api == 'v1' else '/apis/'
    return f'{prefix}{api}/namespaces/{NAMESPACE}/{resource}' + (f'/{name}' if name else '')


def wait_for(check, seconds, interval=0.3):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        if check():
            return
        time.sleep(interval)
    raise Refused('Timed out waiting for probe state')


class Kubernetes:
    def __init__(self, client):
        self.client = client

    def get(self, kind, name):
        return self.client.request('GET', resource_path(kind, name), accepted=(200, 404))

    def pods(self, name):
        selector = urllib.parse.urlencode({'labelSelector': 'job-name=' + name})
        return self.client.request('GET', f'/api/v1/namespaces/{NAMESPACE}/pods?{selector}')['items']

    def cleanup(self, journal):
        name, labels = journal['name'], journal['labels']
        probe_id = identifier(labels.get('loadpilot.dev/probe'))
        require(re.fullmatch(r'lpp-' + probe_id.replace('-', '')[:16] + r'-[0-9]+-[a-f0-9]{8}', name)
                and labels.get('app.kubernetes.io/name') == 'loadpilot-runtime-probe'
                and set(labels) == {'app.kubernetes.io/name', 'loadpilot.dev/probe', 'loadpilot.dev/probe-phase',
                                    'loadpilot.dev/probe-node'}, 'Invalid cleanup journal')
        for kind in ('Job', 'NetworkPolicy', 'ConfigMap'):
            existing = self.get(kind, name)
            if existing is not None:
                meta = existing['metadata']
                require(all(meta['labels'].get(key) == value for key, value in labels.items()), 'Refusing cleanup of a differently owned resource')
                self.client.request('DELETE', resource_path(kind, name),
                                    {'apiVersion': 'v1', 'kind': 'DeleteOptions', 'propagationPolicy': 'Foreground',
                                     'preconditions': {'uid': meta['uid']}}, accepted=(200, 202, 404))
                wait_for(lambda: self.get(kind, name) is None, 40)
        wait_for(lambda: not self.pods(name), 30)

    def await_phase(self, name, phase, deadline_seconds):
        if phase == 'CLOCK':
            def running():
                return any(status['state'].get('running') for pod in self.pods(name)
                           for status in pod.get('status', {}).get('containerStatuses', []))
            wait_for(running, 35, 0.12)
            return
        expected = 'Failed' if phase in FAILURE_PHASES else 'Complete'

        def finished():
            job = self.get('Job', name)
            require(job is not None, 'Probe Job vanished')
            conditions = {condition['type'] for condition in job.get('status', {}).get('conditions', [])
                          if condition['status'] == 'True'}
            require(not ({'Complete', 'Failed'} & conditions) or expected in conditions, 'Unexpected terminal probe condition')
            return expected in conditions
        wait_for(finished, deadline_seconds + 15 if phase == 'DEADLINE' else 70)


class Verifier:
    def __init__(self, directory, key, jar, classes):
        self.process = subprocess.Popen(['java', '-Dloader.path=' + str(classes), '-Dloader.main=RuntimeVerifierBridge',
                                         '-cp', str(jar), 'org.springframework.boot.loader.launch.PropertiesLauncher',
                                         str(directory), str(key)], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                        stderr=subprocess.DEVNULL, text=True)
        self.replies = queue.Queue()
        def read():
            for line in self.process.stdout:
                self.replies.put(line.rstrip('\r\n'))
            self.replies.put(None)
        threading.Thread(target=read, daemon=True).start()
        try:
            require(self.replies.get(timeout=30) == 'ready', 'Verifier failed to initialize')
        except Exception:
            self.close()
            raise

    def invoke(self, *args):
        self.process.stdin.write('\t'.join(args) + '\n')
        self.process.stdin.flush()
        reply = self.replies.get(timeout=60)
        require(reply is not None, 'Verifier disconnected')
        status, value = reply.split('\t', 1)
        require(status == '0', 'Official verifier rejected ' + args[0])
        return strict_json(base64.b64decode(value, validate=True))

    def close(self):
        self.process.stdin.close()
        try:
            self.process.wait(timeout=5)
        except subprocess.TimeoutExpired:
            self.process.kill()
            self.process.wait()


def execute_phase(verifier, kube, request, plan, probe_id, node, phase, phase_journal):
    manifest = verifier.invoke('prepare', NODE, phase)
    name, labels = verify_manifest(manifest, request, plan, probe_id, phase, node)
    require(all(kube.get(kind, name) is None for kind in KINDS), 'Probe name already exists')
    journal = {'requestId': request['requestId'], 'name': name, 'labels': labels}
    atomic_json(phase_journal, journal)
    try:
        # Kubernetes Pod start timestamps have second-level precision. A Pod
        # submitted in the same second as the prepared plan can otherwise have
        # a recorded startTime earlier than the plan's precise createdAt.
        time.sleep(1.2)
        for item in manifest['items']:
            kube.client.request('POST', resource_path(item['kind']) + '?fieldValidation=Strict', item)
        kube.await_phase(name, phase, manifest['items'][2]['spec']['activeDeadlineSeconds'])
        for attempt in range(3):
            try:
                verifier.invoke('capture', NODE, phase)
                break
            except Refused:
                if attempt == 2:
                    raise Refused('Official verifier rejected capture for ' + phase) from None
                # Allow terminal status/resource versions or live clock log
                # records to settle, without extending the verifier's guard.
                time.sleep(0.15 if phase == 'CLOCK' else 0.3)
        print('Captured ' + phase, flush=True)
    finally:
        kube.cleanup(journal)
        phase_journal.unlink()


def verify_lease(request, config, ca, token, kube, state, jar, classes):
    plan = validate_review(request, config, ca)
    nodes = kube.client.request('GET', '/api/v1/nodes')['items']
    require(len(nodes) == 1 and nodes[0]['metadata']['name'] == NODE, 'Expected one dedicated worker node')
    node = {'name': NODE, 'uid': nodes[0]['metadata']['uid']}
    key = state / 'issuer.pk8'
    require(key.is_file() and not key.is_symlink(), 'Worker signing key is not enrolled')
    public = subprocess.check_output(['openssl', 'pkey', '-inform', 'DER', '-in', str(key), '-pubout', '-outform', 'DER'],
                                     stderr=subprocess.DEVNULL, timeout=10)
    require(len(public) == 44, 'Expected Ed25519 public key')
    probe_id = str(uuid.uuid4())
    validity = now() + timedelta(seconds=min(850, request['review']['maximumEvidenceValiditySeconds'] - 10))
    phase_journal = state / 'active.json'
    deadline = time.monotonic() + MAX_RUN_SECONDS
    with tempfile.TemporaryDirectory(prefix='probe-', dir=os.environ['RUNTIME_DIRECTORY']) as temporary:
        directory = Path(temporary)
        (directory / 'archive').mkdir()
        (directory / 'reports').mkdir()
        scope = {'review': request['review'], 'probeId': probe_id, 'nodes': [node], 'canary': CANARY,
                 'archiveDirectory': str(directory / 'archive'), 'reportDirectory': str(directory / 'reports'),
                 'issuerKeyId': config['issuerKeyId'], 'trustedKeys': {config['issuerKeyId']: base64.b64encode(public).decode()},
                 'cniNamespace': 'kube-system', 'cniDaemonset': 'cilium', 'validUntil': validity.isoformat(),
                 'expectedCurrentSha256': None}
        atomic_json(directory / 'scope.json', scope)
        atomic_json(directory / 'material.json', {'url': ORIGIN, 'ca': ca, 'token': token,
                                               'revision': plan['clusterBinding']['connectionRevision']})
        verifier = Verifier(directory, key, jar, classes)
        try:
            verifier.invoke('begin')
            for phase in PHASES:
                require(time.monotonic() < deadline, 'Verification exceeded local time budget')
                try:
                    execute_phase(verifier, kube, request, plan, probe_id, node, phase, phase_journal)
                except Refused:
                    if phase != 'CLOCK' or phase_journal.exists() or time.monotonic() >= deadline:
                        raise
                    # As in the manual verifier, retry a missed live clock
                    # sample using the same sealed plan only after cleanup.
                    # The original startup deadline remains enforced.
                    print('Retrying live CLOCK capture after verified cleanup', flush=True)
                    execute_phase(verifier, kube, request, plan, probe_id, node, phase, phase_journal)
            published = verifier.invoke('publish')
            require(published['profileSha256'] == request['profileSha256'] and published['verificationId'] == probe_id,
                    'Official receipt identity differs')
            receipt = read_file(directory / 'reports' / (request['profileSha256'] + '.json'), 131072)
            require(digest(receipt) == published['envelopeSha256'], 'Receipt checksum differs')
            require(strict_json(receipt)['keyId'] == config['issuerKeyId'], 'Receipt issuer differs')
            return {'status': 'SUCCEEDED', 'profileSha256': request['profileSha256'],
                    'receiptBase64': base64.b64encode(receipt).decode(), 'receiptSha256': digest(receipt)}
        finally:
            verifier.close()


def run_once(config, backend, kube, ca, token, state, jar, classes):
    active = state / 'active.json'
    leased = state / 'lease.json'
    pending = state / 'pending.json'
    if active.exists():
        kube.cleanup(strict_json(read_file(active)))
        active.unlink()
    if leased.exists() and not pending.exists():
        lease = strict_json(read_file(leased))
        atomic_json(pending, {'requestId': lease['requestId'], 'result': {'status': 'FAILED', 'code': 'INTERRUPTED'}})
    if pending.exists():
        send_result(backend, pending, leased)
    def canary_ready():
        try:
            opener = urllib.request.build_opener(urllib.request.ProxyHandler({}), NoRedirect())
            with opener.open(CANARY['origin'] + CANARY['readyPath'], timeout=2) as response:
                return response.code == 204
        except OSError:
            return False
    wait_for(canary_ready, 10, 0.5)
    request = backend.request('POST', API + '/claim', {'protocolVersion': 1, 'workerId': config['workerId'],
                              'issuerKeyId': config['issuerKeyId'], 'verifierSha256': config['verifierSha256']})
    if request is None:
        return
    request_id = identifier(request['requestId'])
    atomic_json(leased, {'requestId': request_id})
    try:
        result = verify_lease(request, config, ca, token, kube, state, jar, classes)
    except Exception as failure:
        print('Verification failed: ' + (str(failure) if isinstance(failure, Refused) else type(failure).__name__), flush=True)
        require(not active.exists(), 'Probe cleanup is pending; will reconcile before claiming more work')
        result = {'status': 'FAILED', 'code': 'VERIFICATION_FAILED'}
    atomic_json(pending, {'requestId': request_id, 'result': result})
    send_result(backend, pending, leased)


def send_result(backend, pending, leased):
    saved = strict_json(read_file(pending))
    request_id = identifier(saved['requestId'])
    # Result submission must be idempotent by request ID and receipt digest on the backend.
    backend.request('PUT', API + '/leases/' + request_id + '/result', saved['result'], accepted=(200, 204, 410))
    leased.unlink(missing_ok=True)
    pending.unlink()


def main():
    import fcntl

    os.umask(0o077)
    credentials = Path(os.environ['CREDENTIALS_DIRECTORY'])
    state = Path('/var/lib/loadpilot-verifier')
    auth = Path('/run/loadpilot-worker-verifier-auth')
    classes = Path('/usr/local/lib/loadpilot-worker/verifier')
    jar = Path('/etc/loadpilot-verifier/platform.jar')
    config = strict_json(read_file(credentials / 'config.json', 65536))
    require(NAME.fullmatch(config['workerId']) and NAME.fullmatch(config['issuerKeyId'])
            and SHA256.fullmatch(config['verifierSha256']) and config['grants'], 'Invalid verifier enrollment')
    require(jar.is_file() and not jar.is_symlink(), 'Verifier artifact is not installed')
    with jar.open('rb') as artifact:
        require(hashlib.file_digest(artifact, 'sha256').hexdigest() == config['verifierSha256'], 'Verifier artifact checksum differs')
    ca = read_file(auth / 'ca.pem', 65536).decode().strip()
    token = read_file(auth / 'token', 16384).decode().strip()
    backend = Client(config['backendOrigin'], read_file(credentials / 'backend.token', 8192).decode().strip())
    kube = Kubernetes(Client(ORIGIN, token, ca))
    # This lock is also held by the host deployment script; one service invocation at a time.
    with open('/var/lib/loadpilot-verifier-lock/operation.lock', 'r+') as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return
        run_once(config, backend, kube, ca, token, state, jar, classes)


if __name__ == '__main__':
    try:
        main()
    except Exception as failure:
        print('Runtime verification worker: ' + (str(failure) if isinstance(failure, Refused) else type(failure).__name__), flush=True)
        raise SystemExit(1)
