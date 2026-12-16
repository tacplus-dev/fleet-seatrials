#!/usr/bin/env bash
# Copyright (c) 2026 Jody Scott
# SPDX-License-Identifier: Apache-2.0
# Run the two deployment jobs with synthetic inputs and no cluster.
set -euo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work"
mkdir -p src/ci src/deploy/bootstrap/services
cp "$here/ci/lib.sh" src/ci/
cp "$here/deploy/uniconfig.sh" src/deploy/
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
cat >src/deploy/diff.sh <<'STUB'
#!/usr/bin/env bash
set -eu
if [ -n "${RENDER_DIGEST_OUT:-}" ]; then
  echo "RENDER_DIGEST=$render" > "$RENDER_DIGEST_OUT"
  echo "UNI_CONFIG_DIGEST=$uni" > "$UNI_CONFIG_DIGEST_OUT"
fi
STUB
cat >src/deploy/apply.sh <<'STUB'
#!/usr/bin/env bash
set -eu
[[ $RENDER_DIGEST == "$render" && $UNI_CONFIG_DIGEST == "$uni" ]]
echo applied >> ../events
STUB
chmod +x src/{deploy,ci}/*.sh
render=sha256:$(printf '%064d' 1)
uni=sha256:$(printf '%064d' 2)
job() {
  local script
  script=$(yq -r ".$1.script[0]" "$here/ci/deploy.gitlab-ci.yml")
  shift
  env -i PATH="$PATH" CI_PROJECT_DIR="$work" FLEET_APPLE_KEY_P8="$work/apple" \
    render="$render" uni="$uni" "$@" bash -euo pipefail -c "$script"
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
both=("RENDER_DIGEST=$render" "UNI_CONFIG_DIGEST=$uni")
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
refuse "apply requires RENDER_DIGEST and UNI_CONFIG_DIGEST" apply "UNI_CONFIG_DIGEST=$uni"
refuse "apply requires RENDER_DIGEST and UNI_CONFIG_DIGEST" apply "RENDER_DIGEST=$render" UNI_CONFIG_DIGEST=bad
job diff
printf '%s\n' "${both[@]}" | diff - render.env
mapfile -t recorded < render.env
job apply "${recorded[@]}"
grep -qx applied events
echo 'all passed'
