import http from 'k6/http';
import { check } from 'k6';

export const options = {
  vus: 1,
  iterations: 1,
  thresholds: { checks: ['rate==1'] },
};

export default function () {
  const res = http.get(__ENV.SMOKE_URL, { timeout: '3s', redirects: 0 });
  check(res, { 'synthetic canary matches expected access': (r) =>
    __ENV.EXPECT_ALLOWED === 'true' ? r.status === 200 && r.body.trim() === 'loadpilot-worker-smoke' : r.status === 0 });
}
