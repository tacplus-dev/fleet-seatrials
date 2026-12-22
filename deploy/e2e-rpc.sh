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
#   deploy/e2e-rpc.sh tenants-list       root verifies kernel lists the configured tenant IDs
#   deploy/e2e-rpc.sh routing            each tenant's ping, routed by its tid, is served by its own instance
#   deploy/e2e-rpc.sh cross-tenant       each tenant's ping addressed to another tenant is refused
#   deploy/e2e-rpc.sh through-gateway    one call of each client-facing service answers through the gateway
#   deploy/e2e-rpc.sh s2s                each tenant's PingPigeon (tenantecho to coop, S2S) answers
#   deploy/e2e-rpc.sh kernel-restart     the configured tenants keep their IDs and creation times, seeded users their principals
#   deploy/e2e-rpc.sh signin-without-stratum   alpha's Stratum held down, kernel restarted, its user signs in (kernel#134)
#
# Through tenantecho's test surface (tacplus-dev/tenantecho#19: each record call
# is one call of stratum's record plane on the routed tenant's store, and a
# refusal is the plane's own code), as each tenant's e2e-T pair:
#
#   deploy/e2e-rpc.sh records-get                   a record written reads back, with its revision and owner
#   deploy/e2e-rpc.sh records-insert-if-absent      a second insert of a key is refused AlreadyExists, the first kept
#   deploy/e2e-rpc.sh records-replace-if-unchanged  a replace on the revision read applies, a stale one is Aborted
#   deploy/e2e-rpc.sh records-apply                 an Apply across two record types writes all or nothing
#   deploy/e2e-rpc.sh records-watch-resume          a watch resumed from its last revision misses and repeats nothing
#   deploy/e2e-rpc.sh members-two-tenants           the same key in two tenants' stores reads back each tenant's own
#   deploy/e2e-rpc.sh stream-token-expiry           a watch opened with a short-lived token is ended Unauthenticated at its expiry
#   deploy/e2e-rpc.sh restart-ready                 the pairs, and the deploy account may ask deploymentproxy for PodFaults
#   deploy/e2e-rpc.sh stratum                       a write at each level, the tenant's Stratum restarted (PodFault Kill), each read back
#   deploy/e2e-rpc.sh cross-tenant-service          each tenant's tenantecho calling another's over S2S is refused, its own answers
#
# The event trace (tacplus-dev/tacplus#265, #132), through the client's trace
# commands (trace start, trace watch, --trace-token-file):
#
#   deploy/e2e-rpc.sh trace-disabled       the 3.0 policy refuses issuance and gateway propagation
#   deploy/e2e-rpc.sh trace-denied         watch-only check on a fleet that permits issuance
#   deploy/e2e-rpc.sh trace-ready          the pairs; the first tenant's pair gets a trace token and may watch it
#   deploy/e2e-rpc.sh trace-two-terminal   two tenants' watches: a traced ping's hops in order, another tenant's
#                                          trace as markers only, ?trace_id= refused when malformed or mismatched,
#                                          a malformed body traceId refused 400 naming the reason
#   deploy/e2e-rpc.sh trace-expiry-ready   trace-ready, and a token that expires within E2E_TRACE_EXPIRY_MAX (480s)
#   deploy/e2e-rpc.sh trace-expiry         a watch ends at its token's exp, and one opened after it is refused
#
# The records keys are e2e-<E2E_ID>-<item>-..., new each run: tenantecho has no
# delete, so they stay in the tenant's store.
#
# Needs seatrials on PATH (ci/lib.sh puts bin/ there), jq, yq and, for
# kernel-restart, stratum and the evidence, kubectl's context. It prints no private key or token, and
# the client prints none either. E2E_ID names the tenants and keys it makes
# (CI_PIPELINE_ID, else the time), E2E_RESTART_WAIT bounds kernel's and a Stratum's way back (300s),
# E2E_FAULT_WAIT how long deploymentproxy may take to apply a PodFault (60s),
# E2E_STREAM_TTL is the stream's token's lifetime (60s) and E2E_STREAM_GRACE how long past it the
# stream may stay open before it counts as not ended (30s); E2E_TRACE_WAIT how long a trace's event may take
# to reach its watch (30s), and E2E_TRACE_LOGIN the test IdP's realm and user whose sign-in is traced
# ("google ada@alpha.test", the first tenant's), when the job has the test IdP's seeds.
set -uo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
op=$here/deploy/bootstrap/operator.yaml
die() { echo "e2e-rpc: $*" >&2; exit 1; }
say() { echo "e2e-rpc: $*"; }
items="pairs|tenants-list|routing|cross-tenant|through-gateway|s2s|kernel-restart|signin-without-stratum|records-get|records-insert-if-absent|records-replace-if-unchanged|records-apply|records-watch-resume|members-two-tenants|stream-token-expiry|restart-ready|stratum|cross-tenant-service|personal-context|trace-disabled|trace-denied|trace-ready|trace-two-terminal|trace-expiry-ready|trace-expiry"
[[ "${1:-}" =~ ^($items)$ ]] || { echo "usage: $0 $items" >&2; exit 2; }

if [ "$1" = tenants-list ] && yq -o=json '.tenants' "$op" | jq -e '. == []' >/dev/null; then
  say "no configured tenant fixtures"
  exit 0
