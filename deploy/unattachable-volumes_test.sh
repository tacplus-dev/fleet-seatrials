#!/usr/bin/env bash
# Copyright (c) 2026 Jody Scott
# SPDX-License-Identifier: Apache-2.0
#
# Only the specifically refused, unbound claim and the never-started pod may
# be replaced. Check both API preconditions with a stub kubectl.
#
#   deploy/unattachable-volumes_test.sh
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
platform=$("$here/namespaces.sh" platform)
mkdir -p "$work/bin" "$work/pods"
cat > "$work/bin/kubectl" <<STUB
#!/usr/bin/env bash
echo "\$*" >> "\$STUB_LOG"
case "\$*" in
  "config current-context") echo "\${STUB_CONTEXT:-gke_tacplus-dev_us-central1-a_dev}" ;;
  "get events -n $platform --field-selector reason=ProvisioningFailed -o json") cat "\${STUB_CLAIM_EVENTS:-$work/none.json}" ;;
  "get persistentvolumeclaims -n $platform -o json") cat "$work/claims.json" ;;
  "get pods -n $platform -o json") (cd "$work/pods" && jq -s '{items: .}' *) ;;
  "delete --raw=/api/v1/namespaces/$platform/"*" -f -")
    name=\${2##*/}
    version=123
    if [ -f "$work/pods/\$name" ]; then version=\$(jq -r .metadata.resourceVersion "$work/pods/\$name"); fi
    jq -e --arg id "uid-\$name" --arg rv "\$version" '.kind=="DeleteOptions" and .apiVersion=="v1" and
      .preconditions == {uid:\$id,resourceVersion:\$rv}' >/dev/null || exit 4
    if [ "\$name" = eventbus0-y ] && [ -f "$work/next-pod" ]; then
      mv "$work/next-pod" "$work/pods/\$name"
      mv "$work/next-claims" "$work/claims.json"
      exit 5
    fi
    [ "\${CONFLICT:-}" != "\$name" ] || exit 5 ;;
  *) echo "unexpected kubectl \$*" >&2; exit 3 ;;
esac
STUB
chmod +x "$work/bin/kubectl"

failures=0
ok() { echo "ok   $*"; }
fail() { echo "FAIL $*"; failures=$((failures + 1)); }
echo '{"items":[]}' > "$work/none.json"
# A new pod can mount an older disk. Its lack of restarts does not make that disk empty.
jq -n '{metadata: {name: "eventbus0-y", uid: "uid-eventbus0-y", resourceVersion: "123", creationTimestamp: "2026-12-01T00:00:00Z"}, status: {phase: "Pending", containerStatuses: []},
        spec: {volumes: [{name: "data", persistentVolumeClaim: {claimName: "eventbus0-data"}}, {name: "history", persistentVolumeClaim: {claimName: "data-other-0"}}]}}' > "$work/pods/eventbus0-y"
jq -n '{metadata: {name: "gateway0-z", uid: "uid-gateway0-z", resourceVersion: "123"}, status: {phase: "Pending", containerStatuses: []},
        spec: {volumes: [{name: "data", persistentVolumeClaim: {claimName: "gateway0-data"}}]}}' > "$work/pods/gateway0-z"
jq -n '{items: [{metadata: {name: "data-other-0", uid: "uid-data-other-0", resourceVersion: "123"}, spec: {volumeName:"previous-data"}, status: {phase: "Bound"}},
                {metadata: {name: "eventbus0-data", uid: "uid-eventbus0-data", resourceVersion: "123"}, spec: {accessModes: ["ReadWriteOnce"], storageClassName: "hyperdisk-balanced"}, status: {phase: "Pending"}},
                {metadata: {name: "gateway0-data", uid: "uid-gateway0-data", resourceVersion: "123"}, spec: {accessModes: ["ReadWriteOnce"], storageClassName: "hyperdisk-balanced"}, status: {phase: "Pending"}}]}' > "$work/claims.json"
jq -n '{items: [{reason: "ProvisioningFailed", message: "failed to provision volume with StorageClass \"hyperdisk-balanced\": rpc error: code = InvalidArgument desc = disk size 2 GiB is below the minimum",
                 involvedObject: {kind: "PersistentVolumeClaim", name: "eventbus0-data", uid: "uid-eventbus0-data"}},
                {reason: "ProvisioningFailed", message: "an old refusal", involvedObject: {kind: "PersistentVolumeClaim", name: "data-other-0", uid: "uid-data-other-0"}}]}' > "$work/claim-events.json"

