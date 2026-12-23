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
cp "$here/deploy/diff.sh" "$here/deploy/kernel-installation.sh" "$here/deploy/repair-kernel.sh" src/deploy/
echo 'pins_sha256: ""' > src/deploy/kernel-repair.yaml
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
ci_kube() { echo kube >> ../events; export KUBE_READY=1; }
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
  # The marker is the file STUB_MARKER, none when it is empty, and unreadable when there is no such file. Only
  # ci_kube makes the cluster reachable.
  get)
    [ "${KUBE_READY:-}" = 1 ] || { echo no-kube >> ../events; exit 1; }
    case "$*" in
      "get configmap kernel-installation -n platform --ignore-not-found -o json") cat "$STUB_MARKER" ;;
      "get secret -n platform -l owner=helm,name=schematic,status=deployed -o name") [ -n "${no_release:-}" ] || echo secret/release ;;
      *) exit 1 ;;
    esac ;;
  *) exit 1 ;;
esac
STUB
cat >src/deploy/uniconfig.sh <<'STUB'
#!/usr/bin/env bash
set -eu
[ "$1" != inputs ] || exec deploy/inputs.sh inputs
[[ $UNI_OAUTH_PROVIDER_CLIENT_SECRETS_JSON == *fixture-private* ]]
[ "$1" = render ]
# The document is the staged Kernel source, so its digest is that source's.
digest=sha256:$(yq -o=json -I=0 '.' deploy/bootstrap/services/kernel.yaml | sha256sum | cut -d' ' -f1)
echo assembled >> ../events
if [ "${UNI_CONFIG_DIGEST:-$digest}" != "$digest" ]; then
  echo 'refused: this uni-config' >&2
  exit 1
fi
[ -z "${UNI_CONFIG_DIGEST_OUT:-}" ] || echo "UNI_CONFIG_DIGEST=$digest" > "$UNI_CONFIG_DIGEST_OUT"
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
chmod +x src/{deploy,ci,images}/*.sh src/bin/kubectl
render=sha256:$(echo 'kind: ConfigMap' | sha256sum | cut -d' ' -f1)
# The markers: the installer's, established, with synthetic IDs; the others are that one, altered.
id=aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee volume=99999999-8888-4777-8666-555555555555
other=12121212-3434-4565-8787-909090909090
marker_file() { # NAME INSTALLATION_ID VOLUME_ID [PHASE]
  jq -n --arg m "{\"version\":1,\"phase\":\"${4:-established}\",\"installation_id\":\"$2\",\"volume_id\":\"$3\"}" '{kind: "ConfigMap",
    metadata: {name: "kernel-installation", namespace: "platform", uid: "u", resourceVersion: "1"}, data: {"marker.json": $m}}' > "marker-$1"
}
marker_file established "$id" "$volume"
marker_file reinstalled "$other" "$volume"
marker_file replaced "$id" "$other"
marker_file initializing "$id" "$volume" initializing
echo 'not json' > marker-malformed
: > marker-absent
# uni_digest [INSTALLATION_ID VOLUME_ID]: the digest of the Kernel source staged with that binding, or with none.
uni_digest() {
  local binding=
  [ $# -eq 0 ] || binding=",\"installation\":{\"installation_id\":\"$1\",\"volume_id\":\"$2\"}"
  echo "sha256:$(echo "{\"cluster_id\":\"fixture-private\"$binding}" | sha256sum | cut -d' ' -f1)"
}
unbound=$(uni_digest) expected_uni=$(uni_digest "$id" "$volume")
marker=established
pins=()
job() {
  local script
  script=$(yq -r ".$1.script[0]" "$here/ci/deploy.gitlab-ci.yml")
  shift
  env -i PATH="$PATH" CI_PROJECT_DIR="$work" FLEET_APPLE_KEY_P8="$work/apple" \
    FLEET_CLUSTER_ID_FILE="$work/id" FLEET_CRYPTO_SECRET=test-crypto FLEET_CA_SECRET=test-ca "${pins[@]}" \
    GCP_PROJECT=fixture ZONE=region CLUSTER=test render="$render" expected_uni="$expected_uni" STUB_MARKER="$work/marker-$marker" "$@" bash -euo pipefail -c "$script"
}
refuse() {
  local reason=$1
  shift
  : > events
  # Setup may have reached the cluster and read the marker: nothing is assembled and no script of the job runs.
  if job "$@" >log 2>&1 || grep -qvx kube events || ! grep -Fq "refused: $reason" log; then
    echo "FAIL: $1 did not stop before the document is assembled for $reason: $(cat events log)" >&2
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
  if [ "$mismatch" = render ]; then bad="RENDER_DIGEST=$unbound"; else bad="UNI_CONFIG_DIGEST=$render"; fi
  if job apply "${both[@]}" "$bad" >log 2>&1 || ! grep -Fq "refused: this $mismatch" log ||
    grep -Eq 'unattachable-volumes|^diff$|secrets|applied' events; then
    echo "FAIL: $mismatch mismatch must stop before volume preparation" >&2
    exit 1
  fi
done
: > events
job diff >log 2>&1 || { cat log; exit 1; }
printf '%s\n' "${both[@]}" | diff - render.env
mapfile -t recorded < render.env
job apply "${recorded[@]}" >>log 2>&1 || { cat log; exit 1; }
grep -qx '{}' "$kernel"
if grep -Fq fixture-private render.env cert.env; then echo "FAIL: private ID in dotenv"; exit 1; fi
grep -E 'unattachable-volumes|^diff$|^applied$' events | sed 's|.*/||' | diff - <(
  printf '%s\n' diff diff unattachable-volumes.sh applied unattachable-volumes.sh
)
if grep -Eq "$id|$volume" render.env events log; then echo "FAIL: the installation's IDs in dotenv or the job's output"; exit 1; fi
# diff recorded the source bound to that installation. Another one, in either ID, is another document: apply refuses
# it before the volume repair and never binds it to the approved digest.
for marker in reinstalled replaced; do
  : > events
  if job apply "${recorded[@]}" >log 2>&1 || ! grep -Fq 'refused: this uni-config' log ||
    grep -Eq 'unattachable-volumes|^diff$|applied' events; then
    echo "FAIL: apply after the marker was $marker" >&2; exit 1
  fi
  grep -qx assembled events
  grep -qx '{}' "$kernel"
