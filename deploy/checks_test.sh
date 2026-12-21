#!/usr/bin/env bash
# Copyright (c) 2026 Jody Scott
# SPDX-License-Identifier: Apache-2.0
#
# Tests deploy/checks.sh against stub kubectl, curl and openssl (and the real
# opa, jq and yq): each check passes on a healthy fleet and fails, saying
# what, on a pod not Ready, a certificate near expiry or that does not verify,
# an empty JWKS or a foreign issuer, a provider missing or sent to the wrong
# IdP, and a routing policy that sends a claim to the wrong tenant. The pods
# check reads the platform namespace operator.yaml names (deploy/namespaces.sh,
# #4), the one the deploy account may read; tenant-pods reads each tenant
# namespace's (restore's too, #85), and fails, saying so, where
# the deploy account may not. Both count no finished pod: a Job's that
# Succeeded, or one Failed that its controller has replaced, which they name (#96).
# Both require each Deployment and StatefulSet to have the replicas it wants Ready, not
# only the pods that exist (#141: an evicted gateway never replaced left none), one
# that wants none aside, and fail, saying so, where the deploy account may not read them.
#
#   deploy/checks_test.sh
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin" "$work/http"
platform=$("$here/namespaces.sh" platform)
alpha=$platform-741kqltx beta=$platform-ewqybj38 restore=$platform-00000002

# kubectl answers for the platform namespace, and for a tenant namespace only
# where STUB_TENANTS holds its pods: elsewhere the deploy account is forbidden,
# as it is in the tenant namespaces until deploymentproxy binds it there. -A
# would be forbidden. Deployments and StatefulSets the same, from STUB_WORKLOADS
# and STUB_TENANTS' NAMESPACE.workloads.json.
cat > "$work/bin/kubectl" <<EOF
#!/usr/bin/env bash
case "\$*" in
  "get pods -n $platform -o json") cat "\$STUB_PODS" ;;
  "get pods -n $platform-"*" -o json")
    [ -f "\$STUB_TENANTS/\$4.json" ] && exec cat "\$STUB_TENANTS/\$4.json"
    echo "Error from server (Forbidden): pods is forbidden: User \"seatrials-deploy@tacplus-dev.iam.gserviceaccount.com\" cannot list resource \"pods\" in API group \"\" in the namespace \"\$4\"" >&2
    exit 1 ;;
  "get deployments,statefulsets -n $platform -o json")
    [ -f "\$STUB_WORKLOADS" ] && exec cat "\$STUB_WORKLOADS"
    echo "Error from server (Forbidden): deployments.apps is forbidden: User \"seatrials-deploy@tacplus-dev.iam.gserviceaccount.com\" cannot list resource \"deployments\" in API group \"apps\" in the namespace \"$platform\"" >&2
    exit 1 ;;
  "get deployments,statefulsets -n $platform-"*" -o json")
    [ -f "\$STUB_TENANTS/\$4.workloads.json" ] && exec cat "\$STUB_TENANTS/\$4.workloads.json"
    echo "Error from server (Forbidden): deployments.apps is forbidden: User \"seatrials-deploy@tacplus-dev.iam.gserviceaccount.com\" cannot list resource \"deployments\" in API group \"apps\" in the namespace \"\$4\"" >&2
    exit 1 ;;
  "get events -n $alpha --field-selector involvedObject.name=stratum-alpha-0 -o json")
    echo '{"items":[{"type":"Warning","reason":"BackOff","message":"Back-off restarting failed container stratum","lastTimestamp":"2026-11-28T17:00:00Z"}]}' ;;
  "logs -n $alpha stratum-alpha-0 --all-containers --previous --tail=12") echo "stratum: no seed member answers" ;;
  "get events -n $platform --field-selector involvedObject.name=gateway0-b -o json")
    echo '{"items":[{"type":"Warning","reason":"FailedMount","message":"MountVolume.SetUp failed for volume \"tls\": secret \"gateway-tls\" not found","lastTimestamp":"2026-11-26T23:00:00Z"},{"type":"Normal","reason":"Pulled","message":"pulled"}]}' ;;
  "logs -n $platform gateway0-b --all-containers --previous --tail=12")
    [ -n "\${STUB_NO_PREVIOUS:-}" ] && exit 1; echo "gateway: no certificate at /tls/tls.crt" ;;
  "logs -n $platform gateway0-b --all-containers --tail=12") echo "gateway: the run that is" ;;
  *) echo "unexpected kubectl \$*" >&2; exit 3 ;;
esac
EOF
cat > "$work/bin/curl" <<'EOF'
#!/usr/bin/env bash
data="" url=""
while [ $# -gt 0 ]; do
  case "$1" in -d) data=$2; shift 2 ;; -X|-H) shift 2 ;; -*) shift ;; *) url=$1; shift ;; esac
done
path=${url#https://*/}
[ -n "$data" ] && [ "$path" = oauth/Auth/Authorize ] && path="$path-$(jq -r .provider_index <<<"$data")"
f="$STUB_HTTP/$(tr '/' '_' <<<"$path")"
[ -f "$f" ] || exit 22
cat "$f"
EOF
cat > "$work/bin/openssl" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  s_client*) [ "${STUB_VERIFY:-ok}" = ok ] && echo PEM ;;
  "x509") read -r l; [ "$l" = PEM ] && echo PEM ;;
  *-checkend*) [ "${STUB_EXPIRING:-}" != 1 ] ;;
  *-subject*) echo "subject=CN=seatrials.tacplus.dev"; echo "notAfter=Jan 23 07:22:18 2027 GMT" ;;