# run EVENTS [VAR=VALUE...]: the script's output in $out, its exit in $rc, kubectl's calls in $work/log.
run() {
  local events=$1; shift
  : > "$work/log"
  out=$(env PATH="$work/bin:$PATH" STUB_LOG="$work/log" STUB_CLAIM_EVENTS="$events" "$@" "$here/unattachable-volumes.sh" 2>&1)
  rc=$?
}
deleted() { grep '^delete ' "$work/log" | sed "s|--raw=/api/v1/namespaces/$platform/persistentvolumeclaims/|persistentvolumeclaim |; s|--raw=/api/v1/namespaces/$platform/pods/|pod |; s/ -f -//" | tr '\n' ';'; }

# The mixed pod mounts an unrelated bound claim with an old refusal.
run "$work/claim-events.json"
[ "$rc" = 0 ] && [ "$(deleted)" = "delete persistentvolumeclaim eventbus0-data;delete pod eventbus0-y;" ] &&
  ok "a pod whose claim was never provisioned loses the claim and is deleted; a new claim and a bound one are left" ||
  fail "never provisioned: [$(deleted)] rc=$rc out=[$out]"
[[ "$out" == *"eventbus0-y has never started: its claim eventbus0-data was never provisioned (no disk)"* ]] &&
  ok "it says the claim was never provisioned" || fail "the reason: [$out]"
jq '.items |= map(select(.involvedObject.name == "data-other-0"))' "$work/claim-events.json" > "$work/old-refusal.json"
run "$work/old-refusal.json"
[ "$rc" = 0 ] && [ -z "$(deleted)" ] && ok "a recreated pod keeps its previously bound disk" || fail "bound claim: [$(deleted)]"
# Binding or replacing the claim after inspection must prevent pod deletion.
run "$work/claim-events.json" CONFLICT=eventbus0-data
[ "$rc" != 0 ] && [ "$(deleted)" = "delete persistentvolumeclaim eventbus0-data;" ] &&
  ok "a claim conflict stops cleanup before pod deletion" || fail "conflict: [$(deleted)] rc=$rc"
run "$work/claim-events.json" CONFLICT=eventbus0-y
[ "$rc" = 5 ] && [ "$(deleted)" = "delete persistentvolumeclaim eventbus0-data;delete pod eventbus0-y;" ] &&
  ok "pod version conflict after claim deletion stops this attempt" || fail "pod conflict: [$(deleted)] rc=$rc"
cp "$work/claims.json" "$work/original.json"
cp "$work/pods/eventbus0-y" "$work/original-pod"
# For an unscheduled pod, the refused claim can disappear before a status
# update invalidates the pod's resourceVersion. Only retry that same pod.
for race in gone new-pod started new-claim finalizer-lag new-claim-running conflict-again; do
  change=.
  claims='del(.items[1])'
  conflict=
  case $race in
    new-pod) change='.metadata.uid="replacement"' ;;
    started) change='.status.containerStatuses=[{restartCount:1}]' ;;
    new-claim) claims='.items[1].metadata += {uid:"replacement",resourceVersion:"124"}' ;;
    finalizer-lag) claims='.items[1].metadata += {resourceVersion:"124",deletionTimestamp:"2026-12-01T01:00:00Z",finalizers:["kubernetes.io/pvc-protection"]}' ;;
    new-claim-running)
      claims='.items[1].metadata.uid="replacement" | .items[1].status.phase="Bound"'
      change='.status.containerStatuses=[{state:{running:{}}}]' ;;
    conflict-again) conflict=eventbus0-y ;;
  esac
  jq ".metadata.resourceVersion=\"125\" | $change" "$work/original-pod" > "$work/next-pod"
  jq "$claims" "$work/original.json" > "$work/next-claims"
  run "$work/claim-events.json" CONFLICT="$conflict"
  expected="delete persistentvolumeclaim eventbus0-data;delete pod eventbus0-y;"
  want=5
  case $race in
    gone|new-claim|finalizer-lag) expected="${expected}delete pod eventbus0-y;"; want=0 ;;
    conflict-again) expected="${expected}delete pod eventbus0-y;" ;;
  esac
  if [ "$rc" = "$want" ] && [ "$(deleted)" = "$expected" ]; then
    ok "pod conflict with $race"
  else
    fail "$race: [$(deleted)] rc=$rc [$out]"
  fi
  cp "$work/original-pod" "$work/pods/eventbus0-y"
  cp "$work/original.json" "$work/claims.json"
done
# A scheduled pod can keep the terminating claim open between runs.
jq '(.items[] | select(.metadata.name == "eventbus0-data").metadata) +=
    {resourceVersion:"124", deletionTimestamp:"2026-12-01T01:00:00Z", finalizers:["kubernetes.io/pvc-protection"]}'   "$work/original.json" > "$work/claims.json"
