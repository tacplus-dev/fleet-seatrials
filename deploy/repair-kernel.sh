#!/usr/bin/env bash
# Copyright (c) 2026 Jody Scott
# SPDX-License-Identifier: Apache-2.0
#
# Replaces the kernel image of the installed fleet when the installed one
# cannot start (tacplus-dev/operator#98; its docs/uni-config.md, Correcting a
# failed kernel image), in the order that document gives: stop the in-cluster
# operator and wait for its pods to go, apply the uni-config that pins the
# approved digest, run `fresh-install repair`, wait for kernel-0 to be Ready
# on that digest, start the operator.
#
# The pins are reviewed input, never read from the cluster: the file variable
# KERNEL_REPAIR_PINS, whose SHA-256 a reviewed commit put in
# deploy/kernel-repair.yaml. They are the installer's repairPins without
# pipeline_id, which is this pipeline. The digest is the one the document diff
# recorded gives kernel: this commit's image, which has to be the approved one.
#
# What the job can check it checks before it stops the operator; the installer's
# read of the retained receipt is not among it. From then on, only a repair that
# passed and a Ready kernel-0 start the operator again. On any other end it is
# not started, since a running operator would undo an interrupted repair, and
# the log says so and how to go on. A fleet with no
# in-cluster operator is repaired the same way, and none is started.
#
# idle is the apply job's check: pins_sha256 must be empty.
#
#   deploy/repair-kernel.sh idle
#   RENDER_DIGEST=sha256:<hex> UNI_CONFIG_DIGEST=sha256:<hex> deploy/repair-kernel.sh repair
#   KERNEL_REPAIR_PINS                                           # file: the reviewed pins
#   FLEET_APPLE_KEY_P8, UNI_OAUTH_PROVIDER_CLIENT_SECRETS_JSON   # as deploy/uniconfig.sh reads them
#   OPERATOR_STOP_TIMEOUT=300 KERNEL_READY_TIMEOUT=600 OPERATOR_START_TIMEOUT=300 REPAIR_INTERVAL=5   # seconds
#
# The document holds secrets: a shell variable and pipes only, as in
# deploy/apply.sh; the operator's expansion of it, its render and the pins are
# in /dev/shm. kubectl's and the operator's output is withheld. The installer's
# is shown: of the pins, it names the receipt's UID, the revision and the image.
set -euo pipefail
set +x
runbook="docs/deploy-pipeline.md, Repairing a failed kernel image"
earlier=
[ "${1:-}" != repair ] || earlier=" by this run, and an operator that an earlier one stopped stays stopped: let no apply run"
refuse() { echo "refused: $*; nothing was changed$earlier ($runbook)" >&2; exit 1; }
here=$(cd "$(dirname "$0")/.." && pwd)
cd "$here"
approved=$(yq -r '.pins_sha256' deploy/kernel-repair.yaml) && [[ "$approved" =~ ^([0-9a-f]{64})?$ ]] ||
  refuse "deploy/kernel-repair.yaml has no valid pins_sha256"
case "${1:-}" in
  idle)
    [ -z "$approved" ] ||
      refuse "pins_sha256 is set in deploy/kernel-repair.yaml, so apply is held to avoid starting the operator"
    exit 0 ;;
  repair) ;;
  *) echo "usage: $0 idle | repair" >&2; exit 2 ;;
esac
: "${RENDER_DIGEST:?no RENDER_DIGEST: the render deploy/diff.sh showed}"
: "${UNI_CONFIG_DIGEST:?no UNI_CONFIG_DIGEST: the uni-config deploy/diff.sh recorded}"
: "${CI_PIPELINE_ID:?}" "${CI_JOB_TIMEOUT:?}" "${KUBECONFIG:?}"
stop_timeout=${OPERATOR_STOP_TIMEOUT:-300} ready_timeout=${KERNEL_READY_TIMEOUT:-600} start_timeout=${OPERATOR_START_TIMEOUT:-300}
interval=${REPAIR_INTERVAL:-5}
[ "${FLEET_HEADS:-}" != 1 ] || refuse "the heads run repairs nothing"
[ -n "$approved" ] || refuse "no repair is approved at this commit (deploy/kernel-repair.yaml)"
[ -f "${KERNEL_REPAIR_PINS:-}" ] || refuse "no KERNEL_REPAIR_PINS, the file variable holding the reviewed pins"
pins=$(jq -cS . "$KERNEL_REPAIR_PINS" 2>/dev/null) && [ "$(printf '%s\n' "$pins" | sha256sum | cut -d' ' -f1)" = "$approved" ] ||
  refuse "KERNEL_REPAIR_PINS does not hold the pins this commit approves"

