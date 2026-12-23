#!/usr/bin/env bash
# Copyright (c) 2026 Jody Scott
# SPDX-License-Identifier: Apache-2.0
#
# Tests deploy/repair-kernel.sh with a stubbed kubectl, operator and installer
# over a small state directory: the documented order, that everything is
# checked before the operator is stopped, that a failure after that leaves it
# stopped and says how to retry, and that the document and the render reach no
# log or argument and the operator renders into its private /dev/shm directory. Of the pins, only the images, the
# namespaces and, in the installer's PASS line, the receipt's UID and the
# revision are shown. Its pins and secrets are made
# up. Needs bash, jq, yq and a tmpfs /dev/shm.
#
#   deploy/repair-kernel_test.sh
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
failures=0
fail() { echo "FAIL $1"; failures=$((failures + 1)); }
ok() { echo "ok   $1"; }
check() { if [ "$2" = "$3" ]; then ok "$1"; else fail "$1: got [$2], want [$3]"; fi; }

repo=registry.invalid/seatrials/schematic/kernel
bad=$repo@sha256:$(printf '%064d' 1) good=$repo@sha256:$(printf '%064d' 2)
tree=$work/tree
mkdir -p "$tree/deploy/bootstrap" "$tree/ci" "$tree/bin" "$tree/images" "$work/bin"
cp "$here/repair-kernel.sh" "$here/namespaces.sh" "$tree/deploy/"
printf 'deployment: seatrials\ntenants: [alpha]\ntenant_ids: {alpha: 0000000a}\n' > "$tree/deploy/bootstrap/operator.yaml"
render() { # IMAGE [NAMESPACE]
  printf 'kind: Secret\nmetadata: {name: kernel, namespace: tac-seatrials}\nstringData: {key: SEKRIT}\n---\n'
  printf 'kind: StatefulSet\nmetadata: {name: kernel, namespace: %s}\nspec: {template: {spec: {containers: [{name: sidecar, image: other}, {name: kernel, image: "%s"}]}}}\n' "${2:-tac-seatrials}" "$1"
}
render "$good" > "$work/render.yaml"
render "$bad" > "$work/render-bad.yaml"
render "$good" tac-other > "$work/render-elsewhere.yaml"
digest() { echo "sha256:$(sha256sum < "$1" | cut -d' ' -f1)"; }

