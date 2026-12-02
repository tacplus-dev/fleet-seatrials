#!/usr/bin/env bash
# Copyright (c) 2026 Jody Scott
# SPDX-License-Identifier: Apache-2.0
#
# Tests deploy/e2e-rpc.sh (#88), the functional suite's RPC items, against a
# stub seatrials that keeps the kernel's tenants in a directory and routes a
# ping by the tid it names, and a stub kubectl. Each item passes on a fleet
# that does what it proves, and fails, naming the call and what came back, on
# one that does not: a pair the kernel refuses (every tenant item then fails
# with that reason, the pairs made once), a ping another tenant serves, a ping
# to another tenant answered or failing for another reason, a pigeon that does
# not answer pong, a sub-tenant not listed or not deleted, and a kernel that
# loses its tenants or does not come back. A sub-tenant an earlier run left is
# deleted first. No private key or token reaches the output.
#
#   deploy/e2e-rpc_test.sh    # needs bash, jq and yq
set -uo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
failed=0
fail() { echo "FAIL $*"; failed=1; }
ok() { echo "ok   $*"; }
mkdir -p "$work/bin"

# The client, flags first as Go's flag package takes them. The kernel is
# $STUB_KERNEL: a tenant is a directory (its tid in .tid), sub-tenants below
# it. A credential is $SEATRIALS_HOME/NAME.cred.json. The tids are operator.yaml's.
# STUB_FAIL names a command that fails ("tenant cred"); STUB_CROSS=1 answers a
# ping to another tenant, from that tenant; STUB_MISROUTE=1 serves every ping
# from alpha; STUB_OTHER_ERROR=1 refuses a cross-tenant ping as Unavailable;
# STUB_PIGEON is the pigeon's result (pong); STUB_UNLISTED=1 lists nothing;
# STUB_UNDELETED=1 deletes nothing; $STUB_KERNEL/.down refuses every call;
# STUB_UNAVAILABLE=1 fails every ping and pingpigeon as the gateway does when it
# cannot reach the tenant's instance (#99).
cat > "$work/bin/seatrials" <<'EOF'
#!/usr/bin/env bash
echo "seatrials $*" >> "$STUB_CALLS"
err() { printf '{"error":"%s"}\n' "$*"; exit 1; }
[ "${STUB_FAIL:-}" != "$1 ${2:-}" ] || err "rpc error: code = InvalidArgument desc = cred_pair entitlements exceed the tenant's ceiling"
[ ! -f "$STUB_KERNEL/.down" ] || err "rpc error: code = Unavailable desc = no kernel"
home=${SEATRIALS_HOME:?}
tidof() { case $1 in alpha) echo 741kqltx ;; beta) echo ewqybj38 ;; esac; }
nameof() { case $1 in 741kqltx) echo alpha ;; ewqybj38) echo beta ;; esac; }
tenantof() { [ -f "$home/$1.token" ] || err "not logged in as $1"; jq -r .tenant "$home/$1.cred.json"; }
case "$1 ${2:-}" in
  "keygen --tenant")
    printf '{"key":{"d":"TENANT-PRIVATE-KEY"},"pair_id":"%s-%s","tenant":"%s"}\n' "$4" "$RANDOM" "$3" > "$home/$4.cred.json"
    printf '{"credential":"%s"}\n' "$4" ;;
  "login --as")
    [ -f "$home/$3.cred.json" ] || err "no credential $3"
    echo "TOKEN-OF-$3" > "$home/$3.token"; echo '{"token_received":true}' ;;
  "tenant cred")
    [ "$3" = --replace ] || err "tenant cred without --replace"
    [ -d "$STUB_KERNEL$4" ] || err "rpc error: code = NotFound desc = no tenant $4"
    printf '{"tenant":"%s"}\n' "$4" ;;
  "tenant create")
    [ "$3" = --no-ceiling ] || err "rpc error: code = InvalidArgument desc = constraints.entitlements_ceiling exceeds the parent tenant's ceiling"
    [ -f "$home/root.token" ] || err "not logged in as root"
    [ ! -d "$STUB_KERNEL$4" ] || err "rpc error: code = AlreadyExists desc = tenant already exists at $4"
    mkdir -p "$STUB_KERNEL$4"; echo "tid$RANDOM" > "$STUB_KERNEL$4/.tid"
    printf '{"name":"%s","tid":"%s"}\n' "${4##*/}" "$(cat "$STUB_KERNEL$4/.tid")" ;;
  "tenant delete")
    [ -d "$STUB_KERNEL$3" ] || err "rpc error: code = NotFound desc = no tenant at $3"
    [ -n "${STUB_UNDELETED:-}" ] || rm -rf "${STUB_KERNEL:?}$3"; echo '{}' ;;
  "tenant list")
    [ -z "${STUB_UNLISTED:-}" ] || { echo '{"tenants":[]}'; exit 0; }
    parent=${3%/}; [ -n "$parent" ] || parent=/tenants # "/" lists the top-level tenants
    for d in "$STUB_KERNEL$parent"/*/; do
      [ -d "$d" ] && printf '{"name":"%s","tid":"%s"}\n' "$(basename "$d")" "$(cat "$d/.tid" 2>/dev/null)"
    done | jq -s '{tenants: .}' ;;
  "ping --as"|"pingpigeon --as")
    caller=$(tenantof "$3") || exit 1; [ "$4" = --tenant ] || err "no --tenant"
    target=$(nameof "$5"); [ -n "$target" ] || err "rpc error: code = InvalidArgument desc = no tenant $5"
    [ -z "${STUB_UNAVAILABLE:-}" ] || err "rpc error: code = Unavailable desc = backend unavailable: transport error"
    if [ "/tenants/$target" != "$caller" ]; then
      [ -z "${STUB_OTHER_ERROR:-}" ] || err "rpc error: code = Unavailable desc = backend unavailable"
      [ -n "${STUB_CROSS:-}" ] || err "rpc error: code = PermissionDenied desc = not a member of $target"
    fi
    [ -z "${STUB_MISROUTE:-}" ] || target=alpha
    printf '{"served_by":"spiffe://tacplus.dev/tenants/%s/services/tenantecho","caller_namespace":"%s","result":"%s","pigeon_spiffe_id":"spiffe://tacplus.dev/tenants/%s/pigeons/echo"}\n' \
      "$target" "$caller" "${STUB_PIGEON:-pong}" "$target" ;;
  "trackrecord --as")
    tenantof "$3" >/dev/null || exit 1; echo '{"records":[]}' ;;
  *) err "unexpected seatrials $*" ;;
esac
EOF
# kubectl: kernel's StatefulSet and its pods. Deleting them takes the kernel
# down until a wait; STUB_KERNEL_LOSES=1 makes it come back with no
# sub-tenants; STUB_KERNEL_STAYS_DOWN=1 never brings it back. The log of a
# Deployment NAME, of the pods labelled app=NAME or of the pod NAME is
# $STUB_LOGS/NAMESPACE/NAME; STUB_LOGS_REFUSED=1 refuses every log. A
# namespace's pigeon pods (coop.tacplus.dev/run) are $STUB_LOGS/NAMESPACE/.pigeons.json,
# none without it; STUB_PODS_REFUSED=1 refuses the list. As the deploy account in
# a tenant's namespace (cluster#70: pods, pods/log, events), a Deployment is refused.
cat > "$work/bin/kubectl" <<'EOF'
#!/usr/bin/env bash
echo "kubectl $*" >> "$STUB_CALLS"
if [ "$1 $2" = "get pods" ]; then
  [ "$3" = -n ] && [ "$5 $6 $7 $8" = "-l coop.tacplus.dev/run -o json" ] || { echo "unexpected kubectl $*" >&2; exit 1; }
  [ -z "${STUB_PODS_REFUSED:-}" ] || { echo "Error from server (Forbidden): pods is forbidden in $4" >&2; exit 1; }
  cat "$STUB_LOGS/$4/.pigeons.json" 2>/dev/null || echo '{"items":[]}'; exit 0
fi
if [ "$1" = logs ]; then
  [ "$2" = -n ] && [[ "${@: -1}" == --tail=* ]] || { echo "unexpected kubectl $*" >&2; exit 1; }
  [ -z "${STUB_LOGS_REFUSED:-}" ] || { echo "Error from server (Forbidden): pods/log is forbidden in $3" >&2; exit 1; }
  if [ "$5" = --tail=12 ] && [[ "$4" == pigeon-* ]]; then
    f=$STUB_LOGS/$3/$4
    [ -f "$f" ] || { echo "Error from server (NotFound): pods \"$4\" not found" >&2; exit 1; }
  elif [ "$4" = -l ] && [[ "$5" == app=* ]]; then
    f=$STUB_LOGS/$3/${5#app=}
    [ -f "$f" ] || { echo "No resources found in $3 namespace." >&2; exit 0; }
  elif [[ "$4" == deployment/* ]] && [[ "$3" != tac-seatrials-* ]]; then
    f=$STUB_LOGS/$3/${4#deployment/}
    [ -f "$f" ] || { echo "Error from server (NotFound): deployments.apps \"${4#deployment/}\" not found" >&2; exit 1; }
  elif [[ "$4" == deployment/* ]]; then
    echo "Error from server (Forbidden): deployments.apps \"${4#deployment/}\" is forbidden: User \"seatrials-deploy\" cannot get resource \"deployments\" in API group \"apps\" in the namespace \"$3\"" >&2; exit 1
  else echo "unexpected kubectl $*" >&2; exit 1; fi
  cat "$f"; exit 0
fi
case "$1 $2" in
  "get statefulset") echo '{"spec":{"selector":{"matchLabels":{"app":"kernel"}}}}' ;;
  "delete pod") touch "$STUB_KERNEL/.down" ;;
  "wait pod")
    [ -z "${STUB_KERNEL_STAYS_DOWN:-}" ] || exit 1
    [ -z "${STUB_KERNEL_LOSES:-}" ] || rm -rf "$STUB_KERNEL"/tenants/*/*/
    rm -f "$STUB_KERNEL/.down" ;;
  "auth whoami") echo seatrials-deploy ;;
  *) echo "unexpected kubectl $*" >&2; exit 1 ;;