export SCHEMATIC_OPERATOR_DIR="$here/deploy/bootstrap"
export SCHEMATIC_LOCAL_IMAGES=${REGISTRY:-us-central1-docker.pkg.dev/tacplus-dev/seatrials}
ctx=$(kubectl config current-context)
want_ctx=gke_${GCP_PROJECT:-tacplus-dev}_${ZONE:-us-central1-a}_${CLUSTER:-dev}
[ "$ctx" = "$want_ctx" ] || refuse "kube context is $ctx, not $want_ctx, the cluster seatrials deploys to"
ns=$(deploy/namespaces.sh platform)

private=$(mktemp -d /dev/shm/repair.XXXXXXXX)
stopped=
ended() {
  local rc=$?
  rm -rf "$private"
  [ "$rc" != 0 ] && [ -n "$stopped" ] || return 0
  local name="the operator (Deployment schematic-operator in $ns)"
  if [ -z "$operator" ]; then
    echo "NOT REPAIRED: $ns has no in-cluster operator, and none was started. Let no apply run."
  elif [ "$stopped" = unconfirmed ]; then
    echo "NOT REPAIRED: $name was not seen to stop and may still run. The release was not changed by this run. Let no apply run."
  elif [ "$stopped" = repaired ]; then
    echo "NOT FINISHED: kernel is repaired, but $name was not started. Let no apply run."
  else
    echo "NOT REPAIRED: $name stays stopped. Do not start it, and let no apply run."
  fi
  echo "Retry this job in this same pipeline, $CI_PIPELINE_ID, with the same pins: a repair that was cut short is applied again" \
    "once it is five minutes old. If it refuses again, read the reason above and $runbook."
} >&2
trap ended EXIT
trap 'exit 143' TERM INT

jq -ce --arg pipeline "$CI_PIPELINE_ID" 'if has("pipeline_id") then error else .pipeline_id = $pipeline end' \
  <<<"$pins" > "$private/pins.json" 2>/dev/null || refuse "the pins are not an object, or name a pipeline_id: the job adds this pipeline's"
pin() { jq -r --arg k "$1" '.[$k] // "" | tostring' <<<"$pins"; }
image=$(pin approved_image) owner=$(pin owner_namespace)
[ "$(pin namespace)" = "$ns" ] || refuse "the pins are for the namespace $(pin namespace), not $ns"
# With no KUBECONFIG the installer checks the pins against this job and stops before it contacts anything.
checked=$(env -u KUBECONFIG bin/fresh-install repair "$private/pins.json" 2>&1 >/dev/null) || true
[[ "$checked" == "FAIL connect: "* ]] || refuse "bin/fresh-install does not accept the pins, or has no repair: $checked"
# The installer counts deadline_seconds from the job's start. After it kernel-0 may take ready_timeout and the
# operator start_timeout; a minute is left for the calls between them.
left=$((CI_JOB_TIMEOUT - ready_timeout - start_timeout - 60))
jq -e --argjson left "$left" '.deadline_seconds | . > 0 and . <= $left' <<<"$pins" >/dev/null 2>&1 ||
  refuse "deadline_seconds must be a number from 1 to $left, so the job can finish after it"
# Check the exact read grants before stopping the operator. The installer still
# verifies the receipt, retained record, claim and volume at repair time.
kubectl auth can-i get configmaps/kernel-installation-receipt -n "$owner" >/dev/null 2>&1 ||
  refuse "this account may not read the installation's receipt in $owner"
kubectl get configmap kernel-installation-receipt -n "$owner" -o json > "$private/receipt.json" 2>/dev/null ||
  refuse "cannot confirm the installation's receipt"
