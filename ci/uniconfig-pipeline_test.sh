#!/usr/bin/env bash
# Copyright (c) 2026 Jody Scott
# SPDX-License-Identifier: Apache-2.0
# Run diff, apply and install-source with synthetic inputs and no cluster.
set -euo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work"
mkdir -p src/bin src/images src/ci src/deploy/bootstrap/services
cp "$here/ci/lib.sh" src/ci/
cp "$here/deploy/diff.sh" src/deploy/
cp "$here/deploy/uniconfig.sh" src/deploy/inputs.sh
cat >>src/ci/lib.sh <<'STUB'
ci_gcp() { :; }
gcloud() {
  case "$3" in
    list)
      case "$4" in
        google-signin-seatrials) echo 11 ;;
        test-idp-seeds) echo 12 ;;
        test-crypto) echo "projects/fixture/secrets/test-crypto/versions/7" ;;
        test-ca) echo "${CA_VERSION-9}" ;;
        *) return 1 ;;
      esac ;;
    access)
      case "$4 $5" in
        "11 --secret=google-signin-seatrials") echo synthetic > "${7#--out-file=}" ;;
        "12 --secret=test-idp-seeds") printf 'TEST_IDP_SEED=a\nTEST_IDP_CLIENT_SEED=b\n' > "${7#--out-file=}" ;;
        "7 --secret=test-crypto") [ ! -f ../crypto ] || cp ../crypto "${7#--out-file=}" ;;
        "9 --secret=test-ca") echo synthetic > "${7#--out-file=}" ;;
        *) return 1 ;;
      esac ;;
    *) return 1 ;;
  esac
}
ci_cert() { :; }
ci_kube() { echo kube >> ../events; }
STUB
cat >src/deploy/provider-inputs.sh <<'STUB'
provider_inputs() {
  [ "$TEST_IDP_CLIENT_SEED" = b ] && [ "$(cat "$GOOGLE_SIGNIN_FILE")" = synthetic ] && echo '{"Google":"fixture-private"}'
}
STUB
printf '#!/bin/bash\necho CERT_VERSION=3 > "$CERT_ENV_OUT"\n' >src/ci/cert.sh
for cmd in ci/releases.sh deploy/unattachable-volumes.sh; do
  printf '#!/bin/bash\necho "$0" >> ../events\n' > "src/$cmd"
done
printf '#!/bin/bash\nexit 0\n' > src/images/build.sh
printf '#!/bin/bash\necho platform\n' > src/deploy/namespaces.sh
cat >src/bin/kubectl <<'STUB'
#!/usr/bin/env bash
case "$1" in
  config) echo gke_fixture_region_test ;;
  diff) echo diff >> ../events ;;
  *) exit 1 ;;
esac
STUB
cat >src/deploy/uniconfig.sh <<'STUB'
#!/usr/bin/env bash
set -eu
[ "$1" != inputs ] || exec deploy/inputs.sh inputs
[[ $UNI_OAUTH_PROVIDER_CLIENT_SECRETS_JSON == *fixture-private* ]]
[ "$1" = render ]
yq -e '.cluster_id == "fixture-private"' deploy/bootstrap/services/kernel.yaml >/dev/null
if [ "${UNI_CONFIG_DIGEST:-$expected_uni}" != "$expected_uni" ]; then
  echo 'refused: this uni-config' >&2
  exit 1