jq '.metadata.resourceVersion="125"' "$work/original-pod" > "$work/pods/eventbus0-y"
run "$work/claim-events.json"
[ "$rc" = 0 ] && [ "$(deleted)" = "delete pod eventbus0-y;" ] &&
  ok "retry uses fresh pod version without deleting the terminating claim again" || fail "retry: [$(deleted)] rc=$rc [$out]"
for when in '2026-12-01T01:00:01Z' '2026-12-01T01:00:00Z' ''; do
  jq --arg when "$when" '.metadata.creationTimestamp=$when | .metadata.uid="replacement"' "$work/original-pod" > "$work/pods/eventbus0-y"
  run "$work/claim-events.json"
  [ "$rc" = 0 ] && [ -z "$(deleted)" ] && ok "no retry for a replacement or ambiguous pod ($when)" || fail "replacement: [$(deleted)]"
done
mv "$work/original-pod" "$work/pods/eventbus0-y"
jq '(.items[].metadata.finalizers) = []' "$work/claims.json" > "$work/no-protection.json"
mv "$work/no-protection.json" "$work/claims.json"
run "$work/claim-events.json"
[ "$rc" = 0 ] && [ -z "$(deleted)" ] && [[ "$out" == *"no eligible refused claims"* ]] &&
  ok "no retry when PVC protection is absent" || fail "unprotected: [$(deleted)]"

# Installer and member claims have independent ownership. A volume selector
# or a missing storage class leaves the provisioning source uncertain.
for change in '.spec.accessModes = ["ReadWriteOncePod"]' '.spec.accessModes = null' \
    '.spec.selector = {matchLabels:{store:"existing"}}' '.spec.storageClassName = ""' '.spec.storageClassName = null' \
    '.spec.volumeName = "existing"' '.spec.dataSource = {}' '.spec = null' '.metadata.resourceVersion = null' '.status.phase = "Bound"'; do
  jq "(.items[] | select(.metadata.name == \"eventbus0-data\")) |= ($change)" "$work/original.json" > "$work/claims.json"
  run "$work/claim-events.json"
  [ "$rc" = 0 ] && [ -z "$(deleted)" ] && ok "preserved $change" || fail "ambiguous $change: [$(deleted)] rc=$rc"
done
mv "$work/original.json" "$work/claims.json"
# A shared claim or a pod with previous container activity is ambiguous.
cp "$work/pods/eventbus0-y" "$work/initial-pod"
jq '.metadata = {name:"second",uid:"uid-second",resourceVersion:"123"}' "$work/initial-pod" > "$work/pods/second"
run "$work/claim-events.json"
[ "$rc" = 0 ] && [ -z "$(deleted)" ] && ok "shared claim left alone" || fail "shared: [$(deleted)] rc=$rc"
mv "$work/pods/second" "$work/second"
jq '.status.containerStatuses = [{restartCount:1}]' "$work/initial-pod" > "$work/pods/eventbus0-y"
run "$work/claim-events.json"
[ "$rc" = 0 ] && [ -z "$(deleted)" ] && ok "pod that has run left alone" || fail "previous run: [$(deleted)] rc=$rc"
mv "$work/initial-pod" "$work/pods/eventbus0-y"
# A claim with the same name and a new UID must not inherit the refusal.
jq '.items |= map(.involvedObject.uid = "uid-of-the-one-before")' "$work/claim-events.json" > "$work/claim-events-before.json"
run "$work/claim-events-before.json"
[ "$rc" = 0 ] && [ -z "$(deleted)" ] && ok "a recreated claim and its pod are preserved after a stale event" ||
  fail "predecessors' events: rc=$rc [$(deleted)] [$out]"
run "$work/none.json"
[ "$rc" = 0 ] && [ -z "$(deleted)" ] && [[ "$out" == *"no eligible refused claims in $platform"* ]] &&
  ok "with no such event nothing is deleted" || fail "no event: rc=$rc [$(deleted)] [$out]"
run "$work/claim-events.json" STUB_CONTEXT=gke_tacplus-dev_us-central1-a_other
[ "$rc" != 0 ] && [ -z "$(deleted)" ] && [[ "$out" == *"not gke_tacplus-dev_us-central1-a_dev"* ]] &&
  ok "another cluster's context is refused" || fail "another context: rc=$rc [$out]"

[ "$failures" -eq 0 ] && echo "all unattachable-volumes tests passed" || { echo "$failures failed"; exit 1; }