volume=$(kubectl get pvc data-kernel-0 -n "$ns" -o json 2>/dev/null |
  jq -ers --slurpfile pins "$private/pins.json" --slurpfile receipt "$private/receipt.json" '
    select(length == 1 and ($receipt | length) == 1) | .[0] as $claim | $receipt[0] |
    select(.immutable == true and .metadata.deletionTimestamp == null and .metadata.uid == $pins[0].receipt_uid) |
    .data | select(.namespace == $pins[0].namespace and .installation_id == $pins[0].installation_id and
      .claim_name == "data-kernel-0" and (.claim_uid | strings | length > 0) and .claim_uid == $claim.metadata.uid and
      $claim.metadata.deletionTimestamp == null and $claim.status.phase == "Bound" and .volume_name == $claim.spec.volumeName) |
    .volume_name | strings | select(length <= 253 and test("^[a-z0-9]([-a-z0-9.]*[a-z0-9])?\\z"))' 2>/dev/null) ||
  refuse "cannot confirm the installation's bound kernel volume"
kubectl auth can-i get "persistentvolumes/$volume" >/dev/null 2>&1 ||
  refuse "this account may not read the installation's kernel volume"

# As apply: an approving pipeline's job stays playable, and must not take a newer fleet back. The
# services' repositories it reads are public.
ci/releases.sh guard || refuse "this commit's set may not replace the deployed one"
images/build.sh digests > deploy/bootstrap/images.yaml
doc=$(OPERATOR="$here/bin/schematic-operator" deploy/uniconfig.sh document) && [ -n "$doc" ] ||
  refuse "no uni-config $UNI_CONFIG_DIGEST to apply"
printf '%s\n' "$doc" | TMPDIR="$private" bin/schematic-operator --uni-config - apply --dry-run 2>/dev/null > "$private/render" ||
  refuse "the verified uni-config did not render (operator output withheld)"
digest=sha256:$(sha256sum < "$private/render" | cut -d' ' -f1)
[ "$digest" = "$RENDER_DIGEST" ] || refuse "this render is $digest, not $RENDER_DIGEST, the one diff showed; run the pipeline again"
rendered=$(yq -o=json -I=0 '.' "$private/render" 2>/dev/null | jq -r --arg ns "$ns" '
  select(.kind == "StatefulSet" and .metadata.name == "kernel" and .metadata.namespace == $ns) |
  .spec.template.spec.containers[] | select(.name == "kernel") | .image' 2>/dev/null) || rendered=
rm -f "$private/render"
[ -n "$image" ] && [ "$rendered" = "$image" ] ||
  refuse "this commit's document runs kernel ${rendered:-with no image}, not the approved $image"
secret=$(printf '%s\n' "$doc" | kubectl create secret generic uni-config -n "$ns" \
  --from-file=uni-config=/dev/stdin --dry-run=client -o yaml 2>/dev/null) && [ -n "$secret" ] ||
  refuse "kubectl did not make the Secret uni-config's manifest (its output is withheld)"
unset doc
operator=$(kubectl get deployment schematic-operator -n "$ns" --ignore-not-found -o name 2>/dev/null) ||
  refuse "the operator's Deployment in $ns cannot be read"

scale() { kubectl patch deployment schematic-operator -n "$ns" --type=merge -p "{\"spec\":{\"replicas\":$1}}" >/dev/null 2>&1; }
# until_true SECONDS COMMAND...: tries COMMAND every interval until it passes, or fails after SECONDS.
until_true() {
  local end=$((SECONDS + $1))
  shift
  until "$@"; do
    [ "$SECONDS" -lt "$end" ] || return 1
    sleep "$interval"
  done
}
operator_gone() {
  local pods
  pods=$(kubectl get pods -n "$ns" -l app=schematic-operator -o name 2>/dev/null) && [ -z "$pods" ]
}
kernel_ready() {
  kubectl get pod kernel-0 -n "$ns" -o json 2>/dev/null | jq -e --arg image "$image" '
    .metadata.deletionTimestamp == null and [.spec.containers[] | select(.name == "kernel") | .image] == [$image] and
    any(.status.conditions[]?; .type == "Ready" and .status == "True")' >/dev/null 2>&1
}

# Match the installer's clock clamp. Reserve the entire stop wait and the
# five minutes the installer may need before retrying an interrupted repair.
started=$(date -d "${CI_JOB_STARTED_AT:?no CI_JOB_STARTED_AT}" +%s 2>/dev/null) || refuse "invalid CI_JOB_STARTED_AT"
deadline=$(pin deadline_seconds)
now=$(date +%s)
(( started <= now )) || started=$now
(( started + deadline - now > stop_timeout + 300 )) ||
  refuse "too little time before the repair deadline to stop the operator and retry an interrupted repair"

echo "1/5 stopping the operator in $ns: ${operator:-there is none}"
stopped=unconfirmed
[ -z "$operator" ] || scale 0 || { echo "the operator's Deployment was not scaled to zero (kubectl's output is withheld)" >&2; exit 1; }
until_true "$stop_timeout" operator_gone ||
  { echo "a pod of the operator is still there, or its pods cannot be listed, after ${stop_timeout}s" >&2; exit 1; }
stopped=yes
echo "2/5 applying uni-config $UNI_CONFIG_DIGEST, which pins kernel to $image"
printf '%s\n' "$secret" | kubectl apply -f - >/dev/null 2>&1 ||
  { echo "the Secret uni-config was not applied in $ns (kubectl's output is withheld: it can quote the Secret)" >&2; exit 1; }
unset secret
echo "3/5 repairing the release"
bin/fresh-install repair "$private/pins.json"
echo "4/5 waiting for kernel-0"
until_true "$ready_timeout" kernel_ready || { echo "kernel-0 is not Ready on $image after ${ready_timeout}s" >&2; exit 1; }
echo "kernel-0 is Ready on $image"
if [ -z "$operator" ]; then
  echo "5/5 no operator to start: the next apply installs it on this uni-config"
  exit 0
fi
stopped=repaired
echo "5/5 starting the operator"
scale 1 || { echo "the operator's Deployment was not scaled up (kubectl's output is withheld)" >&2; exit 1; }
stopped=
kubectl rollout status deployment/schematic-operator -n "$ns" --timeout="${start_timeout}s" >/dev/null 2>&1 ||
  { echo "kernel is repaired and the operator was started, but it is not up after ${start_timeout}s: do not repair again, look at its pod" >&2; exit 1; }
echo "repaired: the operator runs again on uni-config $UNI_CONFIG_DIGEST"
