#!/usr/bin/env bash
set -euo pipefail
umask 077
root=$(cd -- "$(dirname "$0")/.." && pwd)
[[ $EUID == 0 && $# == 2 ]] || { echo 'Usage: sudo scripts/enroll-runtime-verifier.sh PLATFORM_JAR EXPECTED_SHA256' >&2; exit 1; }
artifact=$1
sha=$2
[[ $sha =~ ^[a-f0-9]{64}$ && -f $artifact && ! -L $artifact ]]
[[ $(sha256sum "$artifact" | cut -d ' ' -f 1) == "$sha" ]] || { echo 'Verifier artifact checksum mismatch' >&2; exit 1; }
for command in java javac openssl; do
  command -v "$command" >/dev/null || { echo "Missing prerequisite: $command" >&2; exit 1; }
done
"$root/scripts/install-runtime-verifier.sh"
exec 8<>/var/lib/loadpilot-verifier-lock/operation.lock
flock -n 8 || { echo 'Wait for the current verification to finish.' >&2; exit 75; }
lib=/usr/local/lib/loadpilot-worker/verifier
config=/etc/loadpilot-verifier
state=/var/lib/loadpilot-verifier

# Verify the copied artifact again before making it visible to the service.
temporary=$(mktemp "$config/platform.XXXXXX")
trap 'rm -f -- "$temporary"' EXIT
install -m 0640 -o root -g loadpilot-verifier "$artifact" "$temporary"
[[ $(sha256sum "$temporary" | cut -d ' ' -f 1) == "$sha" ]]
javac --release 21 -d "$lib" "$lib/RuntimeVerifierBridge.java"
chmod 0644 "$lib/RuntimeVerifierBridge.class"
mv -fT "$temporary" "$config/platform.jar"

if [[ ! -e $state/issuer.pk8 ]]; then
  temporary=$(mktemp "$config/issuer.XXXXXX")
  openssl genpkey -algorithm ED25519 -outform DER -out "$temporary"
  install -m 0600 -o loadpilot-verifier -g loadpilot-verifier "$temporary" "$state/issuer.pk8"
fi
[[ -f $state/issuer.pk8 && ! -L $state/issuer.pk8 ]]
printf 'Verifier artifact SHA256: %s\n' "$sha"
printf 'Issuer public key (base64 X.509 SPKI): '
openssl pkey -inform DER -in "$state/issuer.pk8" -pubout -outform DER | base64 -w0
printf '\nEnroll this public key in LoadPilot, provision config.json and backend.token, then enable the verifier timer.\n'
