#!/usr/bin/env bash
# Copyright (c) 2026 Jody Scott
# SPDX-License-Identifier: Apache-2.0
# Run the two deployment jobs with synthetic inputs and no cluster.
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
ci_crypto() { [ ! -f ../crypto ] || cp ../crypto deploy/bootstrap/crypto.yaml; }
ci_cert() { :; }
ci_kube() { echo kube >> ../events; }
ci_test_idp_seeds() { :; }
ci_google_signin() { :; }
STUB
for cmd in ci/releases.sh deploy/{unattachable-volumes,secrets,signin-secrets}.sh; do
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
[ "$1" = render ]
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
[[ $RENDER_DIGEST == "$render" && $UNI_CONFIG_DIGEST == "$expected_uni" ]]
echo applied >> ../events
STUB
chmod +x src/{deploy,ci,images}/*.sh src/bin/kubectl
render=sha256:$(echo 'kind: ConfigMap' | sha256sum | cut -d' ' -f1)
expected_uni=sha256:$(printf '%064d' 2)
job() {
  local script
  script=$(yq -r ".$1.script[0]" "$here/ci/deploy.gitlab-ci.yml")
  shift
  env -i PATH="$PATH" CI_PROJECT_DIR="$work" FLEET_APPLE_KEY_P8="$work/apple" \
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
refuse "missing or invalid services.kernel.cluster_id" diff
refuse "missing or invalid services.kernel.cluster_id" apply "${both[@]}"
echo 'cluster_id: fixture' > "$kernel"
refuse "missing Apple key or fleet crypto file" diff FLEET_APPLE_KEY_P8="$work/absent"
rm crypto
# ci_cleanup must have removed the last job's staged copy.
[ ! -e src/deploy/bootstrap/crypto.yaml ]
refuse "missing Apple key or fleet crypto file" apply "${both[@]}"
echo synthetic > crypto
refuse "apply requires RENDER_DIGEST and UNI_CONFIG_DIGEST" apply "RENDER_DIGEST=$render"
refuse "apply requires RENDER_DIGEST and UNI_CONFIG_DIGEST" apply "UNI_CONFIG_DIGEST=$expected_uni"
refuse "apply requires RENDER_DIGEST and UNI_CONFIG_DIGEST" apply "RENDER_DIGEST=$render" UNI_CONFIG_DIGEST=bad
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
grep -E 'unattachable-volumes|^diff$|^applied$' events | sed 's|.*/||' | diff - <(
  printf '%s\n' diff diff unattachable-volumes.sh applied unattachable-volumes.sh
)
echo 'all passed'