esac
EOF
printf '#!/bin/sh\n' > "$work/bin/sleep"
chmod +x "$work/bin/seatrials" "$work/bin/kubectl" "$work/bin/sleep"

# The checkout: the script, namespaces.sh, and an operator.yaml of two tenants.
src=$work/src
mkdir -p "$src/deploy/bootstrap"
cp "$here/deploy/e2e-rpc.sh" "$here/deploy/namespaces.sh" "$src/deploy/"
cat > "$src/deploy/bootstrap/operator.yaml" <<'EOF'
deployment: seatrials
tenants:
    - alpha
    - beta
tenant_ids:
    alpha: 741kqltx
    beta: ewqybj38
EOF
# fresh: a kernel with alpha and beta, and a job's SEATRIALS_HOME with the root credential.
fresh() {
  rm -rf "$work/kernel" "$work/home"
  mkdir -p "$work/kernel/tenants/alpha" "$work/kernel/tenants/beta" "$work/home"
  echo 741kqltx > "$work/kernel/tenants/alpha/.tid"; echo ewqybj38 > "$work/kernel/tenants/beta/.tid"
  echo '{"key":{"d":"THE-ROOT-PRIVATE-KEY"},"pair_id":"root-1","tenant":"/"}' > "$work/home/root.cred.json"
}
# run ITEM [VAR=VALUE...]: the item, its output in $work/out, its status returned.
run() {
  local item=$1; shift
  : > "$work/calls"
  env PATH="$work/bin:$PATH" SEATRIALS_HOME="$work/home" STUB_KERNEL="$work/kernel" STUB_CALLS="$work/calls" E2E_ID=7 \
    STUB_LOGS="$work/logs" \
    E2E_RESTART_WAIT=30 "$@" "$src/deploy/e2e-rpc.sh" "$item" > "$work/out" 2>&1
}
# passes NAME ITEM EXPECT... [-- VAR=VALUE...]: the item passes, every EXPECT in its output.
# fails NAME ITEM EXPECT... [-- VAR=VALUE...]: the item fails, every EXPECT in its output.
check() {
  local want=$1 name=$2 item=$3 e status; shift 3
  local expects=() vars=()
  while [ $# -gt 0 ] && [ "$1" != -- ]; do expects+=("$1"); shift; done
  [ $# -eq 0 ] || { shift; vars=("$@"); }
  run "$item" "${vars[@]}"; status=$?
  { [ "$want" = pass ] && [ "$status" = 0 ]; } || { [ "$want" = fail ] && [ "$status" = 1 ]; } ||
    { fail "$name: status $status, want $want: $(cat "$work/out")"; return; }
  for e in "${expects[@]}"; do
    grep -qF -- "$e" "$work/out" || { fail "$name: no [$e] in: $(cat "$work/out")"; return; }
  done
  ! grep -q 'PRIVATE-KEY\|TOKEN-OF' "$work/out" || { fail "$name: a key or token in the output"; return; }
  ok "$name"
}
passes() { check pass "$@"; }
fails() { check fail "$@"; }

fresh
passes "tenants-create: root makes a sub-tenant of the first tenant, lists it, deletes it" tenants-create \
  "/tenants/alpha/e2e-7: made and listed" "/tenants/alpha/e2e-7: deleted, and no longer listed"
[ ! -d "$work/kernel/tenants/alpha/e2e-7" ] && ok "tenants-create leaves no sub-tenant" || fail "tenants-create left /tenants/alpha/e2e-7"
grep -q '^seatrials tenant create --no-ceiling /tenants/alpha/e2e-7$' "$work/calls" &&
  ok "tenants-create asks for no ceiling (the registry's tenants have none, kernel#81)" || fail "tenants-create: $(cat "$work/calls")"
mkdir -p "$work/kernel/tenants/alpha/e2e-7"; echo old > "$work/kernel/tenants/alpha/e2e-7/.tid"
passes "tenants-create: a sub-tenant an earlier run left is deleted first" tenants-create \
  "/tenants/alpha/e2e-7: left by an earlier run, deleted" "/tenants/alpha/e2e-7: made and listed"
fails "tenants-create: a sub-tenant made but not listed fails, saying so" tenants-create \
  "/tenants/alpha/e2e-7: made (tid tid" "but tenant list /tenants/alpha does not name it" -- STUB_UNLISTED=1
fresh
fails "tenants-create: a sub-tenant still listed after its delete fails, saying so" tenants-create \
  "/tenants/alpha/e2e-7: deleted, but tenant list /tenants/alpha still names it" -- STUB_UNDELETED=1

fresh
passes "routing: each tenant's ping, routed by its tid, is served by its own instance, as its own caller" routing \
  "the pairs e2e-alpha e2e-beta are installed and signed in" \
  "ping as e2e-alpha to alpha: served by spiffe://tacplus.dev/tenants/alpha/services/tenantecho, caller /tenants/alpha" \
  "ping as e2e-beta to beta: served by spiffe://tacplus.dev/tenants/beta/services/tenantecho, caller /tenants/beta"
grep -q '^seatrials ping --as e2e-beta --tenant ewqybj38 ' "$work/calls" && ok "routing names beta's tid as the route field" ||
  fail "routing: $(cat "$work/calls")"
run routing
[ "$(grep -c '^seatrials keygen' "$work/calls")" = 0 ] && ok "the pairs are made once a job" || fail "pairs made again: $(cat "$work/calls")"
fresh
fails "routing: a ping another tenant serves fails, naming who served it" routing \
  "ping as e2e-beta to beta's tid: served by spiffe://tacplus.dev/tenants/alpha/services/tenantecho, not beta's instance" -- STUB_MISROUTE=1

fresh
fails "a pair the kernel refuses fails the item, with the kernel's reason" routing \
  "seatrials tenant cred --replace /tenants/alpha e2e-alpha failed: rpc error: code = InvalidArgument desc = cred_pair entitlements exceed the tenant's ceiling" \
  -- STUB_FAIL="tenant cred"
fails "and every tenant item after it, with the same reason, the pairs tried once" s2s \
  "seatrials tenant cred --replace /tenants/alpha e2e-alpha failed: rpc error: code = InvalidArgument" -- STUB_FAIL="tenant cred"
[ ! -s "$work/calls" ] && ok "the refused pairs are not tried again in the same job" || fail "pairs tried again: $(cat "$work/calls")"
[ "$(head -n1 "$work/out")" = "e2e-rpc: seatrials tenant cred --replace /tenants/alpha e2e-alpha failed: rpc error: code = InvalidArgument desc = cred_pair entitlements exceed the tenant's ceiling" ] &&
  ok "the reason is the first line (what e2e.sh reports of a ready check)" || fail "first line: $(head -n1 "$work/out")"

fresh
passes "cross-tenant: each tenant's ping addressed to another tenant is refused" cross-tenant \
  "ping as e2e-alpha addressed to beta: refused (code = PermissionDenied)" \
  "ping as e2e-beta addressed to alpha: refused (code = PermissionDenied)"
fails "cross-tenant: an answered cross-tenant ping fails, naming who served it" cross-tenant \
  "ping as e2e-alpha addressed to beta: answered, served by spiffe://tacplus.dev/tenants/beta/services/tenantecho, not refused" -- STUB_CROSS=1
fails "cross-tenant: a ping failing for another reason is no refusal" cross-tenant \
  "ping as e2e-alpha addressed to beta: failed, but not refused (PermissionDenied or Unauthenticated): rpc error: code = Unavailable" -- STUB_OTHER_ERROR=1

fresh
passes "through-gateway: kernel, tenantecho and doppelganger each answer through the gateway" through-gateway \
  "kernel.TenantAdmin/ListTenants as root: 2 top-level tenants" \
  "tenantecho.TenantEcho/Ping as e2e-alpha: served by spiffe://tacplus.dev/tenants/alpha/services/tenantecho" \
  "doppelganger.Doppelganger/GetPanelTrackRecord as e2e-alpha: answered"

fresh
passes "s2s: each tenant's PingPigeon answers pong from its own instance" s2s \
  "pingpigeon as e2e-alpha: pigeon spiffe://tacplus.dev/tenants/alpha/pigeons/echo answered pong" \
  "pingpigeon as e2e-beta: pigeon spiffe://tacplus.dev/tenants/beta/pigeons/echo answered pong"
fails "s2s: a pigeon that does not answer pong fails, saying what it answered" s2s \
  'pingpigeon as e2e-alpha: the pigeon answered "ping", not "pong"' -- STUB_PIGEON=ping

fresh
passes "kernel-restart: a sub-tenant made before kernel's pods are deleted is listed after, with its tid" kernel-restart \
  "/tenants/alpha/e2e-restart-7: made and listed" "kernel's pods (app=kernel) in tac-seatrials deleted" \
  "kernel is back: its pods Ready and root signs in" "/tenants/alpha/e2e-restart-7: listed after the restart, with its tid" \
  "/tenants/alpha/e2e-restart-7: deleted, and no longer listed"
grep -q '^kubectl delete pod -n tac-seatrials -l app=kernel ' "$work/calls" && ok "kernel-restart deletes kernel's pods in the platform namespace" ||
  fail "kernel-restart: $(cat "$work/calls")"
fresh
fails "kernel-restart: a kernel that loses the sub-tenant fails, saying so" kernel-restart \
  "/tenants/alpha/e2e-restart-7, made before the restart, is not listed after it" -- STUB_KERNEL_LOSES=1
fresh
fails "kernel-restart: a kernel that does not come back fails, saying so" kernel-restart \
  "kernel is not back after 30s: no Ready pod (app=kernel), or login refused" -- STUB_KERNEL_STAYS_DOWN=1

# A call the gateway answers Unavailable (#99): the failure shows the gateway's
# own lines on the route key it dialled (<svc>-<tid>) and the instance's log.
# Two gateway logs: one whose health index never names the key (the instance
# not indexed by its tid), one that has it and fails to connect.
mkdir -p "$work/logs/tac-seatrials" "$work/logs/tac-seatrials-741kqltx" "$work/logs/tac-seatrials-ewqybj38"
cat > "$work/unindexed.log" <<'EOF'
2026-11-29T23:50:01Z  INFO gateway::health: health update service=kernel instances=1 endpoints=["kernel-0.kernel.tac-seatrials.svc.cluster.local:8443"]
2026-11-29T23:50:01Z  INFO gateway::health: health update service=tenantecho instances=2 endpoints=["tenantecho-alpha0.tac-seatrials-741kqltx.svc.cluster.local:8443", "tenantecho-beta0.tac-seatrials-ewqybj38.svc.cluster.local:8443"]
2026-11-29T23:51:00Z  WARN gateway::resolver: no healthy endpoints, creating placeholder channel service=tenantecho-741kqltx
2026-11-29T23:51:00Z ERROR gateway::proxy_grpc: gRPC proxy error error=transport error service=tenantecho path=/tenantecho.TenantEcho/Ping
2026-11-29T23:51:02Z ERROR gateway::proxy_grpc: gRPC proxy error error=transport error service=kernel path=/kernel.TenantAdmin/ListTenants
EOF
cat > "$work/unreachable.log" <<'EOF'
{"level":"INFO","message":"health update","service":"tenantecho-741kqltx","instances":1,"endpoints":"[\"tenantecho-alpha0.tac-seatrials-741kqltx.svc.cluster.local:8443\"]"}
{"level":"INFO","message":"health update","service":"tenantecho-ewqybj38","instances":1,"endpoints":"[\"tenantecho-beta0.tac-seatrials-ewqybj38.svc.cluster.local:8443\"]"}
{"level":"WARN","message":"eager connect failed after TCP probe","service":"tenantecho-741kqltx","endpoint":"tenantecho-alpha0.tac-seatrials-741kqltx.svc.cluster.local:8443","error":"invalid peer certificate"}
{"level":"ERROR","message":"gRPC proxy error","error":"transport error","service":"tenantecho","path":"/tenantecho.TenantEcho/Ping"}
EOF
cat > "$work/byname.log" <<'EOF'
{"level":"INFO","message":"health update","service":"tenantecho-741kqltx","instances":1,"endpoints":"[\"tenantecho-alpha0.tac-seatrials-741kqltx.svc.cluster.local:8443\"]"}
{"level":"WARN","message":"no healthy endpoints, creating placeholder channel","service":"tenantecho-alpha"}
{"level":"WARN","message":"no healthy endpoints, creating placeholder channel","service":"tenantecho-beta"}
{"level":"ERROR","message":"gRPC proxy error","error":"transport error","service":"tenantecho","path":"/tenantecho.TenantEcho/Ping"}
EOF
cat > "$work/closed.log" <<'EOF'
2026-11-29T23:50:01Z  INFO gateway::health: health update service=tenantecho-741kqltx instances=1 endpoints=["tenantecho-alpha0.tac-seatrials-741kqltx.svc.cluster.local:8443"]
2026-11-29T23:51:00Z  WARN gateway::resolver: dial_ready_any: no live endpoint found service=tenantecho-741kqltx endpoints=1
2026-11-29T23:51:00Z  WARN gateway::resolver: eager connect failed, falling back to lazy service=tenantecho-741kqltx endpoint=https://tenantecho-alpha0.tac-seatrials-741kqltx.svc.cluster.local:8443 error=transport error
2026-11-29T23:51:00Z ERROR gateway::proxy_grpc: gRPC proxy error error=transport error service=tenantecho path=/tenantecho.TenantEcho/Ping
EOF
echo '{"level":"info","msg":"tenantecho serving on :8443"}' > "$work/logs/tac-seatrials-741kqltx/tenantecho-alpha0"
echo '{"level":"info","msg":"tenantecho beta serving on :8443"}' > "$work/logs/tac-seatrials-ewqybj38/tenantecho-beta0"

fresh; cp "$work/unindexed.log" "$work/logs/tac-seatrials/gateway0"
fails "routing: an Unavailable ping shows the gateway's health index has no instance under the route key" routing \
  "seatrials ping --as e2e-alpha --tenant 741kqltx e2e routing alpha failed: rpc error: code = Unavailable desc = backend unavailable: transport error" \
  "the gateway's route to alpha's tenantecho (tenantecho-741kqltx):" \
  "gateway0: no health update names tenantecho-741kqltx; tenantecho's keys it has: tenantecho" \
  "gateway0: 2026-11-29T23:51:00Z  WARN gateway::resolver: no healthy endpoints, creating placeholder channel service=tenantecho-741kqltx" \
  "gateway0: 2026-11-29T23:51:00Z ERROR gateway::proxy_grpc: gRPC proxy error error=transport error service=tenantecho path=/tenantecho.TenantEcho/Ping" \
  "tenantecho-alpha0 (tac-seatrials-741kqltx): {\"level\":\"info\",\"msg\":\"tenantecho serving on :8443\"}" \
  -- STUB_UNAVAILABLE=1
[ "$(grep -B1 -F "the gateway's route to" "$work/out" | head -n1)" = "e2e-rpc: seatrials ping --as e2e-alpha --tenant 741kqltx e2e routing alpha failed: rpc error: code = Unavailable desc = backend unavailable: transport error" ] &&
  ok "the Unavailable call's failure comes first, its evidence after" || fail "the order: $(cat "$work/out")"
! grep -q 'ListTenants' "$work/out" && ok "another service's proxy errors are left out" || fail "another service's line: $(cat "$work/out")"

fresh; cp "$work/unreachable.log" "$work/logs/tac-seatrials/gateway0"
fails "through-gateway: an Unavailable ping shows the indexed endpoint and the gateway's failed connect" through-gateway \
  'gateway0: {"level":"INFO","message":"health update","service":"tenantecho-741kqltx"' \
  'gateway0: {"level":"WARN","message":"eager connect failed after TCP probe","service":"tenantecho-741kqltx"' \
  'gateway0: {"level":"ERROR","message":"gRPC proxy error","error":"transport error","service":"tenantecho"' \
  -- STUB_UNAVAILABLE=1
! grep -q 'tenantecho-ewqybj38' "$work/out" && ok "another tenant's route is left out" || fail "beta's route: $(cat "$work/out")"
grep -q '^kubectl logs -n tac-seatrials-741kqltx -l app=tenantecho-alpha0 --tail=' "$work/calls" &&
  ok "the instance's log is read by its pods' label (the deploy account may not get a tenant's Deployment)" ||
  fail "the instance's log read: $(cat "$work/calls")"
grep -qF "gateway0: the TCP connect to tenantecho-alpha0.tac-seatrials-741kqltx.svc.cluster.local:8443 succeeded and the TLS or HTTP/2 connect after it failed" "$work/out" &&
  ok "a failed connect after the TCP probe is read as TLS or HTTP/2, not the name or the port" || fail "the TLS reading: $(cat "$work/out")"
fresh; cp "$work/closed.log" "$work/logs/tac-seatrials/gateway0"
fails "routing: an Unavailable ping whose endpoint no TCP connect reaches says so" routing \
  "gateway0: no TCP connect from the gateway reached tenantecho-741kqltx's endpoints: the name does not resolve there, or nothing answers on its port" \
  -- STUB_UNAVAILABLE=1
fresh; cp "$work/byname.log" "$work/logs/tac-seatrials/gateway0"
fails "routing: a call the gateway keyed by another key than the instance's says which it dialled" routing \
  'gateway0: {"level":"INFO","message":"health update","service":"tenantecho-741kqltx"' \
  'gateway0: {"level":"WARN","message":"no healthy endpoints, creating placeholder channel","service":"tenantecho-alpha"}' \
  "gateway0: it dialled tenantecho's placeholder as tenantecho-alpha tenantecho-beta, not tenantecho-741kqltx: the call's route key is not the instance's tid" \
  -- STUB_UNAVAILABLE=1
! grep -q 'no TCP connect\|the TCP connect' "$work/out" && ok "a placeholder dial is not read as a failed connect" || fail "the reading: $(cat "$work/out")"
fresh; mv "$work/logs/tac-seatrials-741kqltx/tenantecho-alpha0" "$work/alpha0.log"
fails "an instance with no pod labelled app=<name> is said" routing \
  "tenantecho-alpha0 (tac-seatrials-741kqltx): no pod labelled app=tenantecho-alpha0" -- STUB_UNAVAILABLE=1
mv "$work/alpha0.log" "$work/logs/tac-seatrials-741kqltx/tenantecho-alpha0"
cp "$work/unreachable.log" "$work/logs/tac-seatrials/gateway0"
fails "s2s: an Unavailable pingpigeon shows the gateway's route to the tenant's tenantecho" s2s \
  "seatrials pingpigeon --as e2e-alpha --tenant 741kqltx e2e s2s alpha failed: rpc error: code = Unavailable" \
  "the gateway's route to alpha's tenantecho (tenantecho-741kqltx):" -- STUB_UNAVAILABLE=1
# The hop behind tenantecho (deploy AF: the gateway reached the instance, the
# PingPigeon died 30 s later): the instance's pigeon lines, coop0's, and the
# tenant's pigeon pods, the newest one's log.
cp "$work/logs/tac-seatrials-741kqltx/tenantecho-alpha0" "$work/alpha0.log"
cat >> "$work/logs/tac-seatrials-741kqltx/tenantecho-alpha0" <<'EOF'
{"level":"info","msg":"Resolved service endpoint via health entries","service":"eventbus","endpoint":"eventbus0.tac-seatrials.svc.cluster.local:8443"}
{"level":"warn","msg":"coop.stream subscription error","error":"rpc error: code = Unavailable"}
{"level":"info","msg":"request served"}
EOF
cat > "$work/logs/tac-seatrials/coop0" <<'EOF'
{"level":"info","msg":"coop serving on :8443"}
{"level":"info","msg":"run ended","run":"01kbx","tenant":"/tenants/alpha","reason":"DISCARD_REASON_DONE"}
{"level":"info","msg":"run ended","run":"01kby","tenant":"/tenants/beta","reason":"DISCARD_REASON_DONE"}
EOF
cat > "$work/logs/tac-seatrials-741kqltx/.pigeons.json" <<'EOF'
{"items":[
 {"metadata":{"name":"pigeon-01kbw-abcde","creationTimestamp":"2026-12-02T19:40:00Z"},"status":{"phase":"Succeeded"}},
 {"metadata":{"name":"pigeon-01kbx-fghij","creationTimestamp":"2026-12-02T19:50:00Z"},
  "status":{"phase":"Pending","containerStatuses":[{"state":{"waiting":{"reason":"ImagePullBackOff","message":"Back-off pulling image"}}}]}}]}
EOF
echo '{"level":"error","msg":"bootstrap: kernel unreachable"}' > "$work/logs/tac-seatrials-741kqltx/pigeon-01kbx-fghij"
fails "s2s: an Unavailable pingpigeon shows the hop behind tenantecho: its pigeon lines, coop's, the tenant's pigeon pods" s2s \
  "e2e-rpc: behind alpha's tenantecho, the hop its PingPigeon waits on (coop, the pigeon, eventbus):" \
  'tenantecho-alpha0 (tac-seatrials-741kqltx): {"level":"warn","msg":"coop.stream subscription error","error":"rpc error: code = Unavailable"}' \
  'tenantecho-alpha0 (tac-seatrials-741kqltx): {"level":"info","msg":"Resolved service endpoint via health entries","service":"eventbus"' \
  'coop0 (tac-seatrials): {"level":"info","msg":"run ended","run":"01kbx","tenant":"/tenants/alpha"' \
  "pigeon pod pigeon-01kbw-abcde (tac-seatrials-741kqltx): Succeeded, made 2026-12-02T19:40:00Z" \
  "pigeon pod pigeon-01kbx-fghij (tac-seatrials-741kqltx): Pending ImagePullBackOff: Back-off pulling image, made 2026-12-02T19:50:00Z" \
  'pigeon-01kbx-fghij (tac-seatrials-741kqltx): {"level":"error","msg":"bootstrap: kernel unreachable"}' \
  -- STUB_UNAVAILABLE=1
[ "$(grep -c 'request served' "$work/out")" = 1 ] && ok "the instance's pigeon lines leave its other lines to its last lines" ||
  fail "unrelated instance lines: $(cat "$work/out")"
! grep -q '/tenants/beta' "$work/out" && ok "another tenant's runs are left out" || fail "beta's runs: $(cat "$work/out")"
rm "$work/logs/tac-seatrials-741kqltx/.pigeons.json"
fails "s2s: no pigeon pod in the tenant's namespace is said" s2s \
  "no pigeon pod (coop.tacplus.dev/run) in tac-seatrials-741kqltx: the coop started none, or its Jobs are gone" -- STUB_UNAVAILABLE=1
fails "s2s: a pod list the deploy account may not read is said, and the failure stands" s2s \
  "pigeon pods (tac-seatrials-741kqltx): not listed: Error from server (Forbidden)" -- STUB_UNAVAILABLE=1 STUB_PODS_REFUSED=1
fails "routing: an Unavailable ping reads no pigeon" routing "code = Unavailable" -- STUB_UNAVAILABLE=1
! grep -q 'coop.tacplus.dev/run\|app=coop0' "$work/calls" && ok "no pigeon evidence for a ping" || fail "pigeon reads: $(cat "$work/calls")"
mv "$work/alpha0.log" "$work/logs/tac-seatrials-741kqltx/tenantecho-alpha0"; rm "$work/logs/tac-seatrials/coop0"
fresh
fails "cross-tenant: an Unavailable ping to another tenant shows the gateway's route to that tenant's instance" cross-tenant \
  "ping as e2e-alpha addressed to beta: failed, but not refused (PermissionDenied or Unauthenticated): rpc error: code = Unavailable" \
  "the gateway's route to beta's tenantecho (tenantecho-ewqybj38):" \
  'gateway0: {"level":"INFO","message":"health update","service":"tenantecho-ewqybj38"' \
  'tenantecho-beta0 (tac-seatrials-ewqybj38): {"level":"info","msg":"tenantecho beta serving on :8443"}' \
  -- STUB_OTHER_ERROR=1
fresh
fails "a log the deploy account may not read is said, and the failure stands" routing \
  "code = Unavailable" "gateway0 (tac-seatrials): its log not read: Error from server (Forbidden)" \
  "tenantecho-alpha0 (tac-seatrials-741kqltx): its log not read: Error from server (Forbidden)" \
  -- STUB_UNAVAILABLE=1 STUB_LOGS_REFUSED=1
fresh
fails "a failure that is not Unavailable reads no log" routing "not beta's instance" -- STUB_MISROUTE=1
! grep -q '^kubectl logs' "$work/calls" && ok "no log read for a misrouted ping" || fail "logs read: $(cat "$work/calls")"

rm -rf "$work/home"; mkdir -p "$work/home"
fails "no root credential: refused, naming ci_crypto root" routing "no root credential in \$SEATRIALS_HOME/root.cred.json: the test job's ci_crypto root places it"
[ ! -s "$work/calls" ] && ok "no root credential: the client is not run" || fail "no root credential: $(cat "$work/calls")"
run nothing; [ $? = 2 ] && ok "an unknown item is a usage error" || fail "an unknown item: $(cat "$work/out")"

[ "$failed" = 0 ] && echo "all passed" || { echo "e2e-rpc tests failed"; exit 1; }