esac
EOF
chmod +x "$work/bin/"*

pod() { # NAMESPACE NAME PHASE READY
  jq -n --arg ns "$1" --arg n "$2" --arg p "$3" --arg r "$4" \
    '{metadata: {namespace: $ns, name: $n}, spec: {containers: [{name: "app"}]}, status: {phase: $p, conditions: [{type: "Ready", status: $r}]}}'
}
{ pod "$platform" kernel0-a Running True; pod "$platform" tenantecho-1 Running True
  pod "$platform" job-x Succeeded False; } | jq -s '{items: .}' > "$work/pods-ok.json"
{ pod "$platform" kernel0-a Running True
  pod "$platform" gateway0-b Running False | jq '.status.containerStatuses = [{name: "gateway", ready: false, restartCount: 13,
    state: {waiting: {reason: "CrashLoopBackOff", message: "back-off 5m0s restarting failed container"}},
    lastState: {terminated: {reason: "Error", exitCode: 1}}}]'; } | jq -s '{items: .}' > "$work/pods-bad.json"
echo '{"items": []}' > "$work/pods-none.json"
# The issue's case (#141): the kernel Ready, the gateway's only pod evicted and never replaced.
{ pod "$platform" kernel0-a Running True
  pod "$platform" gateway0-old Failed False | jq '.status.reason = "Evicted"'; } | jq -s '{items: .}' > "$work/pods-evicted.json"

workload() { # KIND NAME WANT(a number, or null: unset) READY(a number, or null: none yet)
  jq -n --arg k "$1" --arg n "$2" --argjson w "$3" --argjson r "$4" \
    '{kind: $k, metadata: {name: $n, generation: 2}, spec: {replicas: $w},
      status: ({observedGeneration: 2, replicas: $r, readyReplicas: $r, availableReplicas: $r, updatedReplicas: $r}
        + if $k == "StatefulSet" then {currentRevision: "r2", updateRevision: "r2"} else {} end)} | del(.. | nulls)'
}
workloads() { jq -s '{kind: "List", items: .}'; }
{ workload StatefulSet kernel0 1 1; workload Deployment tenantecho 1 1; } | workloads > "$work/workloads-ok.json"
{ workload StatefulSet kernel0 1 1; workload Deployment gateway0 1 null; } | workloads > "$work/workloads-evicted.json"
{ workload StatefulSet kernel0 2 1; workload Deployment tenantecho 1 1; } | workloads > "$work/workloads-short.json"
{ workload StatefulSet kernel0 1 1; workload Deployment tenantecho 1 1; workload Deployment zero 0 null; } |
  workloads > "$work/workloads-zero.json"
{ workload StatefulSet kernel0 1 1; workload Deployment tenantecho null null; } | workloads > "$work/workloads-unset.json"
{ workload StatefulSet kernel0 1 1; workload Deployment tenantecho 1 2; } | workloads > "$work/workloads-surge.json"

# The tenant namespaces' pods: each tenant's Stratum, doppelganger and
# tenantecho, nothing in restore's.
mkdir -p "$work/tenants-ok" "$work/tenants-bad" "$work/tenants-empty" "$work/tenants-forbidden"
for t in alpha:"$alpha" beta:"$beta"; do
  { pod "${t#*:}" "stratum-${t%%:*}-0" Running True; pod "${t#*:}" doppelganger-7d9f-x2 Running True
    pod "${t#*:}" tenantecho-5c4b-q8 Running True; } | jq -s '{items: .}' > "$work/tenants-ok/${t#*:}.json"
  { workload StatefulSet "stratum-${t%%:*}" 1 1; workload Deployment doppelganger 1 1; workload Deployment tenantecho 1 1; } |
    workloads > "$work/tenants-ok/${t#*:}.workloads.json"
done
echo '{"items": []}' > "$work/tenants-ok/$restore.json"
echo '{"kind": "List", "items": []}' > "$work/tenants-ok/$restore.workloads.json"
cp "$work/tenants-ok/"* "$work/tenants-bad/"
{ pod "$alpha" stratum-alpha-0 Running False | jq '.status.containerStatuses = [{name: "stratum", ready: false, restartCount: 4,
    state: {waiting: {reason: "CrashLoopBackOff", message: "back-off 2m40s restarting failed container"}},
    lastState: {terminated: {reason: "Error", exitCode: 2}}}]'
  pod "$alpha" doppelganger-7d9f-x2 Running True; pod "$alpha" tenantecho-5c4b-q8 Running True; } |
  jq -s '{items: .}' > "$work/tenants-bad/$alpha.json"
cp "$work/tenants-ok/"* "$work/tenants-empty/"
echo '{"items": []}' > "$work/tenants-empty/$beta.json"
{ workload StatefulSet stratum-beta 1 null; workload Deployment doppelganger 1 null; workload Deployment tenantecho 1 null; } |
  workloads > "$work/tenants-empty/$beta.workloads.json"
