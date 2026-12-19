import copy
from datetime import timedelta
import importlib.util
import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import Mock, patch
import uuid


spec = importlib.util.spec_from_file_location('verifier', Path(__file__).parents[1] / 'scripts/runtime-verifier.py')
v = importlib.util.module_from_spec(spec)
spec.loader.exec_module(v)


class RuntimeVerifierTests(unittest.TestCase):
    def setUp(self):
        self.ca = 'test worker CA'
        self.grant = {'targetId': str(uuid.uuid4()), 'connectionRevision': 1,
                      'baseUrl': 'http://192.0.2.80:8080', 'destinationIp': '192.0.2.80'}
        self.config = {'grants': [self.grant]}
        self.inputs = {'mode': 'SINGLE_RUN', 'target': {'id': self.grant['targetId'], 'baseUrl': self.grant['baseUrl']}}
        self.plan = {'clusterBinding': {'origin': v.ORIGIN, 'addresses': ['127.0.0.1'], 'namespace': v.NAMESPACE,
                                        'caSha256': v.digest(self.ca.encode()), 'targetId': self.grant['targetId'],
                                        'connectionRevision': 1},
                     'policy': {'namespace': v.NAMESPACE, 'runtimeClass': 'orderlab-gvisor',
                                'serviceAccount': 'runner', 'imageDigest': v.IMAGE},
                     'destination': {'host': '192.0.2.80', 'ip': '192.0.2.80', 'port': 8080},
                     'requiredSourcePolicy': {'requestTimeoutMs': 2000}, 'workerClock': {'startupTimeoutSeconds': 45},
                     'job': {'spec': {'activeDeadlineSeconds': 85}}}
        self.request = {'requestId': str(uuid.uuid4()), 'protocolVersion': 1,
                        'profileSha256': 'a' * 64, 'leaseExpiresAt': (v.now() + timedelta(minutes=20)).isoformat()}
        self.refresh_review()
        self.probe_id = str(uuid.uuid4())
        self.node = {'name': v.NODE, 'uid': str(uuid.uuid4())}

    def refresh_review(self):
        canonical_inputs = json.dumps(self.inputs)
        self.plan['snapshotSha256'] = v.digest(canonical_inputs.encode())
        canonical_plan = json.dumps(self.plan)
        self.request['review'] = {'sourcePlan': {'canonicalJson': canonical_plan, 'sha256': v.digest(canonical_plan.encode())},
                                  'inputsCanonicalJson': canonical_inputs, 'executionAvailable': False,
                                  'maximumEvidenceValiditySeconds': 900}

    def test_valid_lease_and_binding(self):
        self.assertEqual(v.validate_review(self.request, self.config, self.ca), self.plan)

    def test_foreign_target_and_rehashed_plan_refused(self):
        self.inputs['target']['baseUrl'] = 'http://192.0.2.81:8080'
        self.plan['destination'].update(ip='192.0.2.81', host='192.0.2.81')
        self.refresh_review()
        with self.assertRaisesRegex(v.Refused, 'outside local worker grants'):
            v.validate_review(self.request, self.config, self.ca)

    def test_changed_worker_authority_refused(self):
        self.plan['clusterBinding']['origin'] = 'https://example.test:16444'
        self.refresh_review()
        with self.assertRaisesRegex(v.Refused, 'not bound'):
            v.validate_review(self.request, self.config, self.ca)

    def test_changed_scope_hash_or_expired_lease_refused(self):
        self.request['review']['sourcePlan']['sha256'] = '0' * 64
        with self.assertRaisesRegex(v.Refused, 'checksum'):
            v.validate_review(self.request, self.config, self.ca)
        self.refresh_review()
        self.request['leaseExpiresAt'] = (v.now() + timedelta(seconds=60)).isoformat()
        with self.assertRaisesRegex(v.Refused, 'Lease too short'):
            v.validate_review(self.request, self.config, self.ca)

    def manifest(self, phase='ALLOWED'):
        name = f'lpp-{self.probe_id.replace("-", "")[:16]}-1-01234567'
        labels = {'app.kubernetes.io/name': 'loadpilot-runtime-probe', 'loadpilot.dev/probe': self.probe_id,
                  'loadpilot.dev/probe-phase': phase.lower(), 'loadpilot.dev/probe-node': v.digest(self.node['uid'].encode())[:16]}
        meta = {'name': name, 'namespace': v.NAMESPACE, 'labels': labels,
                'annotations': {'loadpilot.dev/runtime-profile': self.request['profileSha256'],
                                'loadpilot.dev/probe-node-uid': self.node['uid']}}
        egress = [{'ports': [{'port': 8080, 'protocol': 'TCP'}], 'to': [{'ipBlock': {'cidr': '192.0.2.80/32', 'except': []}}]}]
        container = {'name': 'k6', 'image': v.IMAGE, 'imagePullPolicy': 'IfNotPresent', 'command': ['k6'],
                     'args': ['--log-format=raw', '--log-output=none', 'run', '--quiet', '--no-usage-report',
                              '--config', '/input/options.json', '/input/entry.js'],
                     'env': [{'name': 'K6_NO_COLOR', 'value': 'true'}, {'name': 'K6_ADDRESS', 'value': ''},
                             {'name': 'TMPDIR', 'value': '/output'}],
                     'terminationMessagePath': '/output/loadpilot-probe.json', 'terminationMessagePolicy': 'File',
                     'volumeMounts': [{'mountPath': '/input', 'name': 'input', 'readOnly': True},
                                      {'mountPath': '/output', 'name': 'output'}],
                     'securityContext': {'allowPrivilegeEscalation': False, 'readOnlyRootFilesystem': True,
                                         'runAsNonRoot': True, 'runAsUser': 65532, 'runAsGroup': 65532,
                                         'capabilities': {'add': [], 'drop': ['ALL']}, 'seccompProfile': {'type': 'RuntimeDefault'}},
                     'resources': {key: {'cpu': '250m', 'memory': '256Mi', 'ephemeral-storage': '64Mi'}
                                   for key in ('requests', 'limits')}}
        pod = {'runtimeClassName': 'orderlab-gvisor', 'serviceAccountName': 'runner', 'restartPolicy': 'Never',
               'automountServiceAccountToken': False, 'enableServiceLinks': False, 'dnsPolicy': 'None',
               'dnsConfig': {'nameservers': ['127.0.0.1']}, 'activeDeadlineSeconds': 75, 'terminationGracePeriodSeconds': 10,
               'affinity': {'nodeAffinity': {'requiredDuringSchedulingIgnoredDuringExecution': {'nodeSelectorTerms': [
                   {'matchExpressions': [], 'matchFields': [{'key': 'metadata.name', 'operator': 'In', 'values': [v.NODE]}]}]}}},
               'securityContext': {'fsGroup': 65532, 'runAsNonRoot': True, 'seccompProfile': {'type': 'RuntimeDefault'},
                                   'supplementalGroups': [], 'sysctls': []},
               'containers': [container], 'volumes': [{'name': 'input', 'configMap': {'name': name, 'defaultMode': 292, 'items': []}},
                                                     {'name': 'output', 'emptyDir': {'sizeLimit': '64Mi'}}]}
        items = [{'apiVersion': 'v1', 'kind': 'ConfigMap', 'metadata': copy.deepcopy(meta), 'immutable': True,
                  'data': {'entry.js': 'fixture', 'scenario.js': 'fixture', 'options.json': '{}'}},
                 {'apiVersion': 'networking.k8s.io/v1', 'kind': 'NetworkPolicy', 'metadata': copy.deepcopy(meta),
                  'spec': {'podSelector': {'matchLabels': labels}, 'policyTypes': ['Ingress', 'Egress'], 'egress': egress}},
                 {'apiVersion': 'batch/v1', 'kind': 'Job', 'metadata': copy.deepcopy(meta),
                  'spec': {'backoffLimit': 0, 'parallelism': 1, 'completions': 1, 'activeDeadlineSeconds': 85,
                           'template': {'metadata': {'labels': labels}, 'spec': pod}}}]
        return {'items': items}

    def verify(self, manifest):
        return v.verify_manifest(manifest, self.request, self.plan, self.probe_id, 'ALLOWED', self.node)

    def test_manifest_authorized(self):
        name, labels = self.verify(self.manifest())
        self.assertTrue(name.startswith('lpp-'))
        self.assertEqual(labels['loadpilot.dev/probe'], self.probe_id)

    def test_refuses_foreign_namespace_and_widened_egress(self):
        manifest = self.manifest()
        manifest['items'][0]['metadata']['namespace'] = 'default'
        with self.assertRaises(v.Refused):
            self.verify(manifest)
        manifest = self.manifest()
        manifest['items'][1]['spec']['egress'][0]['to'][0]['ipBlock']['cidr'] = '0.0.0.0/0'
        with self.assertRaises(v.Refused):
            self.verify(manifest)

    def test_refuses_inherited_unapproved_pod_fields(self):
        for field, value in [('lifecycle', {'postStart': {'exec': {'command': ['sh']}}}),
                             ('envFrom', [{'secretRef': {'name': 'secret'}}])]:
            with self.subTest(field=field):
                manifest = self.manifest()
                manifest['items'][2]['spec']['template']['spec']['containers'][0][field] = value
                with self.assertRaises(v.Refused):
                    self.verify(manifest)

    def test_cleanup_refuses_foreign_object(self):
        name, labels = self.verify(self.manifest())
        client = Mock()
        client.request.return_value = {'metadata': {'uid': str(uuid.uuid4()), 'labels': {'foreign': 'true'}}}
        with self.assertRaisesRegex(v.Refused, 'differently owned'):
            v.Kubernetes(client).cleanup({'name': name, 'labels': labels})
        self.assertEqual(client.request.call_count, 1)

    def test_cleanup_uses_uid_precondition(self):
        name, labels = self.verify(self.manifest())
        client = Mock()
        uid = str(uuid.uuid4())
        client.request.side_effect = [{'metadata': {'uid': uid, 'labels': labels}}, None, None, None, None, {'items': []}]
        v.Kubernetes(client).cleanup({'name': name, 'labels': labels})
        self.assertEqual(client.request.call_args_list[1].args[2]['preconditions'], {'uid': uid})

    def test_pending_result_survives_api_failure_and_retries(self):
        with tempfile.TemporaryDirectory() as directory:
            pending = Path(directory) / 'pending.json'
            leased = Path(directory) / 'lease.json'
            saved = {'requestId': self.request['requestId'], 'result': {'status': 'SUCCEEDED', 'receiptSha256': 'b' * 64}}
            pending.write_text(json.dumps(saved))
            leased.write_text(json.dumps({'requestId': self.request['requestId']}))
            backend = Mock()
            backend.request.side_effect = [OSError('offline'), None]
            with self.assertRaises(OSError):
                v.send_result(backend, pending, leased)
            self.assertTrue(pending.exists())
            v.send_result(backend, pending, leased)
            self.assertFalse(pending.exists())
            self.assertFalse(leased.exists())
            self.assertEqual(backend.request.call_args_list[0], backend.request.call_args_list[1])

    def test_rejects_redirect_and_duplicate_json(self):
        self.assertIsNone(v.NoRedirect().redirect_request(None, None, 302, '', {}, 'https://other.test/'))
        with self.assertRaises(v.Refused):
            v.Client('http://example.test', 'fixture-token')
        with self.assertRaises(v.Refused):
            v.strict_json('{"profile":1,"profile":2}')

    def test_lease_runs_all_phases_and_only_then_publishes(self):
        self.config['issuerKeyId'] = 'test-issuer'
        with tempfile.TemporaryDirectory() as directory:
            state = Path(directory)
            (state / 'issuer.pk8').write_bytes(b'fixture')
            kube = Mock()
            kube.client.request.return_value = {'items': [{'metadata': self.node}]}
            kube.get.return_value = None
            operations = []
            class FakeVerifier:
                def __init__(self, temporary, *_):
                    self.temporary = temporary
                    self.probe_id = json.loads((temporary / 'scope.json').read_text())['probeId']

                def invoke(self, action, *args):
                    operations.append(action if not args else (action, args[-1]))
                    if action == 'prepare':
                        return {'items': [{'kind': 'ConfigMap'}, {'kind': 'NetworkPolicy'},
                                          {'kind': 'Job', 'spec': {'activeDeadlineSeconds': 85}}]}
                    if action == 'publish':
                        receipt = v.json_bytes({'keyId': 'test-issuer', 'payload': 'fixture', 'signature': 'fixture'})
                        (self.temporary / 'reports' / ('a' * 64 + '.json')).write_bytes(receipt)
                        return {'profileSha256': 'a' * 64, 'verificationId': self.probe_id,
                                'envelopeSha256': v.digest(receipt)}

                def close(self):
                    operations.append('close')

            with patch.dict(os.environ, {'RUNTIME_DIRECTORY': directory}), patch.object(v, 'Verifier', FakeVerifier), \
                 patch.object(v.subprocess, 'check_output', return_value=b'k' * 44), \
                 patch.object(v, 'verify_manifest', return_value=('lpp-fixture', {'fixture': 'owner'})), \
                 patch.object(v.time, 'sleep') as sleep:
                result = v.verify_lease(self.request, self.config, self.ca, 'fixture-token', kube, state, state, state)
            self.assertEqual(result['status'], 'SUCCEEDED')
            self.assertEqual(sleep.call_count, 10)
            self.assertTrue(all(call.args == (1.2,) for call in sleep.call_args_list))
            self.assertEqual(operations, ['begin'] + [operation for phase in v.PHASES
                                                       for operation in [('prepare', phase), ('capture', phase)]]
                             + ['publish', 'close'])
            self.assertEqual(kube.cleanup.call_count, 10)
            self.assertFalse((state / 'active.json').exists())

    def test_interrupted_lease_reports_failure_before_new_claim(self):
        with tempfile.TemporaryDirectory() as directory:
            state = Path(directory)
            (state / 'lease.json').write_text(json.dumps({'requestId': self.request['requestId']}))
            backend = Mock()
            backend.request.return_value = None
            kube = Mock()
            config = {'workerId': 'worker', 'issuerKeyId': 'issuer', 'verifierSha256': 'b' * 64}
            with patch.object(v, 'wait_for'):
                v.run_once(config, backend, kube, self.ca, 'fixture-token', state, state, state)
            self.assertEqual(backend.request.call_args_list[0].args[2], {'status': 'FAILED', 'code': 'INTERRUPTED'})
            self.assertEqual(backend.request.call_args_list[1].args[1], v.API + '/claim')
            self.assertFalse((state / 'lease.json').exists())
            self.assertFalse((state / 'pending.json').exists())

    def test_single_phase_waits_and_retries_capture_without_recreating(self):
        with tempfile.TemporaryDirectory() as directory:
            journal = Path(directory) / 'active.json'
            manifest = self.manifest()
            verifier = Mock()
            verifier.invoke.side_effect = [manifest, v.Refused('capture rejected'), None]
            kube = Mock()
            kube.get.return_value = None
            with patch.object(v.time, 'sleep') as sleep:
                v.execute_phase(verifier, kube, self.request, self.plan, self.probe_id, self.node, 'ALLOWED', journal)
            self.assertEqual([call.args for call in sleep.call_args_list], [(1.2,), (0.3,)])
            self.assertEqual(kube.client.request.call_count, 3)
            self.assertEqual(kube.cleanup.call_count, 1)
            self.assertFalse(journal.exists())


if __name__ == '__main__':
    unittest.main()
