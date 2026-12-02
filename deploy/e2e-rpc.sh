#!/usr/bin/env bash
# Copyright (c) 2026 Jody Scott
# SPDX-License-Identifier: Apache-2.0
#
# The functional suite's RPC items (deploy/e2e.yaml, #88): each a call to the
# deployed fleet through its own client (bin/seatrials), as the fleet's root
# credential (ci_crypto root places it in SEATRIALS_HOME, as for client-steps)
# or as a pair of the suite's own in each of operator.yaml's tenants (e2e-T,
# installed in place of the suite's earlier e2e-T pair, so any number of runs
# leaves one, and client-steps' ci-T pairs are kept). A failure names the call,
# what was expected and what came back: the client's error (its gRPC code and
# message) or the answer's served_by. A call the gateway answers Unavailable,
# on its way to a tenant's instance, also shows the gateway's own lines on that
# route and the instance's log (evidence, #99).
#
#   deploy/e2e-rpc.sh pairs              the e2e-T pairs installed and signed in (the tenant items' ready check)
#   deploy/e2e-rpc.sh tenants-create     root makes a sub-tenant of the first tenant, lists it, deletes it
#   deploy/e2e-rpc.sh routing            each tenant's ping, routed by its tid, is served by its own instance
#   deploy/e2e-rpc.sh cross-tenant       each tenant's ping addressed to another tenant is refused
#   deploy/e2e-rpc.sh through-gateway    one call of each client-facing service answers through the gateway
#   deploy/e2e-rpc.sh s2s                each tenant's PingPigeon (tenantecho to coop, S2S) answers
#   deploy/e2e-rpc.sh kernel-restart     a sub-tenant made before kernel's pods are deleted is listed after
#
# Needs seatrials on PATH (ci/lib.sh puts bin/ there), jq, yq and, for
# kernel-restart and the evidence, kubectl's context. It prints no private key or token, and
# the client prints none either. E2E_ID names the tenants it makes
# (CI_PIPELINE_ID, else the time), E2E_RESTART_WAIT bounds kernel's way back (300s).
set -uo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
op=$here/deploy/bootstrap/operator.yaml
die() { echo "e2e-rpc: $*" >&2; exit 1; }
say() { echo "e2e-rpc: $*"; }
items="pairs|tenants-create|routing|cross-tenant|through-gateway|s2s|kernel-restart"
[[ "${1:-}" =~ ^($items)$ ]] || { echo "usage: $0 $items" >&2; exit 2; }

home=${SEATRIALS_HOME:-}
[ -n "$home" ] && [ -s "$home/root.cred.json" ] ||
  die "no root credential in \$SEATRIALS_HOME/root.cred.json: the test job's ci_crypto root places it (the secret fleet-root-cred-seatrials)"
id=${E2E_ID:-${CI_PIPELINE_ID:-$(date +%s)}}
mapfile -t tenants < <(yq '.tenants[]' "$op")
[ "${#tenants[@]}" -gt 0 ] || die "$op names no tenants"
tid() { yq ".tenant_ids.\"$1\" // \"\"" "$op"; }