cp "$work/tenants-ok/$platform-"* "$work/tenants-forbidden/"; rm "$work/tenants-forbidden/$beta."*json
# The deploy account reads the pods but not the Deployments and StatefulSets (deploymentproxy's reader Role).
mkdir -p "$work/tenants-pods-only" "$work/tenants-stratum-gone"
cp "$work/tenants-ok/"* "$work/tenants-pods-only/"; rm "$work/tenants-pods-only/"*.workloads.json
# The same, alpha's first pod not Ready: the pods are still judged where the workloads cannot be read.
mkdir -p "$work/tenants-pods-only-notready"; cp "$work/tenants-pods-only/"* "$work/tenants-pods-only-notready/"
jq '.items[0].status.conditions |= map(if .type == "Ready" then .status = "False" else . end)' \
  "$work/tenants-pods-only/$alpha.json" > "$work/tenants-pods-only-notready/$alpha.json"
# alpha's Stratum pod gone and not remade: its doppelganger and tenantecho Ready.
cp "$work/tenants-ok/"* "$work/tenants-stratum-gone/"
jq '.items |= map(select(.metadata.name | startswith("stratum") | not))' "$work/tenants-ok/$alpha.json" > "$work/tenants-stratum-gone/$alpha.json"
{ workload StatefulSet stratum-alpha 1 0; workload Deployment doppelganger 1 1; workload Deployment tenantecho 1 1; } |
  workloads > "$work/tenants-stratum-gone/$alpha.workloads.json"
# Failed pods their Deployment already replaced, kept until pod GC (seatrials deploys U and V, 2026-11-29: #96).
mkdir -p "$work/tenants-stale" "$work/tenants-only-failed"
cp "$work/tenants-ok/"* "$work/tenants-stale/"
{ cat "$work/tenants-ok/$alpha.json" | jq -c '.items[]'
  pod "$alpha" doppelganger-db58d6f7b-vxnck Failed False | jq '.status.reason = "Evicted"'
  pod "$alpha" tenantecho-79d5646fcc-gxjh4 Failed False; } | jq -s '{items: .}' > "$work/tenants-stale/$alpha.json"
cp "$work/tenants-ok/"* "$work/tenants-only-failed/"
pod "$beta" doppelganger-684f859f64-p46bv Failed False | jq '.status.reason = "Evicted"' | jq -s '{items: .}' \
  > "$work/tenants-only-failed/$beta.json"
cp "$work/tenants-empty/$beta.workloads.json" "$work/tenants-only-failed/"

h=$work/http
echo '{"issuer":"https://seatrials.tacplus.dev","jwks_uri":"https://seatrials.tacplus.dev/.well-known/jwks.json"}' \
  > "$h/.well-known_openid-configuration"
echo '{"keys":[{"kty":"EC","kid":"k1"}]}' > "$h/.well-known_jwks.json"
echo '{"providers":[{"name":"Google"},{"name":"Microsoft","providerIndex":1},{"name":"Apple","providerIndex":2},
  {"name":"Test Google","providerIndex":3},{"name":"Test Microsoft","providerIndex":4},{"name":"Test Apple","providerIndex":5}]}' \
  > "$h/oauth_Auth_ListProviders"
for i in 3:google 4:microsoft 5:apple; do
  echo "{\"redirectUrl\":\"https://idp.test.tacplus.dev:8443/realms/${i#*:}/protocol/openid-connect/auth?client_id=tacplus-dev&state=s\"}" \
    > "$h/oauth_Auth_Authorize-${i%%:*}"
done
echo '{"redirectUrl":"https://accounts.google.com/o/oauth2/v2/auth?client_id=1038314073791-777evp53ndtuopfukbhla2kvbqpl3onq.apps.googleusercontent.com&state=s"}' \
  > "$h/oauth_Auth_Authorize-0"
echo '{"redirectUrl":"https://login.microsoftonline.com/common/oauth2/v2.0/authorize?client_id=deee63f8-1d3b-46c8-aa3a-f7b2d7eb3f85&state=s"}' \
  > "$h/oauth_Auth_Authorize-1"
echo '{"redirectUrl":"https://appleid.apple.com/auth/authorize?client_id=dev.tacplus.seatrials.web&state=s"}' \
  > "$h/oauth_Auth_Authorize-2"

# The routing policy as the operator renders it into the bootstrap config.
rego() { # ALPHA_DOMAIN
  cat <<EOF
package entitlements.tenants

default namespace := ""

namespace := "/tenants/alpha" if {
	input.claims.provider_iss == "https://accounts.google.com"
	input.claims["email_domain"] == "$1"
}

namespace := "/tenants/alpha" if {
	input.claims.provider_iss == "https://idp.test.tacplus.dev:8443/realms/google"
	input.claims["email_domain"] == "alpha.test"
}

namespace := "/tenants/beta" if {
	input.claims.provider_iss == "https://login.microsoftonline.com/common/v2.0"
	input.claims["tid"] == "ec3604c3-01c7-4537-aa2b-c39874000664"
}

namespace := "/tenants/beta" if {
	input.claims.provider_iss == "https://idp.test.tacplus.dev:8443/realms/microsoft"
	input.claims["email_domain"] == "beta.test"
}
EOF
}
mkdir -p "$work/configs-text" "$work/configs-b64" "$work/configs-wrong" "$work/configs-none"
echo 'kind: other' > "$work/configs-text/a.yaml"
rego seabeam.net | jq -Rs '{opa: {files: [{name: "namespace.rego", content: .}]}}' | yq -P > "$work/configs-text/bootstrap0.yaml"
rego seabeam.net | base64 | tr -d '\n' | jq -Rs '{opa: {files: [{name: "namespace.rego", content: .}]}}' |
  yq -P > "$work/configs-b64/bootstrap0.yaml"