cat > "$tree/images/build.sh" <<'EOF'
#!/usr/bin/env bash
[ "$*" = digests ] && echo "image_digests: {}"
EOF
cat > "$tree/ci/releases.sh" <<'EOF'
#!/usr/bin/env bash
[ "$*" = guard ] && [ -z "${STUB_OLDER_SET:-}" ]
EOF
cat > "$tree/deploy/uniconfig.sh" <<'EOF'
#!/usr/bin/env bash
echo "uniconfig $*" >> "$STUB/log"
[ -z "${STUB_NO_DOCUMENT:-}" ] || exit 1
[ "$1" = document ] && echo "document: SEKRIT"
EOF
cat > "$tree/bin/schematic-operator" <<'EOF'
#!/usr/bin/env bash
echo "operator $*" >> "$STUB/log"
[ "$*" = "--uni-config - apply --dry-run" ] && [ "$(cat)" = "document: SEKRIT" ] || exit 3
[[ "$TMPDIR" = /dev/shm/repair.* && /proc/$$/fd/1 -ef "$TMPDIR/render" ]] || exit 3
[ "$(cat deploy/bootstrap/images.yaml)" = "image_digests: {}" ] || exit 3
echo "SEKRIT diagnostic" >&2
[ -z "${STUB_RENDER_FAIL:-}" ] || exit 1
cat "$STUB_RENDER"
EOF
# The installer: with no KUBECONFIG it checks the pins, as the real one, whose connect stage refuses that. With
# one it repairs only what the real one does: the operator is down and the applied document pins the image.
cat > "$tree/bin/fresh-install" <<'EOF'
#!/usr/bin/env bash
if [ -n "${STUB_OLD_INSTALLER:-}" ]; then echo "usage: fresh-install check|install <pins.json>" >&2; exit 2; fi
[ "$1" = repair ] && [[ "$2" = /dev/shm/* ]] || exit 3
[ "$(jq -r .pipeline_id "$2")" = "$CI_PIPELINE_ID" ] && jq -e 'has("unknown") | not' "$2" >/dev/null ||
  { echo "FAIL pins: refused" >&2; exit 1; }
[ -n "${KUBECONFIG:-}" ] || { echo "FAIL connect: explicit KUBECONFIG required" >&2; exit 1; }
echo repair >> "$STUB/log"
[ ! -e "$STUB/pods" ] && [ "$(cat "$STUB/replicas" 2>/dev/null || echo 0)" = 0 ] && [ -e "$STUB/uni-config" ] ||
  { echo "FAIL repair: the in-cluster operator is running or the document is not pinned" >&2; exit 1; }
if [ -n "${STUB_REPAIR_KILLED:-}" ]; then kill -TERM "$PPID"; exit 143; fi
[ -z "${STUB_REPAIR_FAILS:-}" ] || { echo "FAIL repair: refused" >&2; exit 1; }
jq -r .approved_image "$2" > "$STUB/kernel"
jq -r '"PASS repair receipt_uid=\(.receipt_uid) from_revision=\(.helm_revision) image=\(.approved_image): check that kernel becomes Ready"' "$2"
EOF
# kubectl: the operator's replicas (no file: no Deployment) and its pods, which go STUB_POD_LOOKS looks after it is
# scaled to zero; the applied Secret; kernel-0's image, Ready STUB_READY_LOOKS looks after the repair.
cat > "$work/bin/kubectl" <<'EOF'
#!/usr/bin/env bash
echo "kubectl $*" >> "$STUB/log"
looks() { local n; n=$(($(cat "$STUB/$1" 2>/dev/null || echo 0) + 1)); echo "$n" > "$STUB/$1"; [ "$n" -gt "$2" ]; }
quote() { echo "SEKRIT diagnostic" >&2; exit 1; }
case "$*" in
  "config current-context") echo "${STUB_CONTEXT:-gke_tacplus-dev_us-central1-a_dev}" ;;
  "auth can-i get configmaps/kernel-installation-receipt -n owner-example") [ -z "${STUB_NO_RECEIPT:-}" ] || { echo no; exit 1; } ;;
  "get configmap kernel-installation-receipt -n owner-example -o json")
    [ -z "${STUB_RECEIPT_FAILS:-}" ] || quote
    jq -n --arg uid "${STUB_RECEIPT_UID:-PINNED-IDENTITY}" --arg pv "${STUB_PV-pvc-test}" --argjson immutable "${STUB_IMMUTABLE:-true}" \
      '{metadata: {uid: $uid}, immutable: $immutable, data: {namespace: "tac-seatrials", installation_id: "PINNED-IDENTITY", claim_name: "data-kernel-0", claim_uid: "test-claim", volume_name: $pv}}' ;;
  "get pvc data-kernel-0 -n tac-seatrials -o json")
    jq -n --arg uid "${STUB_CLAIM_UID:-test-claim}" --arg pv "${STUB_CLAIM_PV:-pvc-test}" \
      '{metadata: {uid: $uid}, status: {phase: "Bound"}, spec: {volumeName: $pv}}' ;;
  "auth can-i get persistentvolumes/pvc-test"|"auth can-i get persistentvolumes/pvc-fresh") [ -z "${STUB_NO_VOLUMES:-}" ] || { echo no; exit 1; } ;;
  "create secret generic uni-config -n tac-seatrials --from-file=uni-config=/dev/stdin --dry-run=client -o yaml")
    [ -z "${STUB_CREATE_FAILS:-}" ] || quote
    jq -Rs '{kind: "Secret", metadata: {name: "uni-config", namespace: "tac-seatrials"}, data: {"uni-config": @base64}}' ;;
  "get deployment schematic-operator -n tac-seatrials --ignore-not-found -o name")
    [ -z "${STUB_DEPLOYMENT_FORBIDDEN:-}" ] || quote
    [ ! -e "$STUB/replicas" ] || echo deployment.apps/schematic-operator ;;
  'patch deployment schematic-operator -n tac-seatrials --type=merge -p {"spec":{"replicas":0}}')
    [ -z "${STUB_STOP_FAILS:-}" ] || quote
    echo 0 > "$STUB/replicas" ;;
  'patch deployment schematic-operator -n tac-seatrials --type=merge -p {"spec":{"replicas":1}}')
    [ -z "${STUB_START_FAILS:-}" ] || quote
    echo 1 > "$STUB/replicas"; echo pod > "$STUB/pods" ;;
  "get pods -n tac-seatrials -l app=schematic-operator -o name")
    [ -z "${STUB_PODS_FORBIDDEN:-}" ] || quote
    if [ -e "$STUB/pods" ] && looks pod-looks "${STUB_POD_LOOKS:-0}"; then rm "$STUB/pods"; fi
    [ ! -e "$STUB/pods" ] || echo pod/schematic-operator-x ;;
  "apply -f -")
    [ -z "${STUB_APPLY_FAILS:-}" ] || quote
    jq -r '.metadata.namespace + "/" + .metadata.name + " " + (.data["uni-config"] | @base64d)' > "$STUB/uni-config" ;;
  "get pod kernel-0 -n tac-seatrials -o json")
    ready=False; if looks ready-looks "${STUB_READY_LOOKS:-0}"; then ready=True; fi
    jq -n --arg i "$(cat "$STUB/kernel")" --arg r "$ready" '{metadata: {}, spec: {containers: [{name: "sidecar", image: "other"}, {name: "kernel", image: $i}]},
      status: {conditions: [{type: "PodScheduled", status: "True"}, {type: "Ready", status: $r}]}} | '"${STUB_POD:-.}" ;;
  "rollout status deployment/schematic-operator -n tac-seatrials --timeout=30s") [ -z "${STUB_ROLLOUT_STUCK:-}" ] || quote ;;
  *) echo "unexpected kubectl $*" >&2; exit 3 ;;
esac
EOF
chmod +x "$tree"/{bin,ci,images,deploy}/* "$work/bin/kubectl" 2>/dev/null

jq -n --arg bad "$bad" --arg good "$good" '{project_id: "PINNED-IDENTITY", installation_id: "PINNED-IDENTITY", namespace: "tac-seatrials", owner_namespace: "owner-example",
  receipt_uid: "PINNED-IDENTITY", helm_revision: 2, current_image: $bad, approved_image: $good, deadline_seconds: 1500}' > "$work/pins.json"
approve() { # PINS-FILE [HASH]
  printf 'pins_sha256: "%s"\n' "${2-$(jq -cS . "$1" | sha256sum | cut -d' ' -f1)}" > "$tree/deploy/kernel-repair.yaml"
}
fresh() { # STATE: a new state directory: running (an operator with a pod), stopped, or none (no Deployment)
  rm -rf "$work/state"; mkdir "$work/state"
  echo "$bad" > "$work/state/kernel"
  case $1 in running) echo 1 > "$work/state/replicas"; echo pod > "$work/state/pods" ;; stopped) echo 0 > "$work/state/replicas" ;; esac
}
# repair [ENV=VALUE...]: runs the script over the state; $out and $status.
repair() {
  : > "$work/state/log"
  mkdir -p "$work/watched"
  rm -f "$tree/deploy/bootstrap/images.yaml"
  out=$(env -u FLEET_HEADS TMPDIR="$work/watched" CI_JOB_STARTED_AT="$(date -u +%FT%TZ)" PATH="$work/bin:$PATH" STUB="$work/state" STUB_RENDER="$work/render.yaml" KUBECONFIG="$work/kubeconfig" \
    KERNEL_REPAIR_PINS="$work/pins.json" RENDER_DIGEST="$(digest "$work/render.yaml")" UNI_CONFIG_DIGEST="sha256:synthetic" CI_PIPELINE_ID=3250000000 \
    CI_JOB_TIMEOUT=3600 OPERATOR_STOP_TIMEOUT=30 KERNEL_READY_TIMEOUT=30 OPERATOR_START_TIMEOUT=30 REPAIR_INTERVAL=0.05 "$@" \
    "$tree/deploy/repair-kernel.sh" repair 2>&1)
  status=$?
  if [[ "$out" == *SEKRIT* ]] || grep -v '^PASS repair receipt_uid=' <<<"$out" | grep -q PINNED-IDENTITY || grep -qE 'SEKRIT|PINNED-IDENTITY' "$work/state/log" || grep -rqs SEKRIT "$tree/deploy/bootstrap" "$work/watched"; then
    fail "the document, the pins or a tool's output is shown, an argument or in a file: $*"
  fi
  [ -z "$(ls -d /dev/shm/repair.* 2>/dev/null)" ] || fail "files are left in /dev/shm: $*"
}
writes() { grep -E '^kubectl (patch|apply)|^repair$|get pod kernel-0' "$work/state/log" | sed -E 's/.*"replicas":([01]).*/scale \1/; s/^kubectl apply.*/apply/; s/^kubectl get pod kernel-0.*/ready/' | uniq | xargs; }
replicas() { cat "$work/state/replicas" 2>/dev/null || echo none; }
stays="NOT REPAIRED: the operator (Deployment schematic-operator in tac-seatrials) stays stopped. Do not start it, and let no apply run."
unseen="NOT REPAIRED: the operator (Deployment schematic-operator in tac-seatrials) was not seen to stop and may still run. The release was not changed by this run. Let no apply run."
unstarted="NOT FINISHED: kernel is repaired, but the operator (Deployment schematic-operator in tac-seatrials) was not started. Let no apply run."
retry="Retry this job in this same pipeline, 3250000000, with the same pins: a repair that was cut short is applied again once it is five minutes old."

approve "$work/pins.json"
fresh running
repair STUB_POD_LOOKS=2 STUB_READY_LOOKS=2
check "a failed kernel is repaired in the documented order, waiting for the operator's pods and for kernel-0" \
  "$status $(writes) $(cat "$work/state/kernel")" "0 scale 0 apply repair ready scale 1 $good"
check "only the named volume is checked" "$(grep 'auth can-i get persistentvolumes' "$work/state/log")" "kubectl auth can-i get persistentvolumes/pvc-test"
check "the document diff recorded is applied as the Secret uni-config" "$(cat "$work/state/uni-config")" "tac-seatrials/uni-config document: SEKRIT"
[[ "$out" == *"kernel-0 is Ready on $good"*"repaired: the operator runs again"* && "$out" != *"NOT REPAIRED"* ]] && ok "it says so" || fail "it does not say so: [$out]"

fresh none
repair STUB_PV=pvc-fresh STUB_CLAIM_PV=pvc-fresh
check "the fresh claim selects its own volume" "$(grep 'auth can-i get persistentvolumes' "$work/state/log")" "kubectl auth can-i get persistentvolumes/pvc-fresh"
check "with no in-cluster operator the same repair starts none" "$status $(writes) $(replicas)" "0 apply repair ready none"
[[ "$out" == *"no operator to start: the next apply installs it"* ]] && ok "it says that the next apply installs it" || fail "no operator: [$out]"
fresh none
repair STUB_REPAIR_FAILS=1
[ "$status" = 1 ] && [[ "$out" == *"NOT REPAIRED: tac-seatrials has no in-cluster operator, and none was started. Let no apply run."*"$retry"* ]] &&
  ok "a failure with no in-cluster operator says that none was started" || fail "no operator, failed: $status [$out]"

# fails NAME STATE WRITES REASON [ENV=VALUE...]: a failure from the stop on does not start the operator, and says STATE and how to retry.
fails() {
  local name=$1 state=$2 want=$3 reason=$4; shift 4
  fresh running
  repair "$@"
  [ "$status" != 0 ] && [ "$(writes)" = "$want" ] && [[ "$out" == *"$reason"*"$state"*"$retry"* ]] &&
    ok "$name: the operator is not started, and the log says how it stands and how to retry" || fail "$name: status $status, writes [$(writes)], [$out]"
  [ "$(replicas)" != 1 ] || [[ "$*" == STUB_STOP_FAILS* ]] || fail "$name: the operator runs"
}
fails "the scale down fails" "$unseen" "scale 0" "was not scaled to zero" STUB_STOP_FAILS=1
fails "the operator's pod stays" "$unseen" "scale 0" "a pod of the operator is still there" STUB_POD_LOOKS=1000000 OPERATOR_STOP_TIMEOUT=1
fails "the operator's pods cannot be listed" "$unseen" "scale 0" "its pods cannot be listed" STUB_PODS_FORBIDDEN=1 OPERATOR_STOP_TIMEOUT=1
fails "the Secret is not applied" "$stays" "scale 0 apply" "the Secret uni-config was not applied" STUB_APPLY_FAILS=1
fails "the repair fails" "$stays" "scale 0 apply repair" "FAIL repair: refused" STUB_REPAIR_FAILS=1
fails "the job is cancelled during the repair" "$stays" "scale 0 apply repair" "3/5" STUB_REPAIR_KILLED=1
fails "kernel-0 is not Ready" "$stays" "scale 0 apply repair ready" "kernel-0 is not Ready on $good" STUB_READY_LOOKS=1000000 KERNEL_READY_TIMEOUT=1
fails "kernel-0 is Ready on another image" "$stays" "scale 0 apply repair ready" "kernel-0 is not Ready on $good" STUB_POD='.spec.containers[1].image = "other"' KERNEL_READY_TIMEOUT=1
fails "kernel-0 is being deleted" "$stays" "scale 0 apply repair ready" "kernel-0 is not Ready on $good" STUB_POD='.metadata.deletionTimestamp = "2026-12-22T00:00:00Z"' KERNEL_READY_TIMEOUT=1
fails "the scale up fails" "$unstarted" "scale 0 apply repair ready scale 1" "was not scaled up" STUB_START_FAILS=1
fresh stopped
repair
check "a retry over a stopped operator repairs and starts it" "$status $(writes) $(replicas)" "0 scale 0 apply repair ready scale 1 1"
fresh running
repair STUB_ROLLOUT_STUCK=1
[ "$status" = 1 ] && [ "$(replicas)" = 1 ] && [[ "$out" == *"kernel is repaired and the operator was started, but it is not up"* && "$out" != *"NOT "* && "$out" != *"Retry this job"* ]] &&
  ok "an operator that does not come up after a repair fails the job, without calling for another repair" || fail "rollout: $status [$out]"

# refuses NAME REASON [ENV=VALUE...]: refused before anything is changed; the operator still runs.
refuses() {
  local name=$1 reason=$2; shift 2
  fresh running
  repair "$@"
  [ "$status" != 0 ] && [ -z "$(writes)" ] && [ "$(replicas)" = 1 ] && [[ "$out" == *"refused: $reason"*"; nothing was changed by this run, and an operator that an earlier one stopped stays stopped: let no apply run ("* && "$out" != *"NOT REPAIRED"* ]] &&
    ok "refuses, with nothing changed: $name" || fail "$name: status $status, writes [$(writes)], [$out]"
}
refuses "the heads run" "the heads run repairs nothing" FLEET_HEADS=1
refuses "no pins variable" "no KERNEL_REPAIR_PINS" KERNEL_REPAIR_PINS=
refuses "another kube context" "kube context is gke_other" STUB_CONTEXT=gke_other
refuses "an installer with no repair" "bin/fresh-install does not accept the pins, or has no repair: usage:" STUB_OLD_INSTALLER=1
refuses "a deadline that leaves no time for the waits" "deadline_seconds must be a number from 1 to 1499," CI_JOB_TIMEOUT=1619
refuses "a nearly spent deadline" "too little time" CI_JOB_STARTED_AT="$(date -u -d '20 minutes ago' +%FT%TZ)"
refuses "an unreadable job start" "invalid CI_JOB_STARTED_AT" CI_JOB_STARTED_AT=bad
refuses "an account that may not read the receipt" "this account may not read" STUB_NO_RECEIPT=1
refuses "an unreadable receipt" "cannot confirm" STUB_RECEIPT_FAILS=1
refuses "a replaced receipt" "cannot confirm" STUB_RECEIPT_UID=replaced
refuses "a mutable receipt" "cannot confirm" STUB_IMMUTABLE=false
refuses "a replaced claim" "cannot confirm" STUB_CLAIM_UID=replaced
refuses "a claim bound to another volume" "cannot confirm" STUB_CLAIM_PV=pvc-other
refuses "an unnamed volume" "cannot confirm" STUB_PV=
refuses "an invalid volume name" "cannot confirm" STUB_PV='*' STUB_CLAIM_PV='*'
refuses "an account that may not read the named volume" "this account may not read" STUB_NO_VOLUMES=1
refuses "a set older than the deployed one" "this commit's set may not replace the deployed one" STUB_OLDER_SET=1
refuses "another document than diff's" "no uni-config" STUB_NO_DOCUMENT=1
refuses "a document that does not render" "the verified uni-config did not render" STUB_RENDER_FAIL=1
refuses "another render than diff's" "this render is" RENDER_DIGEST="$(digest "$work/render-bad.yaml")"
refuses "a document that pins another kernel" "this commit's document runs kernel $bad, not the approved $good" \
  STUB_RENDER="$work/render-bad.yaml" RENDER_DIGEST="$(digest "$work/render-bad.yaml")"
refuses "a document whose kernel is in another namespace" "this commit's document runs kernel with no image" \
  STUB_RENDER="$work/render-elsewhere.yaml" RENDER_DIGEST="$(digest "$work/render-elsewhere.yaml")"
refuses "no manifest" "kubectl did not make the Secret" STUB_CREATE_FAILS=1
refuses "an unreadable operator" "the operator's Deployment in tac-seatrials cannot be read" STUB_DEPLOYMENT_FORBIDDEN=1
approve "$work/pins.json" ""
refuses "no approved repair" "no repair is approved at this commit"
approve "$work/pins.json" "$(printf '%064d' 3)"
refuses "pins other than the approved ones" "KERNEL_REPAIR_PINS does not hold the pins this commit approves"
approve "$work/pins.json" latest
refuses "a malformed approval" "deploy/kernel-repair.yaml has no valid pins_sha256"
# altered NAME REASON JQ-FILTER: the pins so changed, and approved.
altered() {
  jq "$3" "$work/pins.json" > "$work/altered.json"; approve "$work/altered.json"
  refuses "$1" "$2" KERNEL_REPAIR_PINS="$work/altered.json"
}
altered "pins that name a pipeline" "the pins are not an object, or name a pipeline_id" '.pipeline_id = "3250000000"'
altered "pins that are a list" "the pins are not an object, or name a pipeline_id" '[.]'
altered "pins for another namespace" "the pins are for the namespace tac-other, not tac-seatrials" '.namespace = "tac-other"'
altered "pins the installer refuses" "bin/fresh-install does not accept the pins, or has no repair: FAIL pins: refused" '.unknown = 1'
altered "no deadline" "deadline_seconds must be a number" 'del(.deadline_seconds)'
altered "a deadline that is no number" "deadline_seconds must be a number" '.deadline_seconds = "1500"'
altered "a deadline that cannot cover the stop and interrupted attempt" "too little time" '.deadline_seconds = 330'
refuses "a future job start cannot extend the deadline" "too little time" KERNEL_REPAIR_PINS="$work/altered.json" CI_JOB_STARTED_AT="$(date -u -d '+1 hour' +%FT%TZ)"
altered "a deadline of zero" "deadline_seconds must be a number" '.deadline_seconds = 0'
altered "no approved image" "this commit's document runs kernel $good, not the approved" 'del(.approved_image)'

# idle: the apply job's check.
approve "$work/pins.json" ""
check "idle passes when pins_sha256 is empty" "$("$tree/deploy/repair-kernel.sh" idle 2>&1; echo $?)" 0
for hash in "$(printf '%064d' 0)" "$(jq -cS . "$work/pins.json" | sha256sum | cut -d' ' -f1)"; do
  approve "$work/pins.json" "$hash"
  out=$("$tree/deploy/repair-kernel.sh" idle 2>&1); status=$?
  [ "$status" = 1 ] && [[ "$out" == "refused: pins_sha256 is set in deploy/kernel-repair.yaml, so apply is held"* ]] &&
    ok "idle refuses both the hold and an approval" || fail "idle: $status [$out]"
done
approve "$work/pins.json" latest
"$tree/deploy/repair-kernel.sh" idle >/dev/null 2>&1 && fail "idle passes a malformed approval" || ok "idle refuses a malformed approval"
approve "$work/pins.json"
out=$("$tree/deploy/repair-kernel.sh" 2>&1); status=$?
check "no mode is a usage error" "$status" 2

[ "$failures" = 0 ] && echo "all passed" || { echo "$failures failed"; exit 1; }