done
# In any other state nothing is assembled, by any job.
for marker in initializing malformed unreadable; do
  refuse "the kernel installation in platform is neither established nor absent" diff
  refuse "no established kernel installation in platform" apply "${recorded[@]}"
  refuse "the kernel installation in platform is neither established nor absent" install-source "${recorded[@]}"
  grep -qx '{}' "$kernel"
done
# Established with no deployed release, an install that stopped before it, is such a state.
marker=established
refuse "the kernel installation in platform is neither established nor absent" diff no_release=1
refuse "no established kernel installation in platform" apply "${recorded[@]}" no_release=1
refuse "the kernel installation in platform is neither established nor absent" install-source "${recorded[@]}" no_release=1
# At a commit that approves a kernel image repair apply refuses first.
echo "pins_sha256: \"$(printf '%064d' 1)\"" > src/deploy/kernel-repair.yaml
refuse "pins_sha256 is set in deploy/kernel-repair.yaml, so apply is held" apply "${recorded[@]}"
echo 'pins_sha256: ""' > src/deploy/kernel-repair.yaml
# With no marker the source stays unbound. install-source reproduces diff's digest, and that job repairs and applies
# nothing; the apply job refuses.
marker=absent
: > events
job diff
printf '%s\n' "RENDER_DIGEST=$render" "UNI_CONFIG_DIGEST=$unbound" | diff - render.env
mapfile -t unbound_run < render.env
refuse "no established kernel installation in platform" apply "${unbound_run[@]}"
: > events
job install-source "${unbound_run[@]}" expected_uni="$unbound"
printf '%s\n' kube install-source.sh | diff - events
# A fleet installed after that diff: apply binds the source, which is not the document diff recorded.
marker=established
: > events
if job apply "${unbound_run[@]}" >log 2>&1 || ! grep -Fq 'refused: this uni-config' log ||
  grep -Eq 'unattachable-volumes|^diff$|applied' events; then
  echo "FAIL: apply took an unbound diff for an installed fleet" >&2; exit 1
fi
echo 'all passed'