# call ARG...: seatrials ARG..., its JSON answer in $out, its status returned.
call() { out=$(seatrials "$@" 2>&1); }
# why: the client's error in $out, else its start.
why() { jq -r '.error // empty' <<<"$out" 2>/dev/null | grep . || head -c 300 <<<"$out"; }
# step ARG...: call, and a failure ends the item, naming the call and the client's error.
step() { call "$@" || die "seatrials $* failed: $(why)"; }
# evidence SVC T: why the gateway could not reach tenant T's SVC instance, for a
# call it answered Unavailable ("backend unavailable: transport error", #99).
# The gateway's health index files a tenant's instance under the route key
# SVC-<tid>, from its SPIFFE id; a call keyed otherwise finds no instance and
# dials a placeholder (gateway 0.2 keys it by the caller's tenant's name, its
# token's namespace, #99), and a failed connect gives the same text. So: of
# each gateway's log, its last health update naming the key (or that none
# does, and SVC's keys it has), its last lines on the key, its last "gRPC proxy
# error" for SVC, its last placeholder dial under any other SVC- key, and what
# its dial lines say failed: no TCP connect (the
# name or the port) or the TLS or HTTP/2 connect after one, which the gateway
# logs only as "transport error"; then the instance's own last lines, read by
# its pods' label (app=<name>, the operator's): the deploy account may read
# pods and pods/log in a tenant's namespace but not its Deployments (cluster#70).
# A read it is refused is said, never fatal.
evidence() {
  local svc=$1 t=$2 key platform ns name log updates others k ep i n
  key=$svc-$(tid "$t")
  platform=$("$here/deploy/namespaces.sh" platform) || return 0
  ns=tac-$(yq '.deployment' "$op")-$(tid "$t")
  n=$(yq '.topology.gateway_nodes // 1' "$op")
  echo "e2e-rpc: the gateway's route to $t's $svc ($key):"
  for ((i = 0; i < n; i++)); do
    if ! log=$(kubectl logs -n "$platform" "deployment/gateway$i" --tail=5000 2>&1); then
      echo "  gateway$i ($platform): its log not read: $(head -n1 <<<"$log" | cut -c1-300)"; continue
    fi
    updates=$(grep -F 'health update' <<<"$log" | grep -E "service[\"=:]+$svc([-\"[:space:]]|$)")
    if grep -qE "service[\"=:]+$key([\"[:space:]]|$)" <<<"$updates"; then
      grep -E "service[\"=:]+$key([\"[:space:]]|$)" <<<"$updates" | tail -n1
    else
      echo "no health update names $key; $svc's keys it has: $(grep -oE "service[\"=:]+$svc[-a-z0-9]*" <<<"$updates" |
        sed -E 's/^service["=:]+//' | sort -u | paste -sd' ' - | grep . || echo none)"
    fi | cut -c1-600 | sed "s/^/  gateway$i: /"
    grep -F "$key" <<<"$log" | grep -vF 'health update' | tail -n3 | cut -c1-600 | sed "s/^/  gateway$i: /"
    grep -F 'gRPC proxy error' <<<"$log" | grep -E "service[\"=:]+$svc([\"[:space:]]|$)" | tail -n1 | cut -c1-600 | sed "s/^/  gateway$i: /"
    others=$(grep -F 'no healthy endpoints' <<<"$log" | grep -oE "service[\"=:]+$svc-[-a-z0-9]+" |
      sed -E 's/^service["=:]+//' | grep -vxF "$key" | sort -u)
    for k in $others; do
      grep -F 'no healthy endpoints' <<<"$log" | grep -E "service[\"=:]+$k([\"[:space:]]|$)" | tail -n1 | cut -c1-600 | sed "s/^/  gateway$i: /"
    done
    [ -z "$others" ] ||
      echo "  gateway$i: it dialled $svc's placeholder as $(paste -sd' ' <<<"$others"), not $key: the call's route key is not the instance's tid"
    if ep=$(grep -F "$key" <<<"$log" | grep -F 'eager connect failed after TCP probe' | tail -n1 | grep -oE 'endpoint["=:]+[^", ]+'); then
      echo "  gateway$i: the TCP connect to ${ep#endpoint*[=:]} succeeded and the TLS or HTTP/2 connect after it failed: the instance's certificate or TLS, not the name or the port" | tr -d '"'
    elif grep -F "$key" <<<"$log" | grep -qF 'no live endpoint found'; then
      echo "  gateway$i: no TCP connect from the gateway reached $key's endpoints: the name does not resolve there, or nothing answers on its port"
    fi
  done
  name=$svc-${t}0
  if log=$(kubectl logs -n "$ns" -l "app=$name" --tail=12 2>&1); then
    if [ -z "$log" ] || grep -q '^No resources found' <<<"$log"; then
      echo "  $name ($ns): no pod labelled app=$name"
    else
      cut -c1-600 <<<"$log" | sed "s/^/  $name ($ns): /"
    fi
  else
    echo "  $name ($ns): its log not read: $(head -n1 <<<"$log" | cut -c1-300)"
  fi
}
# pigeons T: the hop behind tenant T's tenantecho, for a PingPigeon the gateway
# answered Unavailable once it had reached the instance (deploy AF, #99: dialled,
# then "transport error" 30 s later, Ping on the same pod served). PingPigeon
# asks the coop for a pigeon, which the coop runs as a Job in T's namespace, and
# waits on eventbus for its result, writing nothing meanwhile. So: the
# instance's lines on coop, the pigeon or eventbus; coop0's last lines naming T;
# and T's pigeon pods (the coop's label coop.tacplus.dev/run), each with its
# phase, and the newest one's last lines. A read it is refused is said, never fatal.
pigeons() {
  local t=$1 platform ns name log pods newest
  platform=$("$here/deploy/namespaces.sh" platform) || return 0
  ns=tac-$(yq '.deployment' "$op")-$(tid "$t")
  name=tenantecho-${t}0
  echo "e2e-rpc: behind $t's tenantecho, the hop its PingPigeon waits on (coop, the pigeon, eventbus):"
  if log=$(kubectl logs -n "$ns" -l "app=$name" --tail=5000 2>&1); then
    grep -iE 'pigeon|coop|eventbus|subscri' <<<"$log" | tail -n6 | cut -c1-600 | sed "s/^/  $name ($ns): /" | grep . ||
      echo "  $name ($ns): no line names coop, a pigeon or eventbus"
  else
    echo "  $name ($ns): its log not read: $(head -n1 <<<"$log" | cut -c1-300)"
  fi
  if log=$(kubectl logs -n "$platform" -l app=coop0 --tail=5000 2>&1); then
    grep -E "/tenants/$t([\"/[:space:]]|$)|$(tid "$t")" <<<"$log" | tail -n6 | cut -c1-600 | sed "s/^/  coop0 ($platform): /" | grep . ||
      echo "  coop0 ($platform): no line names $t"
  else
    echo "  coop0 ($platform): its log not read: $(head -n1 <<<"$log" | cut -c1-300)"
  fi
  if ! pods=$(kubectl get pods -n "$ns" -l coop.tacplus.dev/run -o json 2>&1); then
    echo "  pigeon pods ($ns): not listed: $(head -n1 <<<"$pods" | cut -c1-300)"; return 0
  fi
  pods=$(jq -r '.items | sort_by(.metadata.creationTimestamp) | .[-3:][] | [.metadata.name, .status.phase,
    ([.status.containerStatuses[]?.state.waiting // .status.containerStatuses[]?.state.terminated // empty
      | " \(.reason // "")" + (if .message then ": \(.message)" else "" end)] | first // ""),
    .metadata.creationTimestamp] | "\(.[0]) \(.[1])\(.[2]), made \(.[3])"' <<<"$pods" 2>/dev/null)
  [ -n "$pods" ] || { echo "  no pigeon pod (coop.tacplus.dev/run) in $ns: the coop started none, or its Jobs are gone"; return 0; }
  cut -c1-600 <<<"$pods" | sed "s/^\([^ ]*\) /  pigeon pod \1 ($ns): /"
  newest=$(tail -n1 <<<"$pods" | cut -d' ' -f1)
  if log=$(kubectl logs -n "$ns" "$newest" --tail=12 2>&1); then
    cut -c1-600 <<<"$log" | sed "s/^/  $newest ($ns): /"
  else
    echo "  $newest ($ns): its log not read: $(head -n1 <<<"$log" | cut -c1-300)"
  fi
}
# routed SVC T ARG...: step, for a call the gateway routes to tenant T's SVC: an
# Unavailable failure ends the item with the gateway's evidence after it, and
# for a PingPigeon the pigeon's hop behind the instance.
routed() {
  local svc=$1 t=$2; shift 2
  call "$@" && return 0
  echo "e2e-rpc: seatrials $* failed: $(why)" >&2
  if grep -q 'code = Unavailable' <<<"$(why)"; then
    evidence "$svc" "$t" >&2
    [ "$1" != pingpigeon ] || pigeons "$t" >&2
  fi
  exit 1
}
# served T: $out's answer is served by tenant T's instance (its name or its tid in served_by).
served() {
  local by
  by=$(jq -r '.served_by // empty' <<<"$out")
  [[ "$by" =~ (^|/)tenants/($1|$(tid "$1"))(/|$) ]]
}

# pairs: root signs in; then each tenant gets a fresh e2e-T pair, installed in
# place of the earlier ones, signed in. Done once a job (the marker in
# SEATRIALS_HOME, the job's own): the items after the first find it, or the
# reason it failed.
pairs() {
  [ ! -f "$home/e2e-pairs.failed" ] || die "$(cat "$home/e2e-pairs.failed")"
  [ ! -f "$home/e2e-pairs.ok" ] || return 0
  ( step login --as root
    for t in "${tenants[@]}"; do
      step keygen --tenant "/tenants/$t" "e2e-$t"
      step tenant cred --replace "/tenants/$t" "e2e-$t"
      step login --as "e2e-$t"
    done ) 2>"$home/e2e-pairs.err" || {
    sed 's/^e2e-rpc: //' "$home/e2e-pairs.err" > "$home/e2e-pairs.failed"; die "$(cat "$home/e2e-pairs.failed")"; }
  : > "$home/e2e-pairs.ok"
  say "the pairs$(printf ' e2e-%s' "${tenants[@]}") are installed and signed in"
}

# listed PARENT NS: NS is among PARENT's child tenants (root's tenant list); its tid in $listed_tid.
listed() {
  step tenant list "$1"
  listed_tid=$(jq -r --arg leaf "${2##*/}" '.tenants[]? | select(.name == $leaf) | .tid' <<<"$out" | head -n1)
  [ -n "$listed_tid" ]
}

# subtenant NS: root makes NS (no ceiling: its parent's is the registry's, unset) and lists it.
subtenant() {
  local ns=$1 parent=${1%/*}
  step login --as root
  # One a dead run left behind goes first.
  if listed "$parent" "$ns"; then step tenant delete "$ns"; say "$ns: left by an earlier run, deleted"; fi
  step tenant create --no-ceiling "$ns"
  made_tid=$(jq -r '.tid // empty' <<<"$out")
  listed "$parent" "$ns" || die "$ns: made (tid ${made_tid:-none}), but tenant list $parent does not name it: $(head -c 300 <<<"$out")"
  say "$ns: made and listed (tid $listed_tid)"
}

gone() {
  step tenant delete "$1"
  ! listed "${1%/*}" "$1" || die "$1: deleted, but tenant list ${1%/*} still names it"
  say "$1: deleted, and no longer listed"
}

tenants_create() {
  local ns=/tenants/${tenants[0]}/e2e-$id
  subtenant "$ns"
  gone "$ns"
}

routing() {
  pairs
  local t
  for t in "${tenants[@]}"; do
    routed tenantecho "$t" ping --as "e2e-$t" --tenant "$(tid "$t")" "e2e routing $t"
    served "$t" || die "ping as e2e-$t to $t's tid: served by $(jq -r '.served_by // "nobody"' <<<"$out"), not $t's instance"
    [ "$(jq -r '.caller_namespace // empty' <<<"$out")" = "/tenants/$t" ] ||
      die "ping as e2e-$t: caller_namespace $(jq -r '.caller_namespace // "none"' <<<"$out"), not /tenants/$t"
    say "ping as e2e-$t to $t: served by $(jq -r .served_by <<<"$out"), caller /tenants/$t"
  done
}

cross_tenant() {
  pairs
  [ "${#tenants[@]}" -ge 2 ] || die "operator.yaml names one tenant: no other to address"
  local t other i
  for ((i = 0; i < ${#tenants[@]}; i++)); do
    t=${tenants[i]} other=${tenants[(i + 1) % ${#tenants[@]}]}
    if call ping --as "e2e-$t" --tenant "$(tid "$other")" "e2e cross-tenant $t to $other"; then
      die "ping as e2e-$t addressed to $other: answered, served by $(jq -r '.served_by // "nobody"' <<<"$out"), not refused"
    fi
    grep -Eq 'code = (PermissionDenied|Unauthenticated)' <<<"$(why)" || {
      echo "e2e-rpc: ping as e2e-$t addressed to $other: failed, but not refused (PermissionDenied or Unauthenticated): $(why)" >&2
      ! grep -q 'code = Unavailable' <<<"$(why)" || evidence tenantecho "$other" >&2
      exit 1; }
    say "ping as e2e-$t addressed to $other: refused ($(why | grep -Eo 'code = [A-Za-z]+'))"
  done
}

through_gateway() {
  pairs
  local t=${tenants[0]}
  step login --as root
  step tenant list /
  say "kernel.TenantAdmin/ListTenants as root: $(jq '.tenants | length' <<<"$out") top-level tenants"
  routed tenantecho "$t" ping --as "e2e-$t" --tenant "$(tid "$t")" "e2e through the gateway"
  served "$t" || die "tenantecho.TenantEcho/Ping as e2e-$t: served by $(jq -r '.served_by // "nobody"' <<<"$out"), not $t's"
  say "tenantecho.TenantEcho/Ping as e2e-$t: served by $(jq -r .served_by <<<"$out")"
  step trackrecord --as "e2e-$t" --tenant "$(tid "$t")"
  say "doppelganger.Doppelganger/GetPanelTrackRecord as e2e-$t: answered"
}

s2s() {
  pairs
  local t
  for t in "${tenants[@]}"; do
    routed tenantecho "$t" pingpigeon --as "e2e-$t" --tenant "$(tid "$t")" "e2e s2s $t"
    served "$t" || die "pingpigeon as e2e-$t: served by $(jq -r '.served_by // "nobody"' <<<"$out"), not $t's instance"
    [ "$(jq -r '.result // empty' <<<"$out")" = pong ] ||
      die "pingpigeon as e2e-$t: the pigeon answered $(jq -c '.result // null' <<<"$out"), not \"pong\""
    say "pingpigeon as e2e-$t: pigeon $(jq -r '.pigeon_spiffe_id // "?"' <<<"$out") answered pong (tenantecho to coop)"
  done
}

kernel_restart() {
  local ns=/tenants/${tenants[0]}/e2e-restart-$id platform selector before waited=0 limit=${E2E_RESTART_WAIT:-300}
  subtenant "$ns"
  before=$listed_tid
  platform=$("$here/deploy/namespaces.sh" platform) || die "no platform namespace (deploy/namespaces.sh)"
  selector=$(kubectl get statefulset kernel -n "$platform" -o json 2>&1 |
    jq -r '.spec.selector.matchLabels | to_entries | map("\(.key)=\(.value)") | join(",")' 2>/dev/null) && [ -n "$selector" ] ||
    die "kernel's StatefulSet in $platform: cannot read its selector as $(kubectl auth whoami -o jsonpath='{.status.userInfo.username}' 2>/dev/null || echo the deploy account)"
  kubectl delete pod -n "$platform" -l "$selector" --wait=true --timeout=120s >/dev/null 2>"$home/kubectl.err" ||
    die "deleting kernel's pods ($selector) in $platform: $(head -c 300 "$home/kubectl.err")"
  say "kernel's pods ($selector) in $platform deleted"
  until kubectl wait pod -n "$platform" -l "$selector" --for=condition=Ready --timeout=10s >/dev/null 2>&1 && call login --as root; do
    waited=$((waited + 10))
    [ "$waited" -lt "$limit" ] || die "kernel is not back after ${limit}s: no Ready pod ($selector), or login refused: $(why)"
    sleep 10
  done
  say "kernel is back: its pods Ready and root signs in"
  listed "${ns%/*}" "$ns" || die "$ns, made before the restart, is not listed after it"
  [ "$listed_tid" = "$before" ] || die "$ns: tid $before before the restart, $listed_tid after it"
  say "$ns: listed after the restart, with its tid $before"
  gone "$ns"
}

"${1//-/_}"