fi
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
  local t=$1 platform ns name log pods newest f pod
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
  kernel_x509 "$platform"
  unwatch_pigeons
  if [ -n "$pigeon_logs" ]; then
    for f in "$pigeon_logs"/*.log; do
      [ -f "$f" ] || { echo "  no pigeon pod appeared in $ns while the call ran"; break; }
      pod=${f##*/} pod=${pod%.log}
      echo "  pigeon pod $pod ($ns), its log followed while the call ran:"
      tail -n 40 "$f" | cut -c1-600 | sed "s/^/  $pod ($ns): /" | grep . || echo "  $pod ($ns): wrote nothing"
      pigeon_events "$ns" "$pod"
    done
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
# kernel_x509 PLATFORM: kernel's last X509Mint lines and the causes it logged.
# A pigeon reached kernel and was refused its certificate ("certificate signing
# failed: failed to build certificate", tacplus#1169, job 18832114548); kernel
# logs each step (X509Mint[<id>] … service=, spiffeId=) and the whole exception,
# and its pod is Ready, so deploy/diagnose.sh never shows it. Lines only: no
# token is in them (kid and sub are).
kernel_x509() {
  local selector log
  selector=$(kubectl get statefulset kernel -n "$1" -o json 2>/dev/null |
    jq -r '.spec.selector.matchLabels | to_entries | map("\(.key)=\(.value)") | join(",")' 2>/dev/null)
  [ -n "$selector" ] || { echo "  kernel ($1): its StatefulSet's selector not read"; return 0; }
  if log=$(kubectl logs -n "$1" -l "$selector" --tail=20000 2>&1); then
    grep -E 'X509Mint|Caused by:' <<<"$log" | tail -n 40 | cut -c1-600 | sed "s/^/  kernel ($1): /" | grep . ||
      echo "  kernel ($1): no X509Mint line"
  else
    echo "  kernel ($1): its log not read: $(head -n1 <<<"$log" | cut -c1-300)"
  fi
}
# pigeon_events NS POD: the pod's events (scheduled, pulled, created, started,
# killed: they outlive the pod), oldest first, its last 15.
pigeon_events() {
  local events
  if ! events=$(kubectl get events -n "$1" --field-selector "involvedObject.name=$2" -o json 2>&1); then
    echo "  $2 ($1): its events not read: $(head -n1 <<<"$events" | cut -c1-300)"; return 0
  fi
  events=$(jq -r '.items | sort_by(.lastTimestamp // .eventTime // "") | .[]
    | "\(.lastTimestamp // .eventTime // "-") \(.type // "") \(.reason // ""): \(.message // "")"' <<<"$events" 2>/dev/null | tail -n 15)
  [ -n "$events" ] || { echo "  $2 ($1): no events"; return 0; }
  cut -c1-600 <<<"$events" | sed "s/^/  $2 ($1) event: /"
}
# watch_pigeons T: while a PingPigeon runs, each pigeon pod that appears in
# tenant T's namespace has its log followed into $pigeon_logs/<pod>.log. The
# coop deletes a run's Job when the run ends (CancelPigeon), so by the time
# pigeons reads the evidence the pod and its log are gone (tacplus#1169, the
# deploy of d3fabb4: "no pigeon pod" after a pigeon had run 28 s). Pods there
# before the call are left out; it stops itself after 240 polls, and
# unwatch_pigeons stops it sooner.
pigeon_logs="" pigeon_watcher=""
pigeon_names() {
  kubectl get pods -n "$1" -l coop.tacplus.dev/run -o json 2>/dev/null | jq -r '.items[].metadata.name' 2>/dev/null
}
# follow_pigeon NS POD DIR: POD's log into DIR/POD.log, followed. A container
# still being created answers BadRequest "is waiting to start" at once, not
# after --pod-running-timeout (tacplus#1169, the deploy of 8f410de: the only
# line kept was ContainerCreating): ask again each second until it starts, the
# pod is gone or the watch stops, so the file holds the log, or why there is none.
follow_pigeon() {
  local ns=$1 name=$2 dir=$3 i
  for ((i = 0; i < 240; i++)); do
    kubectl logs -n "$ns" "$name" -f --pod-running-timeout=60s > "$dir/$name.log" 2>&1 && return 0
    grep -qE 'is waiting to start|ContainerCreating|PodInitializing' "$dir/$name.log" || return 0
    [ ! -e "$dir/stop" ] || return 0
    sleep 1
  done
}
follow_pigeons() {
  local ns=$1 dir=$2 i name
  for ((i = 0; i < 240; i++)); do
    [ ! -e "$dir/stop" ] || break
    for name in $(pigeon_names "$ns"); do
      grep -qxF "$name" "$dir/seen" && continue
      echo "$name" >> "$dir/seen"
      follow_pigeon "$ns" "$name" "$dir" &
    done
    sleep 0.5
  done
  sleep 1 # the followed logs' last lines
  jobs -p | xargs -r kill 2>/dev/null || true
  wait 2>/dev/null || true
}
watch_pigeons() {
  local ns
  ns=tac-$(yq '.deployment' "$op")-$(tid "$1")
  pigeon_logs=$(mktemp -d "$home/pigeons.XXXXXX") || { pigeon_logs=""; return 0; }
  pigeon_names "$ns" > "$pigeon_logs/seen"
  follow_pigeons "$ns" "$pigeon_logs" &
  pigeon_watcher=$!
}
unwatch_pigeons() {
  [ -n "$pigeon_watcher" ] || return 0
  touch "$pigeon_logs/stop"
  wait "$pigeon_watcher" 2>/dev/null || true
  pigeon_watcher=""
}
# routed SVC T ARG...: step, for a call the gateway routes to tenant T's SVC: an
# Unavailable failure ends the item with the gateway's evidence after it; a
# failed PingPigeon, whatever its code, with the pigeon's hop behind the instance.
routed() {
  local svc=$1 t=$2; shift 2
  call "$@" && return 0
  echo "e2e-rpc: seatrials $* failed: $(why)" >&2
  if grep -q 'code = Unavailable' <<<"$(why)"; then
    evidence "$svc" "$t" >&2
  fi
  [ "$1" != pingpigeon ] || pigeons "$t" >&2
  exit 1
}
# served T [FIELD]: $out's answer is served by tenant T's instance (its name or its tid in served_by, or FIELD).
served() {
  local by
  by=$(jq -r --arg f "${2:-served_by}" '.[$f] // empty' <<<"$out")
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

# Verify existing top-level tenants. Only a service can create tenants.
# Keep the creation times too, since bootstrapping can recreate the same IDs.
tenant_inventory() {
  local t expected created
  inventory=
  step tenant list /tenants
  for t in "${tenants[@]}"; do
    expected=$(tid "$t")
    created=$(jq -er --arg name "$t" --arg tid "$expected" '
      [.tenants[]? | select(.name == $name)]
      | select(length == 1 and $tid != "" and .[0].tid == $tid)
      | .[0].created_at | strings | select(length > 0)
    ' <<<"$out") || die "/tenants/$t: missing, wrong tenant ID or no creation time"
    inventory+="$t=$created "
    say "/tenants/$t: listed"
  done
}

tenants_list() {
  step login --as root
  tenant_inventory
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
  step tenant list /tenants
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
    watch_pigeons "$t"
    routed tenantecho "$t" pingpigeon --as "e2e-$t" --tenant "$(tid "$t")" "e2e s2s $t"
    unwatch_pigeons
    served "$t" || die "pingpigeon as e2e-$t: served by $(jq -r '.served_by // "nobody"' <<<"$out"), not $t's instance"
    # echo.ping's result is its request (tacplus-dev/pigeon README, internal/host Echo): the message comes back.
    [ "$(jq -r '.result // empty' <<<"$out")" = "e2e s2s $t" ] ||
      die "pingpigeon as e2e-$t: the pigeon answered $(jq -c '.result // null' <<<"$out"), not the request \"e2e s2s $t\""
    say "pingpigeon as e2e-$t: pigeon $(jq -r '.pigeon_spiffe_id // "?"' <<<"$out") echoed the request (tenantecho to coop)"
  done
}

# Keep each comparison in memory. No claim, token or fingerprint in the job log.
fixture_principal() {
  local realm=$1 login=$2 tenant=$3 digest
  digest=$(python3 "$here/test-idp/testidp.py" tacplus-principal "${SEATRIALS_HOST:-seatrials.tacplus.dev}" \
    "https://idp.test.tacplus.dev:8443/realms/$realm" <(yq -o=json . "$here/test-idp/realms/$realm.yaml") \
    "$login" "/tenants/$tenant" 2>/dev/null) && [[ "$digest" =~ ^[a-f0-9]{64}$ ]] || return 1
  printf '%s' "$digest"
}

# restart_kernel: kernel's pods deleted, and waited for until they are Ready and root signs in.
restart_kernel() {
  local platform selector waited=0 limit=${E2E_RESTART_WAIT:-300}
  platform=$("$here/deploy/namespaces.sh" platform) || die "no platform namespace (deploy/namespaces.sh)"
  selector=$(kubectl get statefulset kernel -n "$platform" -o json 2>/dev/null |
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
}

kernel_restart() {
  local before
  tenants_list
  before=$inventory
  local google="" microsoft="" after
  if [ -n "${TEST_IDP_SEED:-}${TEST_IDP_CLIENT_SEED:-}" ]; then
    [ -n "${TEST_IDP_SEED:-}" ] && [ -n "${TEST_IDP_CLIENT_SEED:-}" ] || die "incomplete test IdP seeds"
    google=$(fixture_principal google ada@alpha.test alpha) || die "google fixture sign-in failed before restart"
    microsoft=$(fixture_principal microsoft bo@beta.test beta) || die "microsoft fixture sign-in failed before restart"
  else
    say "no test IdP seeds, checking tenant records only"
  fi
  restart_kernel
  tenant_inventory
  [ "$before" = "$inventory" ] || die "tenant creation times changed after restart"
  say "tenant records retained their IDs and creation times"
  if [ -n "$google" ]; then
    after=$(fixture_principal google ada@alpha.test alpha) || die "google fixture sign-in failed after restart"
    [ "$google" = "$after" ] || die "google principal changed after restart"
    after=$(fixture_principal microsoft bo@beta.test beta) || die "microsoft fixture sign-in failed after restart"
    [ "$microsoft" = "$after" ] || die "microsoft principal changed after restart"
    say "both fixture sign-ins retained their principals"
  fi
}

# ---------------------------------------------------------------- tenantecho's test surface

# as T: the arguments a record call or a pingpeer as tenant T's pair, routed to T, starts with.
as() { echo --as "e2e-$1" --tenant "$(tid "$1")"; }
# revision: $out's revision, a number (protojson writes an int64 as a string).
revision() { jq -r '(.revision // "0") | tonumber' <<<"$out"; }
# refused T CODE WHAT ARG...: seatrials ARG..., a call routed to tenant T, must
# fail with CODE; an answer, or another failure, ends the item, saying what
# came back (and, for Unavailable, the gateway's evidence).
refused() {
  local t=$1 code=$2 what=$3; shift 3
  if call "$@"; then die "$what: answered $(head -c 300 <<<"$out"), not refused ($code)"; fi
  grep -q "code = $code\\b" <<<"$(why)" || {
    echo "e2e-rpc: $what: failed, but not refused ($code): $(why)" >&2
    ! grep -q 'code = Unavailable' <<<"$(why)" || evidence tenantecho "$t" >&2
    exit 1; }
}
# reads T LEVEL KEY VALUE [REVISION]: tenant T's KEY of LEVEL reads back VALUE
# (at REVISION when named), written by T's own instance; else the item ends,
# saying what it read.
reads() {
  local t=$1 level=$2 k=$3 v=$4 r=${5:-}
  routed tenantecho "$t" record get $(as "$t") --level "$level" "$k"
  [ "$(jq -r .found <<<"$out")" = true ] || die "record get as e2e-$t, $level $k: not found, though written (\"$v\")"
  [ "$(jq -r .value <<<"$out")" = "$v" ] || die "record get as e2e-$t, $level $k: value $(jq -c .value <<<"$out"), not \"$v\""
  [ -z "$r" ] || [ "$(revision)" = "$r" ] || die "record get as e2e-$t, $level $k: revision $(revision), not $r, the write's"
  served "$t" owner || die "record get as e2e-$t, $level $k: owner $(jq -r '.owner // "none"' <<<"$out"), not $t's instance"
}
# absent T LEVEL KEY: tenant T's store has no KEY of LEVEL (found: false).
absent() {
  routed tenantecho "$1" record get $(as "$1") --level "$2" "$3"
  [ "$(jq -r .found <<<"$out")" = false ] ||
    die "record get as e2e-$1, $2 $3: found ($(jq -c '{value, revision, owner}' <<<"$out")), though $4"
}

records_get() {
  pairs
  local t k r
  for t in "${tenants[@]}"; do
    k=e2e-$id-get-$t
    routed tenantecho "$t" record put $(as "$t") "$k" "get $id"
    r=$(revision)
    reads "$t" memory "$k" "get $id" "$r"
    say "record get as e2e-$t: $k reads back \"get $id\" at revision $r, the put's, owner $(jq -r .owner <<<"$out")"
    absent "$t" memory "$k-never" "never written"
    say "record get as e2e-$t: $k-never, never written, is found: false"
  done
}

records_insert_if_absent() {
  pairs
  local t k r
  for t in "${tenants[@]}"; do
    k=e2e-$id-insert-$t
    routed tenantecho "$t" record insert-if-absent $(as "$t") "$k" first
    r=$(revision)
    say "record insert-if-absent as e2e-$t: $k written at revision $r"
    refused "$t" AlreadyExists "record insert-if-absent as e2e-$t, $k a second time" record insert-if-absent $(as "$t") "$k" second
    say "record insert-if-absent as e2e-$t: $k a second time refused ($(why | grep -Eo 'code = [A-Za-z]+'))"
    reads "$t" memory "$k" first "$r"
    say "record get as e2e-$t: $k is still the first insert's, at revision $r"
  done
}

records_replace_if_unchanged() {
  pairs
  local t k r1 r2
  for t in "${tenants[@]}"; do
    k=e2e-$id-replace-$t
    routed tenantecho "$t" record put $(as "$t") "$k" one
    r1=$(revision)
    routed tenantecho "$t" record replace-if-unchanged $(as "$t") --revision "$r1" "$k" two
    r2=$(revision)
    [ "$r2" -gt "$r1" ] || die "record replace-if-unchanged as e2e-$t, $k on revision $r1: answered revision $r2, not a later one"
    say "record replace-if-unchanged as e2e-$t: $k on its current revision $r1 applied, now revision $r2"
    refused "$t" Aborted "record replace-if-unchanged as e2e-$t, $k on the stale revision $r1" \
      record replace-if-unchanged $(as "$t") --revision "$r1" "$k" three
    say "record replace-if-unchanged as e2e-$t: $k on the stale revision $r1 refused ($(why | grep -Eo 'code = [A-Za-z]+'))"
    reads "$t" memory "$k" two "$r2"
    say "record get as e2e-$t: $k is the applied replace's, at revision $r2"
  done
}

# records_apply: an Apply over two record types (memory and local, each its own
# map) whose second op is refused writes neither; one whose ops all apply writes both.
records_apply() {
  pairs
  local t p r0 rl rm
  for t in "${tenants[@]}"; do
    p=e2e-$id-apply-$t
    routed tenantecho "$t" record put $(as "$t") "$p-held" before
    r0=$(revision)
    refused "$t" AlreadyExists "record apply as e2e-$t, a local put and a memory insert-if-absent of a key held" \
      record apply $(as "$t") "put:local:$p-new=after" "insert-if-absent:memory:$p-held=after"
    say "record apply as e2e-$t: a local put of $p-new with a memory insert-if-absent of $p-held, held, refused ($(why | grep -Eo 'code = [A-Za-z]+'))"
    absent "$t" local "$p-new" "the Apply that would have written it was refused"
    reads "$t" memory "$p-held" before "$r0"
    say "record apply as e2e-$t: neither op landed: local $p-new is found: false, memory $p-held still \"before\" at revision $r0"
    routed tenantecho "$t" record apply $(as "$t") "put:local:$p-new=both" "put:memory:$p-other=both"
    [ "$(jq '.revisions | length' <<<"$out")" = 2 ] || die "record apply as e2e-$t, two puts: answered $(head -c 300 <<<"$out"), not two revisions"
    rl=$(jq -r '.revisions[0] | tonumber' <<<"$out") rm=$(jq -r '.revisions[1] | tonumber' <<<"$out")
    reads "$t" local "$p-new" both "$rl"
    reads "$t" memory "$p-other" both "$rm"
    say "record apply as e2e-$t: a local put of $p-new and a memory put of $p-other both landed, at revisions $rl and $rm"
  done
}

# mine PREFIX: $out's watched changes of keys starting PREFIX, each KEY@REVISION, on one line.
mine() { jq -r --arg p "$1" '[.changes[] | select(.key | startswith($p)) | "\(.key)@\(.revision)"] | join(" ")' <<<"$out"; }

# records_watch_resume: a, b and c written; a watch from a's revision is cut
# after b's change; d written; the watch resumed from b's revision must give
# c's and d's changes, each once, in order, and not b's again.
records_watch_resume() {
  pairs
  local t p ra rb rc rd want
  for t in "${tenants[@]}"; do
    p=e2e-$id-watch-$t-
    routed tenantecho "$t" record put $(as "$t") "${p}a" a; ra=$(revision)
    routed tenantecho "$t" record put $(as "$t") "${p}b" b; rb=$(revision)
    routed tenantecho "$t" record put $(as "$t") "${p}c" c; rc=$(revision)
    routed tenantecho "$t" record watch $(as "$t") --from "$ra" --until "${p}b" --timeout 60s
    want="${p}b@$rb"
    [ "$(mine "$p")" = "$want" ] || die "record watch as e2e-$t from revision $ra, until ${p}b: got [$(mine "$p")], not [$want]"
    say "record watch as e2e-$t from revision $ra: ${p}b at $rb, then cut"
    routed tenantecho "$t" record put $(as "$t") "${p}d" d; rd=$(revision)
    routed tenantecho "$t" record watch $(as "$t") --from "$rb" --until "${p}d" --timeout 60s
    want="${p}c@$rc ${p}d@$rd"
    [ "$(mine "$p")" = "$want" ] ||
      die "record watch as e2e-$t resumed from revision $rb, until ${p}d: got [$(mine "$p")], not [$want] (each change after $rb once, none before)"
    say "record watch as e2e-$t resumed from revision $rb: ${p}c at $rc and ${p}d at $rd, each once, ${p}b not again"
  done
}

# members_two_tenants: the same key, written in each of two tenants, reads back
# each tenant's own value and owner; a key written in one only is absent in the other.
members_two_tenants() {
  pairs
  [ "${#tenants[@]}" -ge 2 ] || die "operator.yaml names one tenant: no second to compare"
  local a=${tenants[0]} b=${tenants[1]} k=e2e-$id-members t other
  for t in "$a" "$b"; do
    routed tenantecho "$t" record put $(as "$t") "$k" "$t $id"
    routed tenantecho "$t" record put $(as "$t") "$k-$t-only" "$t $id"
  done
  for t in "$a" "$b"; do
    other=$a; [ "$t" != "$a" ] || other=$b
    reads "$t" memory "$k" "$t $id"
    say "record get as e2e-$t: $k reads $t's own \"$t $id\", owner $(jq -r .owner <<<"$out")"
    absent "$t" memory "$k-$other-only" "written in $other only"
    say "record get as e2e-$t: $k-$other-only, written in $other only, is found: false"
  done
}

# stream_token_expiry: a watch opened with a token that expires in
# E2E_STREAM_TTL seconds, from just before a fresh write, delivers that write,
# then is ended by the server, Unauthenticated, once the token expires: not
# before, and not E2E_STREAM_GRACE seconds after.
stream_token_expiry() {
  pairs
  local t=${tenants[0]} ttl=${E2E_STREAM_TTL:-60} grace=${E2E_STREAM_GRACE:-30} k r ended code secs exp
  k=e2e-$id-stream-$t
  routed tenantecho "$t" record put $(as "$t") "$k" open; r=$(revision)
  call record watch $(as "$t") --from "$((r - 1))" --until "$k-never" --timeout "$((ttl + grace))s" --ttl "$ttl" &&
    die "record watch as e2e-$t with a ${ttl}s token: ended by --until on a key never written: $(head -c 300 <<<"$out")"
  ended=$(jq -r '.ended // empty' <<<"$out" 2>/dev/null)
  [ -n "$ended" ] || die "record watch as e2e-$t with a ${ttl}s token: failed: $(why)"
  code=$(jq -r .code <<<"$out") secs=$(jq -r '.seconds | floor' <<<"$out") exp=$(jq -r '.token_expires_in // 0 | floor' <<<"$out")
  if [ "$code" = Unavailable ] && [ "$(jq '.changes | length' <<<"$out")" = 0 ]; then
    echo "e2e-rpc: record watch as e2e-$t: failed: $(why)" >&2; evidence tenantecho "$t" >&2; exit 1
  fi
  [ "$(mine "$k")" = "$k@$r" ] || die "record watch as e2e-$t with a ${ttl}s token: the stream delivered [$(mine "$k")], not [$k@$r], before it ended ($ended, $code after ${secs}s)"
  case $ended in
    timeout) die "record watch as e2e-$t with a token expiring in ${exp}s: still open after ${secs}s, ${grace}s past its expiry: the server did not end it" ;;
    server) ;;
    *) die "record watch as e2e-$t: ended $ended after ${secs}s, not by the server" ;;
  esac
  [ "$code" = Unauthenticated ] ||
    die "record watch as e2e-$t with a token expiring in ${exp}s: the server ended it after ${secs}s with $code ($(jq -r '.message // ""' <<<"$out")), not Unauthenticated"
  [ "$secs" -ge "$((exp - 5))" ] ||
    die "record watch as e2e-$t with a token expiring in ${exp}s: ended Unauthenticated after ${secs}s, before its token expired"
  say "record watch as e2e-$t with a token expiring in ${exp}s: delivered $k at $r, then ended by the server after ${secs}s, Unauthenticated"
}

# tns T: tenant T's namespace.
tns() { echo "tac-$(yq '.deployment' "$op")-$(tid "$1")"; }
# stratum_pods T: tenant T's Stratum pods (stratum-T-N, the operator's StatefulSet), each NAME UID READY, in $pods.
stratum_pods() {
  local json
  json=$(kubectl get pods -n "$(tns "$1")" -o json 2>"$home/kubectl.err") ||
    die "the pods of $(tns "$1"): not listed: $(head -n1 "$home/kubectl.err" | cut -c1-300)"
  pods=$(jq -r --arg re "^stratum-$1-[0-9]+$" '.items[] | select(.metadata.name | test($re)) | [.metadata.name, .metadata.uid,
    ([.status.conditions[]? | select(.type == "Ready") | .status] | first // "False")] | join(" ")' <<<"$json")
}

# The kind a deployment asks deploymentproxy for a pod fault by (its README,
# Chaos faults): a PodFault in the deployment's own namespace, which
# deploymentproxy applies to a pod there or in one of its tenant namespaces.
faults=podfaults.deploymentproxy.tacplus.dev

# restart_ready: the pairs, the cluster serves PodFaults (deploymentproxy 0.3 on),
# and the deploy account may create, read, list and delete them in the platform
# namespace: the stratum item restarts the first tenant's Stratum by asking
# deploymentproxy to kill its pods, since in a tenant's namespace the account
# only reads (pods, pods/log, events: cluster#70).
restart_ready() {
  pairs >/dev/null
  local platform kinds verb
  platform=$("$here/deploy/namespaces.sh" platform) || die "no platform namespace (deploy/namespaces.sh)"
  kinds=$(kubectl api-resources --api-group=deploymentproxy.tacplus.dev -o name 2>&1) ||
    die "the cluster's deploymentproxy kinds not listed: $(head -n1 <<<"$kinds" | cut -c1-300)"
  grep -qx "$faults" <<<"$kinds" ||
    die "the cluster serves no PodFault (deploymentproxy before 0.3 has none), so the item cannot restart ${tenants[0]}'s Stratum"
  for verb in create get list delete; do
    kubectl auth can-i "$verb" "$faults" -n "$platform" >/dev/null 2>&1 ||
      die "the deploy account may not $verb PodFaults in $platform, so the item cannot ask deploymentproxy to restart ${tenants[0]}'s Stratum (cluster's fleet-deploy)"
  done
}

# restart_pods CASE PLATFORM NS POD...: deploymentproxy kills each POD in NS, then the PodFaults are deleted.
# Each pod has 30s to stop, a pod's default grace period, as when the item
# deleted the pods itself: a full stop, not a crash.
restart_pods() {
  fault_pods Kill "duration: 30s, gracePeriodSeconds: 30" "$@"
  unfault "$2" "${made[@]}"
}
# fault_pods ACTION BOUNDS CASE PLATFORM NS POD...: deploymentproxy does ACTION to each POD in NS, one PodFault
# each, made in PLATFORM, the deployment's namespace, and named in made: an earlier run's
# go first; each is waited for until deploymentproxy has applied it
# (Applied=True). A refusal (Applied=False, with its
# reason) or no answer in E2E_FAULT_WAIT (60s) ends the item, saying which.
made=()
fault_pods() {
  local action=$1 bounds=$2 scenario=$3 item=${3%%/*} platform=$4 ns=$5 p name st waited; shift 5
  made=()
  kubectl delete "$faults" -n "$platform" -l "e2e.tacplus.dev/item=$item" --ignore-not-found >/dev/null 2>&1
  for p; do
    name=e2e-$id-$item-$p
    kubectl create -f - >/dev/null 2>"$home/kubectl.err" <<EOF || { unfault "$platform" "${made[@]}"; die "asking deploymentproxy to ${action,,} $p in $ns (PodFault $name in $platform): $(head -c 300 "$home/kubectl.err")"; }
apiVersion: deploymentproxy.tacplus.dev/v1
kind: PodFault
metadata:
  name: $name
  namespace: $platform
  labels:
    e2e.tacplus.dev/item: $item
spec: {tag: "e2e=$id,item=$scenario", action: $action, target: {namespace: $ns, pod: $p}, $bounds}
EOF
    made+=("$name")
  done
  for name in "${made[@]}"; do
    waited=0
    while :; do
      st=$(kubectl get "$faults" "$name" -n "$platform" -o json 2>/dev/null |
        jq -r 'first(.status.conditions[]? | select(.type == "Applied")) | "\(.status) \(.reason): \(.message)"' 2>/dev/null)
      case $st in
        "True "*) break ;;
        "False Error: "* | "Unknown "* | "") ;; # retried after an API error, being applied, or not seen yet
        *) unfault "$platform" "${made[@]}"; die "deploymentproxy refused PodFault $name in $platform (${action,,} ${name#e2e-"$id"-$item-} in $ns): ${st#False }" ;;
      esac
      waited=$((waited + 5))
      [ "$waited" -lt "${E2E_FAULT_WAIT:-60}" ] || {
        unfault "$platform" "${made[@]}"; die "PodFault $name in $platform not applied after ${E2E_FAULT_WAIT:-60}s: ${st:-no status (is deploymentproxy running?)}"; }
      sleep 5
    done
  done
}
# unfault PLATFORM NAME...: the PodFaults NAME deleted; one left is said, never fatal (the next run deletes it).
unfault() {
  local platform=$1; shift
  [ $# -gt 0 ] || return 0
  kubectl delete "$faults" -n "$platform" "$@" --ignore-not-found >/dev/null 2>"$home/kubectl.err" ||
    say "the PodFaults $* in $platform not deleted: $(head -c 300 "$home/kubectl.err")"
}

# stratum: a write at each level in the first tenant, its Stratum's pods killed
# by deploymentproxy (each member is replaced and reopens its own journal),
# and each read back once the Stratum answers again. LOCAL must be back, as
# written; MEMORY may be lost or kept, and the output says which. (REMOTE was
# retired with its record type, tacplus#1320, tenantecho#34.)
stratum() {
  restart_ready
  local t=${tenants[0]} ns platform level k before names waited=0 limit=${E2E_RESTART_WAIT:-300}
  local -A rev=()
  local members
  ns=$(tns "$t")
  platform=$("$here/deploy/namespaces.sh" platform)
  members=$(yq '.topology.stratum_members // 3' "$op")
  stratum_pods "$t"; before=$pods
  [ -n "$before" ] && [ "$(wc -l <<<"$before")" -eq "$members" ] && ! grep -qv ' True$' <<<"$before" ||
    die "expected $members Ready Stratum pods in $ns before the restart"
  names=$(cut -d' ' -f1 <<<"$before" | sort | paste -sd' ' -)
  for level in memory local; do
    k=e2e-$id-stratum-$t-$level
    routed tenantecho "$t" record put $(as "$t") --level "$level" "$k" "stratum $id $level"
    rev[$level]=$(revision); say "$level: $k acked at revision ${rev[$level]}"
  done
  # shellcheck disable=SC2086 # one argument a pod
  restart_pods stratum/durability-levels "$platform" "$ns" $names
  say "$t's Stratum pods ($names) in $ns killed by deploymentproxy (a PodFault each, in $platform)"
  until
    stratum_pods "$t"
    [ "$(cut -d' ' -f1 <<<"$pods" | sort | paste -sd' ' -)" = "$names" ] && ! grep -qv ' True$' <<<"$pods" &&
      ! grep -qFf <(cut -d' ' -f2 <<<"$before") <<<"$pods" &&
      call record get $(as "$t") --level local "e2e-$id-stratum-$t-local"
  do
    waited=$((waited + 10))
    [ "$waited" -lt "$limit" ] || die "$t's Stratum is not back after ${limit}s: its pods [$(paste -sd',' <<<"$pods")], or the record plane: $(why)"
    sleep 10
  done
  say "$t's Stratum is back: its pods new and Ready, and the record plane answers"
  reads "$t" local "e2e-$id-stratum-$t-local" "stratum $id local" "${rev[local]}"
  say "local: e2e-$id-stratum-$t-local is back after the restart, at revision ${rev[local]}"
  routed tenantecho "$t" record get $(as "$t") --level memory "e2e-$id-stratum-$t-memory"
  if [ "$(jq -r .found <<<"$out")" = true ]; then
    say "memory: e2e-$id-stratum-$t-memory kept through the restart (MEMORY may be lost on one)"
  else
    say "memory: e2e-$id-stratum-$t-memory lost on the restart, as MEMORY may be"
  fi
}

# signin_without_stratum: every Stratum pod of alpha held down by deploymentproxy (a Failure, 5
# minutes, its longest), kernel restarted, then alpha's Google user signs in: kernel read the tenant's
# sign-in settings from its own disk. The same pods must be down before kernel stops and after the sign-in, within
# the Failure's time, else it proves nothing. Then the Stratum is put back, whatever happened, and must answer again.
signin_without_stratum() {
  restart_ready
  local t=alpha ns platform names before since waited=0 limit=${E2E_RESTART_WAIT:-300} hold=${E2E_FAILURE_SECONDS:-300}
  ns=$(tns "$t")
  platform=$("$here/deploy/namespaces.sh" platform)
  stratum_pods "$t"; before=$(cut -d' ' -f1,2 <<<"$pods")
  [ -n "$pods" ] && [ "$(wc -l <<<"$pods")" -eq "$(yq '.topology.stratum_members // 3' "$op")" ] && ! grep -qv ' True$' <<<"$pods" ||
    die "expected every Stratum pod in $ns Ready before the restart: [$(paste -sd',' <<<"$pods")]"
  names=$(cut -d' ' -f1 <<<"$before" | paste -sd' ' -)
  # The EXIT trap outlives this function's locals.
  held_in=$platform
  trap 'unfault "$held_in" "${made[@]}"' EXIT
  since=$SECONDS
  # shellcheck disable=SC2086 # one argument a pod
  fault_pods Failure "duration: ${hold}s" kernel/signin-without-stratum "$platform" "$ns" $names
  until stratum_down "$t" "$before"; do
    waited=$((waited + 5))
    [ "$waited" -lt 90 ] || die "$t's Stratum pods are not all down 90s after their PodFaults: [$(paste -sd',' <<<"$pods")]"
    sleep 5
  done
  say "$t's Stratum pods ($names) in $ns are held down by deploymentproxy (a PodFault each, in $platform)"
  restart_kernel
  python3 "$here/test-idp/testidp.py" tacplus "${SEATRIALS_HOST:-seatrials.tacplus.dev}" https://idp.test.tacplus.dev:8443/realms/google \
    <(yq -o=json . "$here/test-idp/realms/google.yaml") ada@alpha.test || die "$t's Google user does not sign in after the kernel restart, $t's Stratum down"
  [ $((SECONDS - since)) -lt "$hold" ] ||
    die "the sign-in ended $((SECONDS - since))s after $t's PodFaults, which last ${hold}s, so it proves nothing: kernel took too long to restart"
  stratum_down "$t" "$before" ||
    die "$t's Stratum came back before the sign-in, so it proves nothing: [$(paste -sd',' <<<"$pods")]"
  say "$t's Google user signed in after the kernel restart, $t's Stratum still down"
  unfault "$platform" "${made[@]}"
  waited=0
  until stratum_pods "$t"; [ "$(cut -d' ' -f1 <<<"$pods" | paste -sd' ' -)" = "$names" ] && ! grep -qv ' True$' <<<"$pods" &&
    call record get $(as "$t") --level local "e2e-$id-none"; do
    waited=$((waited + 10))
    [ "$waited" -lt "$limit" ] || die "$t's Stratum is not back after ${limit}s: its pods [$(paste -sd',' <<<"$pods")], or the record plane: $(why)"
    sleep 10
  done
  say "$t's Stratum is back: its pods Ready, and the record plane answers"
}
# stratum_down T PODS: tenant T's Stratum pods are PODS (each NAME UID), none of them Ready.
stratum_down() {
  stratum_pods "$1"
  [ "$(cut -d' ' -f1,2 <<<"$pods")" = "$2" ] && ! grep -q ' True$' <<<"$pods"
}

# cross_tenant_service: each tenant's tenantecho, calling another tenant's over
# S2S as itself (PingPeer), is refused PermissionDenied; calling its own
# tenant's, it is answered there, so the refusal is the tenant boundary and not
# the wiring.
cross_tenant_service() {
  pairs
  [ "${#tenants[@]}" -ge 2 ] || die "operator.yaml names one tenant: no other to call"
  local t other i
  for ((i = 0; i < ${#tenants[@]}; i++)); do
    t=${tenants[i]} other=${tenants[(i + 1) % ${#tenants[@]}]}
    routed tenantecho "$t" pingpeer $(as "$t") "$(tid "$other")"
    served "$t" caller || die "pingpeer as e2e-$t: the caller was $(jq -r '.caller // "nobody"' <<<"$out"), not $t's instance"
    [ "$(jq -r .code <<<"$out")" = 7 ] ||
      die "pingpeer as e2e-$t: $t's tenantecho calling $other's over S2S got $(jq -r '.code_name // "?"' <<<"$out") ($(jq -r '.message // ""' <<<"$out")), served by $(jq -r '.served_by | if . == "" then "nobody" else . end' <<<"$out"), not PermissionDenied"
    [ -z "$(jq -r '.served_by // empty' <<<"$out")" ] || die "pingpeer as e2e-$t: refused, but served by $(jq -r .served_by <<<"$out")"
    say "pingpeer as e2e-$t: $t's tenantecho calling $other's over S2S refused, PermissionDenied: $(jq -r .message <<<"$out" | cut -c1-200)"
    routed tenantecho "$t" pingpeer $(as "$t") "$(tid "$t")"
    [ "$(jq -r .code <<<"$out")" = 0 ] && served "$t" ||
      die "pingpeer as e2e-$t: $t's tenantecho calling its own tenant's got $(jq -r '.code_name // "?"' <<<"$out") ($(jq -r '.message // ""' <<<"$out")), served by $(jq -r '.served_by | if . == "" then "nobody" else . end' <<<"$out"): the S2S wiring, not the boundary"
    say "pingpeer as e2e-$t: its own tenant's tenantecho answered, served by $(jq -r .served_by <<<"$out")"
  done
}

# ---------------------------------------------------------------- the event trace (tacplus-dev/tacplus#265, #132)

# A trace token (kernel#113) is a capability: it and its trace id stay in files
# of the job's SEATRIALS_HOME (0600, in a 0700 directory, removed at the end),
# never in an argument, the output or an error. The output names a trace by
# kernel's audit fingerprint of its id (the first 16 hex characters of its
# SHA-256), so a run can be matched with kernel's audit lines and nothing more.
fp() { printf %s "$1" | sha256sum | cut -c1-16; }
# complete FILE: a watch's lines written so far, the last one only once it is whole.
complete() { head -n "$(wc -l < "$1")" "$1"; }
# events FILE: how many events a watch has printed (its last line, how it ended, is none).
events() { complete "$1" | jq -s '[.[] | select(has("ended") | not)] | length' 2>/dev/null || echo 0; }
# hops: the events on stdin, one line each, numbered, without the trace id.
hops() {
  jq -r 'select(has("ended") | not) | if (keys == ["trace_id"]) then "(the trace id alone)" else
    [(.kind // "TRACE_EVENT_KIND_UNSPECIFIED" | sub("^TRACE_EVENT_KIND_"; "")), "service=\(.round.service // "")",
     "rpc=\((.rpc // {}) | [.[] | tostring] | join(","))", "tid=\(.tid // "")", "peer=\(.peer // "")",
     "status=\(.status // 0)"] | join(" ") end' 2>/dev/null | nl -w1 -s' ' | sed 's/^/  #/'
}
# ended FILE: how a watch ended (its last line), else nothing.
ended() { complete "$1" | jq -c 'select(has("ended"))' 2>/dev/null | tail -n1; }
# until_seen FILE JQ: waits (E2E_TRACE_WAIT, 30s) for an event the filter JQ selects; fails if the watch ends first.
until_seen() {
  local waited=0
  until complete "$1" | jq -e "select(has(\"ended\") | not) | $2" >/dev/null 2>&1; do
    [ -z "$(ended "$1")" ] && [ "$waited" -lt "${E2E_TRACE_WAIT:-30}" ] || return 1
    sleep 1; waited=$((waited + 1))
  done
}
# until_more FILE N: waits (E2E_TRACE_WAIT) for a watch's events to pass N; fails if the watch ends first.
until_more() {
  local waited=0
  until [ "$(events "$1")" -gt "$2" ]; do
    [ -z "$(ended "$1")" ] && [ "$waited" -lt "${E2E_TRACE_WAIT:-30}" ] || return 1
    sleep 1; waited=$((waited + 1))
  done
}
# settle FILE: waits until a watch has printed nothing new for three polls a second apart (E2E_TRACE_WAIT bounds it):
# a call's events reach the watch one by one.
settle() {
  local last=-1 now quiet=0 waited=0
  while [ "$quiet" -lt 3 ] && [ "$waited" -lt "${E2E_TRACE_WAIT:-30}" ]; do
    now=$(events "$1")
    if [ "$now" = "$last" ]; then quiet=$((quiet + 1)); else quiet=0 last=$now; fi
    sleep 1; waited=$((waited + 1))
  done
}
# marker: the filter of a crossed-context marker: the trace id, the kind and the time, nothing else.
marker='(.kind == "TRACE_EVENT_KIND_CROSSED_CONTEXT") and ((keys - ["trace_id", "kind", "round"]) == [])
  and (((.round // {}) | keys) - ["timestamp_ms"] == [])'

# A fresh question after restart proves the answer came from stored context.
personal_context() {
  restart_ready
  local t=${tenants[0]} ns platform user subject="" dir question session pod uid waited=0
  local -A facts=()
  ns=$(tns "$t")
  platform=$("$here/deploy/namespaces.sh" platform) || die "no platform namespace"
  dir=$(mktemp -d "$home/personal.XXXXXX") || die "no fixture directory"
  question="What is my sailboat's registration code? Answer with just the code."
  for user in personal-a personal-b; do
    step keygen --tenant "/tenants/$t" --user "$user"
    step tenant cred --replace "/tenants/$t" "$user"
    step login --as "$user"
    jq -e --arg tid "$(tid "$t")" --arg previous "$subject" \
      '.tid == $tid and (.subject | length) > 0 and .subject != $previous' <<<"$out" >/dev/null ||
      die "expected distinct signed-in users of the same tenant"
    subject=$(jq -r .subject <<<"$out")
    facts[$user]=$(openssl rand -hex 8) || die "fixture generation failed"
    printf 'My sailboat registration code is %s.\n' "${facts[$user]}" >"$dir/boat.md" || die "fixture write failed"
    call context push --as "$user" "$dir" || die "personal context upload failed"
  done
  for user in personal-a personal-b; do
    seatrials ask --as "$user" "$question" >"$dir/answer" 2>"$dir/session" || die "question failed"
    jq -e --arg fact "${facts[$user]}" '.answer == $fact' "$dir/answer" >/dev/null || die "wrong personal answer"
  done
  session=$(awk '/^session: / {print $2}' "$dir/session")
  [ -n "$session" ] || die "missing session"
  if seatrials ask --as personal-a --session "$session" "$question" >"$dir/answer" 2>/dev/null; then
    die "another user's session was accessible"
  fi
  jq -e '.error | contains("code = NotFound ")' "$dir/answer" >/dev/null || die "expected session NotFound"
  pod=$(personal_pod "$ns" "$t") || die "expected one ready Doppelganger pod"
  uid=${pod#* }
  restart_pods doppelganger/personal-context "$platform" "$ns" "${pod%% *}"
  until pod=$(personal_pod "$ns" "$t") && [ "${pod#* }" != "$uid" ]; do
    waited=$((waited + 5))
    [ "$waited" -lt "${E2E_RESTART_WAIT:-300}" ] || die "Doppelganger did not restart"
    sleep 5
  done
  for user in personal-a personal-b; do
    call ask --as "$user" "$question" || die "question after restart failed"
    tail -n1 <<<"$out" | jq -e --arg fact "${facts[$user]}" '.answer == $fact' >/dev/null ||
      die "wrong personal answer after restart"
  done
  rm -rf "$dir"
}

personal_pod() {
  kubectl get pods -n "$1" -o json | jq -er --arg account "doppelganger-$2" '
    [.items[] | select(.spec.serviceAccountName == $account and .metadata.deletionTimestamp == null
      and any(.status.conditions[]?; .type == "Ready" and .status == "True"))]
    | select(length == 1) | .[0].metadata | .name + " " + .uid'
}

# Check issuance independently of watch authorization. A missing method or
# a transport failure does not establish that the fleet disabled issuance.
trace_disabled() {
  pairs >/dev/null
  local t=${tenants[0]} f=$home/e2e-trace-disabled.token
  if call trace start --as "e2e-$t" --token-file "$f"; then
    rm -f "$f"
    die "trace token issued"
  fi
  rm -f "$f"
  jq -e '.error == "rpc error: code = PermissionDenied desc = tracing is disabled for this fleet"' <<<"$out" >/dev/null ||
    die "expected PermissionDenied for disabled tracing"

  # An ordinary request still works. A valid synthetic field 200 must fail
  # for the fleet policy, even though it needs no kernel-issued token.
  dir=$(mktemp -d "$home/trace-disabled.XXXXXX") || die "no fixture directory"
  trap 'rm -r "$dir"' EXIT
  printf '{}' > "$dir/rest.req"
  rest_body /oauth/Auth/ListProviders "$dir/rest.req" && [ "$code" = 200 ] ||
    die "untraced ListProviders failed"
  printf '{"traceId":"paJayzqos0_8ZJp_FJp3rg"}' > "$dir/rest.req"
  rest_body /oauth/Auth/ListProviders "$dir/rest.req" && [ "$code" = 403 ] &&
    jq -e '.code == 7 and .error == "tracing is disabled for this fleet"' "$dir/rest.body" >/dev/null ||
    die "expected disabled gateway to refuse a valid trace ID"
}

trace_denied() { trace_ready denied; }

# trace_ready: the pairs; kernel mints the first tenant's pair a trace token
# (kernel.UserMint/MintTraceToken, kernel#113); and eventbus lets that pair
# watch it (TraceSession/SubscribeTrace on a trace token, eventbus#63, which asks
# kernel's Mint/AuthorizeTraceWatch whether the watcher holds a trace role).
trace_ready() {
  pairs >/dev/null
  local t=${tenants[0]} f=$home/e2e-trace-ready.token code
  call trace start --as "e2e-$t" --token-file "$f" ||
    { rm -f "$f"; die "kernel mints e2e-$t no trace token (kernel.UserMint/MintTraceToken, kernel#113): $(why)"; }
  call trace watch --as "e2e-$t" --token-file "$f" --until 1 --timeout "${E2E_TRACE_WAIT:-30}s" && {
    rm -f "$f"
    [ "${1:-}" != denied ] || die "trace watch allowed"
    return 0
  }
  rm -f "$f"
  code=$(jq -r 'select(has("ended")) | .code // empty' <<<"$out" 2>/dev/null | tail -n1)
  if [ "${1:-}" = denied ]; then
    [ "$code" = PermissionDenied ] || die "expected PermissionDenied from trace watch"
    return 0
  fi
  case $code in
    PermissionDenied) die "e2e-$t may not watch its own trace: kernel grants it no trace role (kernel#113's trace_roles: a requester watches its own trace only with requester_may_watch, off by default, and seatrials runs no Skipper): $(why)" ;;
    Unavailable) die "eventbus refuses the watch, Unavailable: it asks kernel's Mint/AuthorizeTraceWatch, which its kernel client does not have yet (eventbus#63): $(why)" ;;
    *) die "trace watch as e2e-$t of its own trace: $(why)" ;;
  esac
}

# rest PATH QUERYFILE BODY: an HTTP POST of BODY to the gateway's REST route
# PATH, ?trace_id= the content of QUERYFILE (curl reads the URL from its
# config on stdin and the body from a file: neither is in an argument), its
# status in $code and its answer in $dir/rest.body.
rest() {
  printf '%s' "$3" > "$dir/rest.req"
  rest_body "$1?trace_id=$(cat "$2")" "$dir/rest.req" ||
    die "POST $1?trace_id=...: $code"
}
# rest_body PATH BODYFILE: POST BODYFILE to PATH as given, adding no query parameter.
rest_body() {
  local host=${SEATRIALS_HOST:-seatrials.tacplus.dev}
  code=$(printf 'url = "https://%s%s"\n' "$host" "$1" |
    curl -sS -K - -o "$dir/rest.body" -w '%{http_code}' -X POST -H 'Content-Type: application/json' --data "@$2" 2>&1)
}
# refused400 WHAT FILE...: the REST answer is 400 naming trace_id, and repeats nothing any FILE holds.
refused400() {
  local what=$1 f; shift
  [ "$code" = 400 ] || die "$what: HTTP $code, not 400: $(cut -c1-300 "$dir/rest.body")"
  grep -q trace_id "$dir/rest.body" || die "$what: refused 400, but the refusal does not name trace_id: $(cut -c1-300 "$dir/rest.body")"
  for f; do
    ! grep -qF -f "$f" "$dir/rest.body" || die "$what: the refusal repeats the value it was given"
  done
}

# trace_two_terminal: two terminals, as the first tenant's and the second's
# pairs. Each starts its own trace and watches it (its first event names the
# trace, alone). The first tenant's ping to its tenantecho, its trace attached
# (field 200, --trace-token-file), shows on its watch as the gateway's, kernel's
# and then tenantecho's events in that order, each of its tenant whole, or
# a crossed-context marker; with the test IdP's seeds in the job, a sign-in
# through oauth with ?trace_id= (testidp.py) shows on it too. The same ping on
# the second tenant's trace shows on the second's watch as crossed-context
# markers only, and the second's pair may not watch the first's trace. At the
# gateway's REST leg, a ?trace_id= that is no trace token, and one naming another
# trace than the body's field 200, are refused 400, repeating neither value. A
# malformed field 200 alone is refused 400 naming trace_id and the reason (wrong
# length, invalid character or low entropy), without repeating the value. A valid
# query token is taken, and the gateway's log holds neither a token nor its id.
trace_two_terminal() {
  trace_ready
  [ "${#tenants[@]}" -ge 2 ] || die "operator.yaml names one tenant: no second terminal"
  local a=${tenants[0]} b=${tenants[1]} t tr n f platform log i realm login order g k q r
  local value reason what
  dir=$home/e2e-trace
  rm -rf "$dir"; mkdir -m 700 "$dir"
  trap 'kill $(jobs -p) 2>/dev/null; rm -rf "$dir"' EXIT
  for t in "$a" "$b"; do
    step trace start --as "e2e-$t" --token-file "$dir/$t.token"
    [ "$(jq -r .scope <<<"$out")" = "$(tid "$t")" ] || die "trace start as e2e-$t: a token of scope $(jq -r .scope <<<"$out"), not $t's tid $(tid "$t")"
    jq -j .trace_id <<<"$out" > "$dir/$t.id"
    say "trace start as e2e-$t: trace $(fp "$(cat "$dir/$t.id")"), scope $(tid "$t"), its token expiring in $(($(jq -r .exp <<<"$out") - $(date +%s)))s"
  done
  ! cmp -s "$dir/$a.id" "$dir/$b.id" || die "trace start gave e2e-$a and e2e-$b the same trace"
  for t in "$a" "$b"; do
    seatrials trace watch --as "e2e-$t" --token-file "$dir/$t.token" --timeout 600s > "$dir/$t.watch" 2>&1 &
  done
  for t in "$a" "$b"; do
    tr=$(cat "$dir/$t.id")
    until_more "$dir/$t.watch" 0 ||
      die "trace watch as e2e-$t: no first event after ${E2E_TRACE_WAIT:-30}s: $(ended "$dir/$t.watch" | jq -r '.error // .ended')"
    complete "$dir/$t.watch" | head -n1 | jq -e --rawfile id "$dir/$t.id" '. == {trace_id: $id}' >/dev/null ||
      die "trace watch as e2e-$t: its first event is not its trace's id alone:"$'\n'"$(complete "$dir/$t.watch" | head -n1 | hops)"
    say "trace watch as e2e-$t: its first event names trace $(fp "$tr"), alone"
  done

  # The traced ping: from the gateway, through kernel (the token exchange the client makes for it), to tenantecho.
  n=$(events "$dir/$a.watch")
  routed tenantecho "$a" --trace-token-file "$dir/$a.token" ping --as "e2e-$a" --tenant "$(tid "$a")" "e2e trace $id"
  served "$a" || die "the traced ping as e2e-$a: served by $(jq -r '.served_by // "nobody"' <<<"$out"), not $a's instance"
  until_seen "$dir/$a.watch" 'select(.round.service == "tenantecho" and .kind == "TRACE_EVENT_KIND_INTERNAL_RESPONSE")' ||
    die "trace watch as e2e-$a: no tenantecho response ${E2E_TRACE_WAIT:-30}s after the traced ping; its events:"$'\n'"$(complete "$dir/$a.watch" | hops)"
  settle "$dir/$a.watch"
  complete "$dir/$a.watch" | jq -c 'select(has("ended") | not)' | tail -n +$((n + 1)) > "$dir/ping"
  trace_hops "$dir/ping" "$a" "the traced ping"
  # trace_hops checked each hop's tenant; the order of the services:
  order=$(jq -rs --arg tid "$(tid "$a")" '
    def at(f): (to_entries | map(select(.value | f)) | first | .key) // -1;
    [at(.round.service == "gateway" and .tid == $tid), at(.round.service == "kernel" and .tid == $tid),
     at(.round.service == "tenantecho" and .kind == "TRACE_EVENT_KIND_INTERNAL_REQUEST"),
     at(.round.service == "tenantecho" and .kind == "TRACE_EVENT_KIND_INTERNAL_RESPONSE")] | map(. + 1) | join(" ")' "$dir/ping")
  read -r g k q r <<<"$order"
  [ "$g" -gt 0 ] || die "trace watch as e2e-$a: no event of the gateway's with $a's tid for the traced ping (the gateway publishes none yet, gateway PROPOSALS \"The gateway's own trace events go nowhere\"; or its hop carries no tenant, and a tenant's watch sees it as a marker); the ping's events:"$'\n'"$(hops < "$dir/ping")"
  [ "$k" -gt 0 ] || die "trace watch as e2e-$a: no event of kernel's with $a's tid for the traced ping (the token exchange it makes); the ping's events:"$'\n'"$(hops < "$dir/ping")"
  [ "$g" -lt "$k" ] && [ "$k" -lt "$q" ] && [ "$q" -lt "$r" ] ||
    die "trace watch as e2e-$a: the traced ping's events are not gateway, kernel, tenantecho's request, its response, in order (#$g, #$k, #$q, #$r):"$'\n'"$(hops < "$dir/ping")"
  say "trace watch as e2e-$a: the traced ping's events in order, gateway (#$g), kernel (#$k), tenantecho's request (#$q) and response (#$r), each with $a's tid ($(tid "$a")), $(jq -s "map(select($marker)) | length" "$dir/ping") crossed-context markers"

  # A sign-in through oauth with ?trace_id= (the test IdP's user of the first tenant's realm), when the job has its seeds.
  read -r realm login <<<"${E2E_TRACE_LOGIN:-google ada@alpha.test}"
  if [ -n "${TEST_IDP_SEED:-}" ] && [ -n "${TEST_IDP_CLIENT_SEED:-}" ]; then
    n=$(events "$dir/$a.watch")
    TACPLUS_TRACE_TOKEN_FILE=$dir/$a.token python3 "$here/test-idp/testidp.py" tacplus "${SEATRIALS_HOST:-seatrials.tacplus.dev}" \
      "https://idp.test.tacplus.dev:8443/realms/$realm" <(yq -o=json . "$here/test-idp/realms/$realm.yaml") "$login" > "$dir/login.out" 2>&1 ||
      die "the sign-in of $login with ?trace_id= failed: $(tail -n3 "$dir/login.out")"
    until_more "$dir/$a.watch" "$n" ||
      die "trace watch as e2e-$a: no event ${E2E_TRACE_WAIT:-30}s after $login signed in with ?trace_id="
    settle "$dir/$a.watch"
    complete "$dir/$a.watch" | jq -c 'select(has("ended") | not)' | tail -n +$((n + 1)) > "$dir/login"
    trace_hops "$dir/login" "$a" "the sign-in with ?trace_id="
    say "trace watch as e2e-$a: $login's sign-in with ?trace_id= gave $(jq -s length "$dir/login") events ($(jq -rs 'map(.round.service // empty) | unique | join(", ") | if . == "" then "no service named" else . end' "$dir/login"); $(jq -s "map(select($marker)) | length" "$dir/login") crossed-context markers, hops in no tenant)"
  else
    say "the sign-in with ?trace_id=: not run, the test IdP's seeds are not in this job (TEST_IDP_SEED, TEST_IDP_CLIENT_SEED)"
  fi

  # Another tenant's trace: the first tenant's ping attached to the second's shows there only as markers.
  n=$(events "$dir/$b.watch")
  routed tenantecho "$a" --trace-token-file "$dir/$b.token" ping --as "e2e-$a" --tenant "$(tid "$a")" "e2e trace on $b's trace $id"
  until_more "$dir/$b.watch" "$n" || true
  settle "$dir/$b.watch"
  complete "$dir/$b.watch" | jq -c 'select(has("ended") | not)' | tail -n +2 > "$dir/foreign"
  jq -se --rawfile id "$dir/$b.id" "all(.trace_id == \$id and $marker)" "$dir/foreign" >/dev/null ||
    die "trace watch as e2e-$b: e2e-$a's ping on $b's trace shows there as more than crossed-context markers:"$'\n'"$(hops < "$dir/foreign")"
  say "trace watch as e2e-$b: e2e-$a's ping on $b's trace shows only as $(jq -s length "$dir/foreign") crossed-context markers (the trace id, the kind, the time), nothing of $a's whole"
  if call trace watch --as "e2e-$b" --token-file "$dir/$a.token" --until 1 --timeout "${E2E_TRACE_WAIT:-30}s"; then
    die "trace watch as e2e-$b of $a's trace: allowed (its events: $(hops <<<"$out" | wc -l)), not refused"
  fi
  [ "$(jq -r 'select(has("ended")) | .code' <<<"$out" 2>/dev/null)" = PermissionDenied ] ||
    die "trace watch as e2e-$b of $a's trace: failed, but not refused PermissionDenied: $(why)"
  say "trace watch as e2e-$b of $a's trace: refused (PermissionDenied)"

  # The gateway's REST leg: ?trace_id= refused when it is no token, or names another trace than the body.
  printf 'not-a-trace-token' > "$dir/malformed"
  rest /oauth/Auth/ListProviders "$dir/malformed" '{}'
  refused400 "POST /oauth/Auth/ListProviders?trace_id=not-a-trace-token" "$dir/malformed"
  say "POST /oauth/Auth/ListProviders?trace_id=not-a-trace-token: refused 400, naming trace_id, the value not repeated"
  # Field 200 alone: the malformed ids from tacplus's cross-test/fixtures/trace_id_vectors.json.
  while IFS='|' read -r value reason; do
    what="POST /oauth/Auth/ListProviders, the body's traceId of $reason"
    printf '%s' "$value" > "$dir/malformed"
    printf '{"traceId":"%s"}' "$value" > "$dir/rest.req"
    rest_body /oauth/Auth/ListProviders "$dir/rest.req" || die "$what: $code"
    refused400 "$what" "$dir/malformed"
    grep -qF "$reason" "$dir/rest.body" || die "$what: refused 400, but the refusal does not name \"$reason\": $(cut -c1-300 "$dir/rest.body")"
    say "$what: refused 400, naming trace_id and \"$reason\", the value not repeated"
  done <<'EOF'
Zk3-_q9TmW0xR7vB2nL8c|wrong length
Zk3+_q9TmW0xR7vB2nL8cY|invalid character
AAAAAAAAAAAAAAAAAAAAAA|low entropy
EOF
  rest /oauth/Auth/Authorize "$dir/$a.token" "{\"provider_index\":0,\"callback_url\":\"https://${SEATRIALS_HOST:-seatrials.tacplus.dev}/\",\"traceId\":\"$(cat "$dir/$b.id")\"}"
  refused400 "POST /oauth/Auth/Authorize?trace_id=<$a's token> with $b's trace id in the body" "$dir/$a.token" "$dir/$a.id" "$dir/$b.id"
  say "POST /oauth/Auth/Authorize?trace_id=<$a's token>, the body naming $b's trace: refused 400, naming trace_id, neither value repeated"
  rest /oauth/Auth/ListProviders "$dir/$a.token" '{}'
  [ "$code" = 200 ] || die "POST /oauth/Auth/ListProviders?trace_id=<$a's token>: HTTP $code, not 200: $(cut -c1-300 "$dir/rest.body")"
  say "POST /oauth/Auth/ListProviders?trace_id=<$a's token>: answered 200"

  # Neither a token nor a trace id in the gateway's log.
  for f in "$dir/$a.token" "$dir/$b.token" "$dir/$a.id" "$dir/$b.id"; do printf '%s\n' "$(cat "$f")"; done > "$dir/needles"
  if platform=$("$here/deploy/namespaces.sh" platform); then
    for ((i = 0; i < $(yq '.topology.gateway_nodes // 1' "$op"); i++)); do
      if log=$(kubectl logs -n "$platform" "deployment/gateway$i" --since=15m 2>&1); then
        ! grep -qF -f "$dir/needles" <<<"$log" || die "gateway$i's log holds a trace token or a trace id of this run"
        say "gateway$i's log (15 minutes): no trace token and no trace id of this run in it"
      else
        say "gateway$i's log: not read ($(head -n1 <<<"$log" | cut -c1-200)), so not checked"
      fi
    done
  fi

  # Each watch kept to its own trace, then both are stopped.
  kill -TERM $(jobs -p) 2>/dev/null; wait
  for t in "$a" "$b"; do
    complete "$dir/$t.watch" | jq -se --rawfile id "$dir/$t.id" 'map(select(has("ended") | not)) | all(.trace_id == $id)' >/dev/null ||
      die "trace watch as e2e-$t: an event of another trace than its own"
  done
  say "each watch saw its own trace only"
}

# trace_hops FILE T WHAT: each event of FILE names the trace of tenant T's
# watch and is T's whole (its tid) or a crossed-context marker; one of another
# tenant's ends the item, naming it.
trace_hops() {
  local bad
  bad=$(jq -c --arg tid "$(tid "$2")" --rawfile id "$dir/$2.id" "select((.trace_id != \$id) or ((.tid // \"\") != \$tid and ($marker | not)))" "$1")
  [ -z "$bad" ] || die "trace watch as e2e-$2: $3 shows an event of another trace, or another tenant's whole:"$'\n'"$(hops <<<"$bad")"
}

# trace_expiry_ready: trace_ready, and a trace token that expires soon enough
# for the item to wait for it (E2E_TRACE_EXPIRY_MAX, 480s, under E2E_TIMEOUT's 600s).
trace_expiry_ready() {
  trace_ready
  local t=${tenants[0]} f=$home/e2e-trace-expiry.token in
  step trace start --as "e2e-$t" --token-file "$f"; rm -f "$f"
  in=$(($(jq -r .exp <<<"$out") - $(date +%s)))
  [ "$in" -le "${E2E_TRACE_EXPIRY_MAX:-480}" ] ||
    die "kernel's trace tokens expire ${in}s after they are minted (kernel#113: exp is iat + 3600, and no shorter lifetime can be asked for), longer than the item may wait (${E2E_TRACE_EXPIRY_MAX:-480}s): a watch at its token's exp, and one opened after it, cannot be waited for"
}

# trace_expiry: a watch of the first tenant's trace is ended by eventbus at its
# token's exp, not before; a watch opened after it is refused Unauthenticated
# (trace token: expired); so nothing of the trace is reachable after its exp.
trace_expiry() {
  trace_expiry_ready
  local t=${tenants[0]} in end secs
  dir=$home/e2e-trace
  rm -rf "$dir"; mkdir -m 700 "$dir"
  trap 'kill $(jobs -p) 2>/dev/null; rm -rf "$dir"' EXIT
  step trace start --as "e2e-$t" --token-file "$dir/$t.token"
  in=$(($(jq -r .exp <<<"$out") - $(date +%s)))
  seatrials trace watch --as "e2e-$t" --token-file "$dir/$t.token" --timeout "$((in + ${E2E_STREAM_GRACE:-30}))s" > "$dir/$t.watch" 2>&1
  end=$(ended "$dir/$t.watch")
  secs=$(jq -r '.seconds // 0 | floor' <<<"$end" 2>/dev/null)
  case $(jq -r .ended <<<"$end" 2>/dev/null) in
    server) ;;
    timeout) die "trace watch as e2e-$t: still open ${E2E_STREAM_GRACE:-30}s past its token's exp (${in}s): eventbus did not end it" ;;
    *) die "trace watch as e2e-$t: $(jq -r '.error // "no end"' <<<"$end" 2>/dev/null)" ;;
  esac
  [ "$secs" -ge "$((in - 5))" ] || die "trace watch as e2e-$t: ended after ${secs}s, before its token's exp (${in}s): $(jq -r '.code' <<<"$end")"
  say "trace watch as e2e-$t: ended by eventbus after ${secs}s, at its token's exp (${in}s, $(jq -r .code <<<"$end"))"
  if call trace watch --as "e2e-$t" --token-file "$dir/$t.token" --until 1 --timeout "${E2E_TRACE_WAIT:-30}s"; then
    die "trace watch as e2e-$t after its token's exp: allowed, not refused"
  fi
  [ "$(jq -r 'select(has("ended")) | .code' <<<"$out" 2>/dev/null)" = Unauthenticated ] ||
    die "trace watch as e2e-$t after its token's exp: failed, but not refused Unauthenticated: $(why)"
  say "trace watch as e2e-$t after its token's exp: refused, Unauthenticated ($(jq -r 'select(has("ended")) | .message' <<<"$out"))"
}

"${1//-/_}"