fi
[ -z "${UNI_CONFIG_DIGEST_OUT:-}" ] || echo "UNI_CONFIG_DIGEST=$expected_uni" > "$UNI_CONFIG_DIGEST_OUT"
echo 'kind: ConfigMap'
STUB
cat >src/deploy/apply.sh <<'STUB'
#!/usr/bin/env bash
set -eu
[[ $UNI_OAUTH_PROVIDER_CLIENT_SECRETS_JSON == *fixture-private* ]]
[[ $RENDER_DIGEST == "$render" && $UNI_CONFIG_DIGEST == "$expected_uni" ]]
echo "${0##*/}" | sed 's/^apply.sh$/applied/' >> ../events
STUB
cp src/deploy/apply.sh src/deploy/install-source.sh
printf '#!/bin/bash\n[ "$*" = "established platform" ] && [ -z "${uninstalled:-}" ]\n' > src/deploy/kernel-installation.sh
chmod +x src/{deploy,ci,images}/*.sh src/bin/kubectl
render=sha256:$(echo 'kind: ConfigMap' | sha256sum | cut -d' ' -f1)
expected_uni=sha256:$(printf '%064d' 2)
pins=()
job() {
  local script
  script=$(yq -r ".$1.script[0]" "$here/ci/deploy.gitlab-ci.yml")
  shift
  env -i PATH="$PATH" CI_PROJECT_DIR="$work" FLEET_APPLE_KEY_P8="$work/apple" \
    FLEET_CLUSTER_ID_FILE="$work/id" FLEET_CRYPTO_SECRET=test-crypto FLEET_CA_SECRET=test-ca "${pins[@]}" \
    GCP_PROJECT=fixture ZONE=region CLUSTER=test render="$render" expected_uni="$expected_uni" "$@" bash -euo pipefail -c "$script"
}
refuse() {
  local reason=$1
  shift
  : > events
  if job "$@" >log 2>&1 || [ -s events ] || ! grep -Fq "refused: $reason" log; then
    echo "FAIL: $1 did not stop before cluster access for $reason" >&2
    exit 1
  fi
}
both=("RENDER_DIGEST=$render" "UNI_CONFIG_DIGEST=$expected_uni")
kernel=src/deploy/bootstrap/services/kernel.yaml
echo synthetic > apple
echo synthetic > crypto
echo '{}' > "$kernel"
refuse "cannot list CRYPTO versions" cert FLEET_CRYPTO_SECRET=other
refuse "no usable CA version" cert CA_VERSION=
refuse "no usable CA version" cert CA_VERSION=latest
job cert
mapfile -t pins <cert.env
[ "${#pins[@]}" = 5 ] || { echo "FAIL: cert did not pin all material versions"; exit 1; }
refuse "missing or invalid services.kernel.cluster_id" diff
refuse "missing or invalid services.kernel.cluster_id" apply "${both[@]}"
printf ' fixture-private' >id
refuse "missing or invalid services.kernel.cluster_id" diff
printf fixture-private >id
# A syntactically valid pair in the checkout proves no ownership.
binding='{installation_id: 7d50ba9e-40b8-45b2-87b5-879990e6bb77, volume_id: 69312895-f4fe-46a8-b606-adf651d24303}'
for source in "installation: $binding" "installation: null" "<<: {installation: $binding}"; do
  printf '%s\n' "$source" > "$kernel"
  refuse "unexpected services.kernel.installation" diff
  refuse "unexpected services.kernel.installation" apply "${both[@]}"
  grep -Fqx "$source" "$kernel"
done
echo '{}' > "$kernel"
refuse "missing or invalid pinned" apply "${both[@]}" FLEET_TEST_IDP_REF=
refuse "missing or invalid pinned" diff FLEET_GOOGLE_REF=latest
refuse "missing or invalid pinned" diff FLEET_CA_REF=
refuse "missing or invalid pinned" apply "${both[@]}" FLEET_CRYPTO_REF=latest
refuse "missing or invalid pinned" diff FLEET_CA_SECRET=other
refuse "missing Apple key or fleet crypto file" diff FLEET_APPLE_KEY_P8="$work/absent"
rm crypto
# ci_cleanup must have removed the last job's staged copy.
[ ! -e src/deploy/bootstrap/crypto.yaml ]
refuse "missing Apple key or fleet crypto file" apply "${both[@]}"
echo synthetic > crypto
refuse "apply requires RENDER_DIGEST and UNI_CONFIG_DIGEST" apply "RENDER_DIGEST=$render"
refuse "apply requires RENDER_DIGEST and UNI_CONFIG_DIGEST" apply "UNI_CONFIG_DIGEST=$expected_uni"
refuse "apply requires RENDER_DIGEST and UNI_CONFIG_DIGEST" apply "RENDER_DIGEST=$render" UNI_CONFIG_DIGEST=bad
refuse "apply requires RENDER_DIGEST and UNI_CONFIG_DIGEST" install-source
refuse "missing or invalid pinned" install-source "${both[@]}" FLEET_CA_REF=
for mismatch in render uni-config; do
  : > events
  if [ "$mismatch" = render ]; then bad="RENDER_DIGEST=$expected_uni"; else bad="UNI_CONFIG_DIGEST=$render"; fi
  if job apply "${both[@]}" "$bad" >log 2>&1 || ! grep -Fq "refused: this $mismatch" log ||
    grep -Eq 'unattachable-volumes|^diff$|secrets|applied' events; then
    echo "FAIL: $mismatch mismatch must stop before volume preparation" >&2
    exit 1
  fi
done
: > events
job diff
printf '%s\n' "${both[@]}" | diff - render.env
mapfile -t recorded < render.env
job apply "${recorded[@]}"
grep -qx '{}' "$kernel"
if grep -Fq fixture-private render.env cert.env; then echo "FAIL: private ID in dotenv"; exit 1; fi
grep -E 'unattachable-volumes|^diff$|^applied$' events | sed 's|.*/||' | diff - <(
  printf '%s\n' diff diff unattachable-volumes.sh applied unattachable-volumes.sh
)
# In a fleet that is not installed the apply job stops there: no release guard, repeat diff, volume repair or apply.
: > events
if job apply "${recorded[@]}" uninstalled=1 >log 2>&1; then echo "FAIL: apply ran in a fleet that is not installed" >&2; exit 1; fi
echo kube | diff - events
# The installer's source is assembled from what diff recorded, and that job repairs and applies nothing.
: > events
job install-source "${recorded[@]}"
printf '%s\n' kube install-source.sh | diff - events
echo 'all passed'