rego example.com | jq -Rs '{files: [{content: .}]}' | yq -P > "$work/configs-wrong/bootstrap0.yaml"
echo 'kind: other' > "$work/configs-none/bootstrap0.yaml"

failures=0
# run NAME WANT(pass|fail) EXPECT CHECK... [-- VAR=VALUE...]: EXPECT must be in the output.
run() {
  local name=$1 want=$2 expect=$3 out status; shift 3
  local args=() envs=()
  while [ $# -gt 0 ] && [ "$1" != -- ]; do args+=("$1"); shift; done
  [ "${1:-}" = -- ] && { shift; envs=("$@"); }
  out=$(env PATH="$work/bin:$PATH" STUB_PODS="$work/pods-ok.json" STUB_WORKLOADS="$work/workloads-ok.json" STUB_TENANTS="$work/tenants-ok" STUB_HTTP="$work/http" "${envs[@]}" \
    "$here/checks.sh" "${args[@]}" 2>&1)
  status=$?
  if { [ "$want" = pass ] && [ "$status" -ne 0 ]; } || { [ "$want" = fail ] && [ "$status" -eq 0 ]; } ||
     [[ "$out" != *"$expect"* ]]; then
    echo "FAIL $name: status=$status out=[$out]"; failures=$((failures + 1)); return
  fi
  echo "ok   $name"
}

run "pods: all Ready (finished Jobs aside), in $platform" pass "all 2 Ready" pods
run "pods: one not Ready" fail "$platform/gateway0-b" pods -- STUB_PODS="$work/pods-bad.json"
run "pods: a pod not Ready says its container's state and restarts" fail \
  "gateway: waiting, CrashLoopBackOff: back-off 5m0s restarting failed container, 13 restarts, the last ended Error (exit 1)" pods -- STUB_PODS="$work/pods-bad.json"
run "pods: and its last warning event" fail 'event FailedMount: MountVolume.SetUp failed for volume "tls": secret "gateway-tls" not found' pods -- STUB_PODS="$work/pods-bad.json"
run "pods: and its last log lines" fail "log| gateway: no certificate at /tls/tls.crt" pods -- STUB_PODS="$work/pods-bad.json"
run "pods: the running log when the ended run's cannot be had" fail "log| gateway: the run that is" pods -- STUB_PODS="$work/pods-bad.json" STUB_NO_PREVIOUS=1
run "pods: none at all" fail "none in $platform" pods -- STUB_PODS="$work/pods-none.json"
run "pods: the Ready pods are named" pass "all 2 Ready in $platform: kernel0-a, tenantecho-1" pods
run "pods: no tenant namespace read" pass "all 2 Ready" pods -- STUB_TENANTS="$work/tenants-forbidden"
run "pods: every workload has its replicas Ready, each named" pass \
  "ok   pods: every workload has its replicas Ready in $platform: deployment/tenantecho 1/1, statefulset/kernel0 1/1" pods
run "pods: a workload whose only pod was evicted and not replaced (#141)" fail \
  "FAIL pods: workloads short of Ready replicas in $platform:
       deployment/gateway0 (0 of 1 Ready)" pods -- STUB_PODS="$work/pods-evicted.json" STUB_WORKLOADS="$work/workloads-evicted.json"
run "pods: and the evicted pod is still named, not counted" fail \
  "terminated, not counted: $platform/gateway0-old (Failed, Evicted)" pods -- STUB_PODS="$work/pods-evicted.json" STUB_WORKLOADS="$work/workloads-evicted.json"
run "pods: a StatefulSet that wants 2 with 1 Ready" fail "statefulset/kernel0 (1 of 2 Ready)" pods -- STUB_WORKLOADS="$work/workloads-short.json"
run "pods: a workload that wants 0 replicas is not required" pass \
  "every workload has its replicas Ready in $platform: deployment/tenantecho 1/1, statefulset/kernel0 1/1" pods -- STUB_WORKLOADS="$work/workloads-zero.json"
run "pods: replicas unset is 1" fail "deployment/tenantecho (0 of 1 Ready)" pods -- STUB_WORKLOADS="$work/workloads-unset.json"
run "pods: a surge can still contain the old replica" fail "deployment/tenantecho" pods -- STUB_WORKLOADS="$work/workloads-surge.json"
for change in '.status.observedGeneration = 1' '.status.updatedReplicas = 0' '.status.availableReplicas = 0' '.status.replicas = 2' 'del(.metadata.generation)'; do
  jq ".items[1] |= ($change)" "$work/workloads-ok.json" > "$work/stale.json"
  run "pods: Ready, but the rollout is incomplete ($change)" fail "deployment/tenantecho" pods -- STUB_WORKLOADS="$work/stale.json"
done
for change in '.status.currentRevision = "r1"' 'del(.status.updateRevision, .status.currentRevision)'; do
  jq ".items[0] |= ($change)" "$work/workloads-ok.json" > "$work/stale.json"
  run "pods: StatefulSet has no matching revision ($change)" fail "statefulset/kernel0" pods -- STUB_WORKLOADS="$work/stale.json"
done
mkdir "$work/tenants-stale-revision"
cp "$work/tenants-ok/"* "$work/tenants-stale-revision/"
jq '.items[0].status.currentRevision = "r1"' "$work/tenants-ok/$alpha.workloads.json" > "$work/tenants-stale-revision/$alpha.workloads.json"
run "tenant-pods: prior Stratum revision serving" fail "statefulset/stratum-alpha" tenant-pods -- STUB_TENANTS="$work/tenants-stale-revision"
run "pods: a pod not Ready and its workload short both said" fail "statefulset/kernel0 (1 of 2 Ready)" pods -- \
  STUB_PODS="$work/pods-bad.json" STUB_WORKLOADS="$work/workloads-short.json"
run "tenant-pods: a tenant's pods all Ready, named in its namespace" pass \
  "tenant-pods: all 3 Ready in $alpha: doppelganger-7d9f-x2, stratum-alpha-0, tenantecho-5c4b-q8" tenant-pods
run "tenant-pods: the other tenant's" pass "all 3 Ready in $beta: doppelganger-7d9f-x2, stratum-beta-0, tenantecho-5c4b-q8" tenant-pods
run "tenant-pods: restore's runs nothing, and says so" pass "tenant-pods: none in $restore (nothing runs there" tenant-pods
run "tenant-pods: the platform namespace is not among them" pass "" tenant-pods -- STUB_PODS=/nonexistent
run "tenant-pods: one not Ready" fail "FAIL tenant-pods: not Ready in $alpha:" tenant-pods -- STUB_TENANTS="$work/tenants-bad"
run "tenant-pods: it names the pod" fail "$alpha/stratum-alpha-0 (Running)" tenant-pods -- STUB_TENANTS="$work/tenants-bad"
run "tenant-pods: the other namespaces still checked" fail "all 3 Ready in $beta" tenant-pods -- STUB_TENANTS="$work/tenants-bad"
run "tenant-pods: a pod not Ready says its container's state and restarts" fail \
  "stratum: waiting, CrashLoopBackOff: back-off 2m40s restarting failed container, 4 restarts, the last ended Error (exit 2)" \
  tenant-pods -- STUB_TENANTS="$work/tenants-bad"
run "tenant-pods: and its namespace's last warning event" fail "event BackOff: Back-off restarting failed container stratum" \
  tenant-pods -- STUB_TENANTS="$work/tenants-bad"
run "tenant-pods: and its last log lines" fail "log| stratum: no seed member answers" tenant-pods -- STUB_TENANTS="$work/tenants-bad"
run "tenant-pods: a tenant's namespace with no pod" fail "FAIL tenant-pods: none in $beta" tenant-pods -- STUB_TENANTS="$work/tenants-empty"
run "tenant-pods: Failed pods already replaced are not counted" pass \
  "all 3 Ready in $alpha: doppelganger-7d9f-x2, stratum-alpha-0, tenantecho-5c4b-q8" tenant-pods -- STUB_TENANTS="$work/tenants-stale"
run "tenant-pods: but named, with their reason" pass \
  "terminated, not counted: $alpha/doppelganger-db58d6f7b-vxnck (Failed, Evicted)" tenant-pods -- STUB_TENANTS="$work/tenants-stale"
run "tenant-pods: or no reason" pass \
  "terminated, not counted: $alpha/tenantecho-79d5646fcc-gxjh4 (Failed, no reason)" tenant-pods -- STUB_TENANTS="$work/tenants-stale"
run "tenant-pods: a namespace whose only pods are Failed has none" fail \
  "FAIL tenant-pods: none in $beta" tenant-pods -- STUB_TENANTS="$work/tenants-only-failed"
run "tenant-pods: and names them" fail \
  "terminated, not counted: $beta/doppelganger-684f859f64-p46bv (Failed, Evicted)" tenant-pods -- STUB_TENANTS="$work/tenants-only-failed"
run "tenant-pods: a namespace the deploy account may not read" fail \
  "FAIL tenant-pods: $beta: the deploy account may not read its pods" tenant-pods -- STUB_TENANTS="$work/tenants-forbidden"
run "tenant-pods: says the API server's refusal" fail 'cannot list resource "pods"' tenant-pods -- STUB_TENANTS="$work/tenants-forbidden"
run "tenant-pods: each tenant's workloads have their replicas Ready" pass \
  "every workload has its replicas Ready in $alpha: deployment/doppelganger 1/1, deployment/tenantecho 1/1, statefulset/stratum-alpha 1/1" tenant-pods
run "tenant-pods: restore's wants none" pass "tenant-pods: no workload in $restore wants a replica" tenant-pods
run "tenant-pods: a tenant's Stratum with no pod at all" fail "statefulset/stratum-alpha (0 of 1 Ready)" tenant-pods -- \
  STUB_TENANTS="$work/tenants-stratum-gone"
run "tenant-pods: a namespace with no pod says its workloads short" fail "statefulset/stratum-beta (0 of 1 Ready)" tenant-pods -- \
  STUB_TENANTS="$work/tenants-empty"
run "tenant-pods: workloads the deploy account may not read block readiness (deploymentproxy#65)" fail \
  "FAIL tenant-pods: $alpha: the deploy account may not read its Deployments and StatefulSets (tacplus-dev/deploymentproxy#65)" tenant-pods -- STUB_TENANTS="$work/tenants-pods-only"
run "tenant-pods: and the API server's refusal" fail 'cannot list resource "deployments"' tenant-pods -- STUB_TENANTS="$work/tenants-pods-only"
run "tenant-pods: a pod not Ready still fails where the workloads cannot be read" fail "not Ready in $alpha" tenant-pods -- STUB_TENANTS="$work/tenants-pods-only-notready"
run "pods: the platform namespace's workloads the deploy account may not read fail: its Role grants the read" fail \
  "FAIL pods: $platform: the deploy account may not read its Deployments and StatefulSets" pods -- STUB_WORKLOADS=forbidden
run "cert: verifies, not expiring" pass "subject=CN=seatrials.tacplus.dev" cert
run "cert: expiring" fail "expires within 14 days" cert -- STUB_EXPIRING=1
run "cert: does not verify" fail "does not serve a certificate that verifies" cert -- STUB_VERIFY=no
run "jwks: keys" pass "EC k1" jwks
echo '{"keys":[]}' > "$work/empty-jwks"; mkdir -p "$work/http2"; cp -a "$h/." "$work/http2/"; cp "$work/empty-jwks" "$work/http2/.well-known_jwks.json"
run "jwks: no key" fail "holds no usable key" jwks -- STUB_HTTP="$work/http2"
mkdir -p "$work/http3"; cp -a "$h/." "$work/http3/"
echo '{"issuer":"https://local.dev","jwks_uri":"https://seatrials.tacplus.dev/.well-known/jwks.json"}' > "$work/http3/.well-known_openid-configuration"
run "jwks: another issuer" fail "names issuer [https://local.dev]" jwks -- STUB_HTTP="$work/http3"
run "signin: every provider to its IdP" pass "Apple -> appleid.apple.com" signin
mkdir -p "$work/http4"; cp -a "$h/." "$work/http4/"
echo '{"providers":[{"name":"Google"},{"name":"Microsoft","providerIndex":1}]}' > "$work/http4/oauth_Auth_ListProviders"
run "signin: a provider not listed" fail "Apple is not listed" signin -- STUB_HTTP="$work/http4"
mkdir -p "$work/http6"; cp -a "$h/." "$work/http6/"
echo '{"providers":[{"name":"Google"},{"name":"Microsoft","providerIndex":1},{"name":"Apple","providerIndex":2}]}' > "$work/http6/oauth_Auth_ListProviders"
run "signin: missing enabled test provider fails" fail "Test Google is not listed" signin -- STUB_HTTP="$work/http6"
run "signin: the test IdP's providers to its realms" pass "Test Apple -> idp.test.tacplus.dev:8443" signin
run "opa: the test IdP's domain claimed by beta" pass "email_domain=beta.test -> /tenants/beta" opa "$work/configs-text"
mkdir -p "$work/http5"; cp -a "$h/." "$work/http5/"
echo '{"redirectUrl":"https://login.microsoftonline.com/common/oauth2/v2.0/authorize?client_id=other&state=s"}' > "$work/http5/oauth_Auth_Authorize-1"
run "signin: a provider with another client id" fail "Microsoft's Authorize does not send" signin -- STUB_HTTP="$work/http5"
run "opa: the policy as text" pass "email_domain=seabeam.net -> /tenants/alpha" opa "$work/configs-text"
run "opa: the test IdP's Google-like realm's domain claimed by alpha" pass "email_domain=alpha.test -> /tenants/alpha" opa "$work/configs-text"
run "opa: the policy as base64" pass "tid=ec3604c3-01c7-4537-aa2b-c39874000664 -> /tenants/beta" opa "$work/configs-b64"
run "opa: another claim value routes nowhere" pass "email_domain=other-seabeam.net -> no tenant" opa "$work/configs-text"
run "opa: a policy routing the wrong domain" fail "want /tenants/alpha" opa "$work/configs-wrong"
run "opa: no policy" fail "no tenants routing policy" opa "$work/configs-none"
run "all: one failure fails the whole" fail "FAIL pods" all "$work/configs-text" -- STUB_PODS="$work/pods-bad.json"
run "all: the tenant namespaces' pods too" fail "FAIL tenant-pods" all "$work/configs-text" -- STUB_TENANTS="$work/tenants-bad"

# ---- env (#28): a pod's env holds only the runtime allowlist's names; a service's config is never its environment.
envpod() { # NAME CONTAINER(JSON: its env, envFrom)
  pod "$platform" "$1" Running True | jq --argjson c "$2" '.spec = {containers: [{name: "app"} + $c]}'
}
secrets_path='{"name": "SECRETS_PATH", "value": "/run/pipeline/secrets"}'
{ envpod kernel0-a "{\"env\": [$secrets_path]}"; envpod tenantecho-1 '{}'; } | jq -s '{items: .}' > "$work/pods-env-ok.json"
{ envpod kernel0-a "{\"env\": [$secrets_path, {\"name\": \"KERNEL_CONFIG\", \"value\": \"SEKRIT\"}]}"; envpod tenantecho-1 '{}'; } |
  jq -s '{items: .}' > "$work/pods-env-extra.json"
{ envpod kernel0-a "{\"env\": [$secrets_path]}"; envpod oauth0-c '{"envFrom": [{"secretRef": {"name": "oauth-pipeline-secrets"}}]}'; } |
  jq -s '{items: .}' > "$work/pods-env-from.json"
run "env: the runtime allowlist is accepted" pass \
  "ok   env: every container's env is within the allowlist (SECRETS_PATH and scoped runtime memory) in $platform" env -- STUB_PODS="$work/pods-env-ok.json"
run "env: empty restore namespace checked" pass "env: no pods expected in $restore" env
run "env: missing tenant pods refused" fail "env: no pods found in $beta" env -- STUB_TENANTS="$work/tenants-empty"
cp -R "$work/tenants-ok" "$work/tenants-env"
jq '.items[0].spec.containers[0].env = [{name:"TENANT_CONFIG",value:"SEKRIT"}]' "$work/tenants-ok/$beta.json" > "$work/tenants-env/$beta.json"
run "env: tenant configuration is refused" fail "stratum-beta-0/app: TENANT_CONFIG" env -- STUB_TENANTS="$work/tenants-env"
run "env: unreadable beta namespace fails" fail "pods cannot be read in $beta" env -- STUB_TENANTS="$work/tenants-forbidden"
run "all: earlier readiness failure does not skip tenant env" fail "stratum-beta-0/app: TENANT_CONFIG" all -- STUB_PODS="$work/pods-bad.json" STUB_TENANTS="$work/tenants-env"
cp "$work/tenants-ok/$beta.json" "$work/tenants-env/$beta.json"
jq '.items[0].spec.containers[0].envFrom = [{configMapRef:{name:"config"}}]' "$work/tenants-ok/$beta.json" > "$work/tenants-env/$restore.json"
run "env: restore can be empty but its pods are checked" fail "stratum-beta-0/app: envFrom" env -- STUB_TENANTS="$work/tenants-env"
envpod oauth0-a '{"env":[{"name":"SECRETS_PATH","valueFrom":{"secretKeyRef":{"name":"example","key":"key"}}}]}' |
  jq -s '{items: .}' > "$work/pods-env-reference.json"
run "env: allowlisted names cannot source a secret" fail "oauth0-a/app: SECRETS_PATH (valueFrom)" env -- STUB_PODS="$work/pods-env-reference.json"
run "env: a namespace with no pods fails" fail "FAIL env: no pods found" env -- STUB_PODS="$work/pods-none.json"
: > "$work/pods-env-blank.json"
echo 'SEKRIT' > "$work/pods-env-invalid.json"
echo '{"items":{"value":"SEKRIT"}}' > "$work/pods-env-wrong-shape.json"
jq '.items[0].spec.containers[0].env = "SEKRIT"' "$work/pods-env-extra.json" > "$work/pods-env-invalid-container.json"
jq '.items[0].spec.containers[0].name = {"value":"SEKRIT"}' "$work/pods-env-extra.json" > "$work/pods-env-invalid-container-name.json"
jq '.items[0].spec.containers[0].env[1].name = {"value":"SEKRIT"}' "$work/pods-env-extra.json" > "$work/pods-env-invalid-env-name.json"
jq 'del(.items[0].spec.containers[0].env[1].name)' "$work/pods-env-extra.json" > "$work/pods-env-missing-env-name.json"
for fixture in blank invalid wrong-shape invalid-container invalid-container-name invalid-env-name missing-env-name; do
  status=0
  out=$(env PATH="$work/bin:$PATH" STUB_TENANTS="$work/tenants-ok" STUB_PODS="$work/pods-env-$fixture.json" "$here/checks.sh" env 2>&1) || status=$?
  if [ "$status" -eq 1 ] && [[ "$out" == "FAIL env: invalid pod list"$'\n'* && "$out" != *SEKRIT* ]]; then
    echo "ok   env: $fixture output fails with a generic diagnostic"
  else
    echo "FAIL env: expected only a generic diagnostic for $fixture output"
    failures=$((failures + 1))
  fi
done
run "env: an env var outside the allowlist is refused, named by pod and container" fail \
  "FAIL env: outside the allowlist (SECRETS_PATH and scoped runtime memory) in $platform:
       kernel0-a/app: KERNEL_CONFIG" env -- STUB_PODS="$work/pods-env-extra.json"
# The check fails here, as the case above requires: its exit is not this case's, and must not end the test.
out=$(env PATH="$work/bin:$PATH" STUB_PODS="$work/pods-env-extra.json" "$here/checks.sh" env 2>&1) || true
if [[ "$out" == *KERNEL_CONFIG* && "$out" != *SEKRIT* && "$out" != *": SECRETS_PATH"* ]]; then
  echo "ok   env: only the unexpected name is printed, never a value"
else echo "FAIL env: a value or an allowed name printed, or no name: out=[$out]"; failures=$((failures + 1)); fi
run "env: envFrom is refused: no allowlist bounds its keys" fail "oauth0-c/app: envFrom" env -- STUB_PODS="$work/pods-env-from.json"
# Runtime tuning belongs only on the matching workload containers.
{ envpod kernel-0 '{"name":"kernel","env":[{"name":"JDK_JAVA_OPTIONS","value":"-Xmx512m -Xms128m -XX:+UseContainerSupport"}]}'
  envpod eventbus0-a '{"name":"eventbus0","env":[{"name":"JDK_JAVA_OPTIONS","value":"-Xmx1024m -XX:+UseContainerSupport"}]}'
  envpod stratum-alpha-0 '{"name":"stratum-alpha","env":[{"name":"JDK_JAVA_OPTIONS","value":"-Xmx1024m -XX:+UseContainerSupport"}]}'
} | jq -s '{items:.}' > "$work/pods-memory.json"
run "env: allow the configured runtimes" pass \
  "ok   env: every container's env is within the allowlist (SECRETS_PATH and scoped runtime memory) in $platform" env -- STUB_PODS="$work/pods-memory.json"
jq '.items[0].spec.containers[0].env[0].value += " -Dtest=extra"' "$work/pods-memory.json" > "$work/pods-memory-extra.json"
run "all: includes runtime environment validation" fail "kernel-0/kernel: JDK_JAVA_OPTIONS" all -- STUB_PODS="$work/pods-memory-extra.json"
run "env: refuse extra JVM flags" fail "kernel-0/kernel: JDK_JAVA_OPTIONS" env -- STUB_PODS="$work/pods-memory-extra.json"
envpod redo-0 '{"name":"redo","env":[{"name":"GOMEMLIMIT","value":"400MiB"}]}' | jq -s '{items:.}' > "$work/pods-memory-go.json"
run "env: refuse the retired Go runtime setting" fail "redo-0/redo: GOMEMLIMIT" env -- STUB_PODS="$work/pods-memory-go.json"
envpod redo-0 '{"name":"redo","env":[{"name":"GOMEMLIMIT","valueFrom":{"secretKeyRef":{"name":"unexpected"}}}]}' |
  jq -s '{items:.}' > "$work/pods-memory-source.json"
run "env: refuse a memory limit from another source" fail \
  "FAIL env: outside the allowlist (SECRETS_PATH and scoped runtime memory) in $platform:
       redo-0/redo: GOMEMLIMIT (valueFrom)" env -- STUB_PODS="$work/pods-memory-source.json"
jq '.items[0].spec.initContainers = [{name:"redo",env:[{name:"GOMEMLIMIT"}]}]' "$work/pods-memory.json" > "$work/pods-memory-init.json"
run "env: an init container cannot use a runtime setting" fail \
  "kernel-0/redo: GOMEMLIMIT" env -- STUB_PODS="$work/pods-memory-init.json"
# blobstore does not ship in 3.0 (tacplus-dev/operator#105): no container of that name has a runtime setting.
envpod blobstore-0 '{"name":"blobstore0","env":[{"name":"GOMEMLIMIT","value":"400MiB"}]}' |
  jq -s '{items:.}' > "$work/pods-memory-blobstore.json"
run "env: blobstore has no runtime setting" fail \
  "blobstore-0/blobstore0: GOMEMLIMIT" env -- STUB_PODS="$work/pods-memory-blobstore.json"
# What the operator at 7c391b4 renders beside SECRETS_PATH (deploy/uniconfig-parity.sh): refused, each by name,
# even the two runtime settings, because this container consumes neither.
envpod kernel0-a "{\"env\": [$secrets_path, {\"name\": \"BOOTSTRAP_CONFIG\"}, {\"name\": \"GOMEMLIMIT\"},
  {\"name\": \"JDK_JAVA_OPTIONS\"}, {\"name\": \"KERNEL_K8S_TOKEN_AUDIENCE\"}]}" | jq -s '{items: .}' > "$work/pods-env-pin.json"
run "env: the four names the pinned operator renders are refused, each named" fail \
  "       kernel0-a/app: BOOTSTRAP_CONFIG
       kernel0-a/app: GOMEMLIMIT
       kernel0-a/app: JDK_JAVA_OPTIONS
       kernel0-a/app: KERNEL_K8S_TOKEN_AUDIENCE" env -- STUB_PODS="$work/pods-env-pin.json"
# An ephemeral (debug) container is a container of the pod like any: its env and envFrom are held to the same
# allowlist, the pod's own containers being within it.
ephemeral() { # CONTAINER(JSON: its env, envFrom): kernel0-a, its app within the allowlist, and that debug container
  envpod kernel0-a "{\"env\": [$secrets_path]}" | jq --argjson c "$1" '.spec.ephemeralContainers = [{name: "debug"} + $c]' |
    jq -s '{items: .}'
}
ephemeral "{\"env\": [$secrets_path]}" > "$work/pods-env-ephemeral-ok.json"
ephemeral "{\"env\": [$secrets_path, {\"name\": \"DEBUG_TOKEN\", \"value\": \"SEKRIT\"}]}" > "$work/pods-env-ephemeral-extra.json"
ephemeral '{"envFrom": [{"secretRef": {"name": "oauth-pipeline-secrets"}}]}' > "$work/pods-env-ephemeral-from.json"
run "env: an ephemeral container within the allowlist is accepted" pass \
  "ok   env: every container's env is within the allowlist (SECRETS_PATH and scoped runtime memory) in $platform" env -- STUB_PODS="$work/pods-env-ephemeral-ok.json"
run "env: an ephemeral container's env var outside the allowlist is refused, named by pod and container" fail \
  "FAIL env: outside the allowlist (SECRETS_PATH and scoped runtime memory) in $platform:
       kernel0-a/debug: DEBUG_TOKEN" env -- STUB_PODS="$work/pods-env-ephemeral-extra.json"
out=$(env PATH="$work/bin:$PATH" STUB_PODS="$work/pods-env-ephemeral-extra.json" "$here/checks.sh" env 2>&1) || true
if [[ "$out" == *DEBUG_TOKEN* && "$out" != *SEKRIT* && "$out" != *": SECRETS_PATH"* ]]; then
  echo "ok   env: an ephemeral container's unexpected name is printed, never a value"
else echo "FAIL env: an ephemeral container's value or an allowed name printed, or no name: out=[$out]"; failures=$((failures + 1)); fi
run "env: an ephemeral container's envFrom is refused" fail \
  "FAIL env: outside the allowlist (SECRETS_PATH and scoped runtime memory) in $platform:
       kernel0-a/debug: envFrom" env -- STUB_PODS="$work/pods-env-ephemeral-from.json"

if [ "$failures" -gt 0 ]; then
  echo "$failures failed"; exit 1
fi
echo "all passed"
