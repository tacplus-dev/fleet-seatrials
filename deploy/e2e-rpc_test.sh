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
# not echo the request, an unlisted tenant, and a kernel that
# loses its tenants or does not come back. Through tenantecho's test surface (tacplus-dev/tenantecho#19), a
# stub record store per tenant: each record item passes on a store that keeps
# its semantics and fails, naming what it read, on one that does not (a record
# lost, a second insert or a stale replace applied, half an Apply, a resumed
# watch repeating or missing a change, two tenants sharing a store, a stream
# left open past its token or ended otherwise, a LOCAL write lost on a Stratum
# restart, a PodFault deploymentproxy refuses or never applies, a cross-tenant
# S2S call answered). The event trace (#132): a stub kernel's trace tokens and
# a stub eventbus's watches, each trace's events a file the traced calls append
# to; each trace check passes on a fleet that keeps a trace to its tenant and
# fails, naming what came, on one that does not (a hop missing or out of order,
# another tenant's watch seeing a hop whole or watching a trace not its own, a
# malformed or mismatched ?trace_id= taken, a malformed body traceId taken or its
# reason missing, a token in the gateway's log, a watch not ended at its token's
# exp). No private key, token or trace id reaches the output.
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
real_sleep=$(command -v sleep)

# The client, flags first as Go's flag package takes them. The kernel is
# $STUB_KERNEL: a tenant is a directory (its tid in .tid). A credential is $SEATRIALS_HOME/NAME.cred.json. The tids are operator.yaml's.
# STUB_FAIL names a command that fails ("tenant cred"); STUB_CROSS=1 answers a
# ping to another tenant, from that tenant; STUB_MISROUTE=1 serves every ping
# from alpha; STUB_OTHER_ERROR=1 refuses a cross-tenant ping as Unavailable;
# STUB_PIGEON is the pigeon's result (default: the request, as echo.ping answers); STUB_UNLISTED=1 lists nothing;
# $STUB_KERNEL/.down refuses every call;
# STUB_UNAVAILABLE=1 fails every ping, pingpigeon, record call and pingpeer as
# the gateway does when it cannot reach the tenant's instance (#99).
#
# tenantecho's test surface: each tenant's record store is $STUB_KERNEL/records/T
# (LEVEL/KEY holds REVISION, VALUE and OWNER; LEVEL.log the changes), the
# revisions one counter. A level other than memory or local is refused before
# any call, as the client refuses it. STUB_RECORDS_LOSE=1 finds no record;
# STUB_INSERT_OVERWRITES=1 lets a second insert overwrite; STUB_REPLACE_STALE=1
# applies a replace on any revision; STUB_APPLY_PARTIAL=1 writes a refused
# Apply's ops before the refused one; STUB_WATCH_REPEAT=1 resumes a watch at its
# revision, not after it; STUB_WATCH_MISS=REV drops the first change of a watch from REV;
# STUB_SHARED_STORE=1 gives the tenants one store. A watch with --ttl is ended
# Unauthenticated when its token expires; STUB_STREAM=open leaves it open,
# early ends it 3 s in, other ends it Internal. A pingpeer to another tenant is
# PermissionDenied (7) unless STUB_PEER_CROSS=1 answers it; one to its own
# tenant answers unless STUB_PEER_OWN_REFUSED=1.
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
# The event trace. A token is $STUB_KERNEL/trace/tokens/TOKEN: its trace id,
# scope (a tid), requester (a credential) and exp; a trace's events are
# $STUB_KERNEL/trace/ID.events. Trace ids are tacplus's vectors
# (cross-test/fixtures/trace_id_vectors.json), drawn in turn. STUB_TRACE_NO_MINT=1:
# kernel has no MintTraceToken; STUB_TRACE_TTL: a token's lifetime (3600);
# STUB_TRACE_UNAVAILABLE=1: eventbus refuses every watch Unavailable;
# STUB_TRACE_NO_ROLE=1: kernel grants no watch; STUB_TRACE_ANY_WATCHER=1: any
# pair may watch any trace; STUB_TRACE_LEAK=1: a watch shows every hop whole;
# STUB_TRACE_NO_END=1: a watch outlives its token. A traced ping's hops:
# gateway, kernel (the token exchange), tenantecho, each with the caller's tid;
# STUB_TRACE_GATEWAY=none publishes no gateway hop, =notenant one with no tid;
# STUB_TRACE_ORDER=tenantecho-first puts tenantecho's before kernel's.
traced=""
if [ "${1:-}" = --trace-token-file ]; then
  traced=$(cat "$2") && [ -f "$STUB_KERNEL/trace/tokens/$traced" ] || err "trace token file $2: not a trace token"; shift 2
fi
hop() { # hop TRACE SERVICE KIND TID: an event of the trace
  jq -cn --arg id "$1" --arg s "$2" --arg k "TRACE_EVENT_KIND_$3" --arg tid "$4" --argjson ms "$(date +%s%3N)" \
    '{trace_id: $id, round: {service: $s, timestamp_ms: $ms}, kind: $k} + (if $tid == "" then {} else {tid: $tid, peer: "/tenants/\($tid)/x"} end)
     + (if $s == "tenantecho" then {rpc: {tenantecho: "TENANTECHO_RPCS_PING"}} else {} end)' >> "$STUB_KERNEL/trace/$1.events"
}
traced_ping() { # traced_ping TID: the hops of a ping as tenant TID on the attached trace
  [ -n "$traced" ] || return 0
  local id gtid=$1; read -r id _ < "$STUB_KERNEL/trace/tokens/$traced"
  [ "${STUB_TRACE_GATEWAY:-}" != notenant ] || gtid=""
  [ "${STUB_TRACE_GATEWAY:-}" = none ] || hop "$id" gateway EXTERNAL_REQUEST "$gtid"
  if [ "${STUB_TRACE_ORDER:-}" = tenantecho-first ]; then
    hop "$id" tenantecho INTERNAL_REQUEST "$1"; hop "$id" tenantecho INTERNAL_RESPONSE "$1"
    hop "$id" kernel INTERNAL_REQUEST "$1"; hop "$id" kernel INTERNAL_RESPONSE "$1"
  else
    hop "$id" kernel INTERNAL_REQUEST "$1"; hop "$id" kernel INTERNAL_RESPONSE "$1"
    hop "$id" tenantecho INTERNAL_REQUEST "$1"; hop "$id" tenantecho INTERNAL_RESPONSE "$1"
  fi
  [ "${STUB_TRACE_GATEWAY:-}" = none ] || hop "$id" gateway EXTERNAL_RESPONSE "$gtid"
}
if [ "$1" = trace ]; then
  cmd=$2; shift 2
  as="" file="" until="" timeout=60
  while [[ "${1:-}" == --* ]]; do
    case $1 in --as) as=$2 ;; --token-file) file=$2 ;; --until) until=$2 ;; --timeout) timeout=${2%s} ;; *) err "unexpected flag $1" ;; esac; shift 2
  done
  caller=$(tenantof "$as") || exit 1; mytid=$(tidof "${caller#/tenants/}")
  mkdir -p "$STUB_KERNEL/trace/tokens"
  case $cmd in
    start)
      [ -z "${STUB_TRACE_MINT_DOWN:-}" ] || err "rpc error: code = Unavailable desc = kernel unavailable"
      [ -z "${STUB_TRACE_OTHER_DENIAL:-}" ] || err "rpc error: code = PermissionDenied desc = unexpected scope"
      [ -z "${STUB_TRACE_DISABLED:-}" ] || err "rpc error: code = PermissionDenied desc = tracing is disabled for this fleet"
      [ -z "${STUB_TRACE_NO_MINT:-}" ] || err "rpc error: code = Unimplemented desc = unknown method MintTraceToken for service kernel.UserMint"
      ids=(paJayzqos0_8ZJp_FJp3rg Jp7xiQADgGIzqqKs6SJV9g nO0bQFINYxpW6itbcBpIaw Zk3-_q9TmW0xR7vB2nL8cY q9Zx_3LmP0Zq_x9mL3P0qZ ABCDEFGHIJKq9Zx_3mP0wT)
      n=$(( $(cat "$STUB_KERNEL/trace/.n" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$STUB_KERNEL/trace/.n"
      id=${ids[n % 6]} tok=TRACE-TOKEN-OF-$as-$n exp=$(( $(date +%s) + ${STUB_TRACE_TTL:-3600} ))
      echo "$id $mytid $as $exp" > "$STUB_KERNEL/trace/tokens/$tok"; touch "$STUB_KERNEL/trace/$id.events"
      echo "$tok" > "$file"
      jq -cn --arg id "$id" --arg s "$mytid" --argjson e "$exp" --arg f "$file" '{trace_id: $id, scope: $s, exp: $e, token_file: $f}' ;;
    watch)
      end() { jq -cn --arg e "$1" --arg c "${2:-}" --arg m "${3:-}" --argjson n "$n" --argjson s "$(($(date +%s) - opened))" '{ended: $e, events: $n, seconds: $s}
        + (if $c == "" then {} else {code: $c} end) + (if $m == "" then {} else {message: $m, error: "rpc error: code = \($c) desc = \($m)"} end)'; }
      n=0 opened=$(date +%s)
      [ -z "${STUB_TRACE_UNAVAILABLE:-}" ] || { end server Unavailable "kernel not available"; exit 1; }
      read -r id scope requester exp < "$STUB_KERNEL/trace/tokens/$(cat "$file")"
      [ "$(date +%s)" -lt "$exp" ] || { end server Unauthenticated "trace token: expired"; exit 1; }
      { [ "$requester" = "$as" ] || [ -n "${STUB_TRACE_ANY_WATCHER:-}" ]; } && [ -z "${STUB_TRACE_NO_ROLE:-}" ] ||
        { end server PermissionDenied "no trace role covers the token's scope"; exit 1; }
      trap 'end stopped; exit 0' TERM
      jq -cn --arg id "$id" '{trace_id: $id}'; n=1
      [ "$until" != 1 ] || { end until; exit 0; }
      seen=0
      while :; do
        mapfile -t batch < <(tail -n +$((seen + 1)) "$STUB_KERNEL/trace/$id.events")
        if [ "${#batch[@]}" -gt 0 ]; then
          seen=$((seen + ${#batch[@]})) n=$((n + ${#batch[@]}))
          printf '%s\n' "${batch[@]}" | jq -c --arg scope "$scope" --arg leak "${STUB_TRACE_LEAK:-}" \
            'if (.tid // "") == $scope or $leak != "" then . else {trace_id, kind: "TRACE_EVENT_KIND_CROSSED_CONTEXT", round: {timestamp_ms: .round.timestamp_ms}} end'
        fi
        [ "$(date +%s)" -lt "$exp" ] || [ -n "${STUB_TRACE_NO_END:-}" ] || { end server OK; exit 0; }
        [ "$(($(date +%s) - opened))" -lt "$timeout" ] || { end timeout DeadlineExceeded; exit 0; }
        "$REAL_SLEEP" 0.05
      done ;;
    *) err "unexpected seatrials trace $cmd" ;;
  esac
  exit 0
fi
if [ "$1" = record ] || [ "$1" = pingpeer ]; then
  cmd=$1; [ "$1" != record ] || { cmd="record $2"; shift; }; shift
  as="" tenant="" level=memory from=0 until="" ttl=0 revision=0 timeout=60
  while [[ "${1:-}" == --* ]]; do
    case $1 in
      --as) as=$2 ;; --tenant) tenant=$2 ;; --level) level=$2 ;; --from) from=$2 ;; --until) until=$2 ;;
      --ttl) ttl=$2 ;; --revision) revision=$2 ;; --timeout) timeout=${2%s} ;; *) err "unexpected flag $1" ;;
    esac; shift 2
  done
  caller=$(tenantof "$as") || exit 1
  target=$(nameof "$tenant"); [ -n "$target" ] || err "rpc error: code = InvalidArgument desc = no tenant $tenant"
  [ -z "${STUB_UNAVAILABLE:-}" ] || err "rpc error: code = Unavailable desc = backend unavailable: transport error"
  [ "/tenants/$target" = "$caller" ] || err "rpc error: code = PermissionDenied desc = not a member of $target"
  store=$STUB_KERNEL/records/$target; [ -z "${STUB_SHARED_STORE:-}" ] || store=$STUB_KERNEL/records/shared
  owner=spiffe://tacplus.dev/tenants/$target/services/tenantecho
  [ "${cmd%% *}" != record ] || case $level in memory | local) ;; *) err "level \"$level\" is not memory or local" ;; esac
  mkdir -p "$store/memory" "$store/local"
  # write LEVEL KEY VALUE: the row written, its revision printed.
  write() {
    local r kind=ADD
    r=$(( $(cat "$STUB_KERNEL/records/.rev" 2>/dev/null || echo 100) + 1 )); echo "$r" > "$STUB_KERNEL/records/.rev"
    [ ! -f "$store/$1/$2" ] || kind=MODIFY
    printf '%s\t%s\t%s\n' "$r" "$3" "$owner" > "$store/$1/$2"
    printf '%s\t%s\t%s\t%s\n' "$r" "$kind" "$2" "$3" >> "$store/$1.log"
    echo "$r"
  }
  rev() { cut -f1 "$store/$1/$2"; }
  # written LEVEL KEY VALUE: write's answer, its refusal as is.
  written() { local r; r=$(write "$@") || { echo "$r"; exit 1; }; printf '{"revision":"%s"}\n' "$r"; }
  # check VERB LEVEL KEY REVISION: VERB's refusal of KEY, if any.
  check() {
    case $1 in
      insert-if-absent) [ ! -f "$store/$2/$3" ] || [ -n "${STUB_INSERT_OVERWRITES:-}" ] ||
        err "rpc error: code = AlreadyExists desc = $3 exists" ;;
      replace-if-unchanged)
        [ -f "$store/$2/$3" ] || err "rpc error: code = NotFound desc = no $3"
        [ "$(rev "$2" "$3")" = "$4" ] || [ -n "${STUB_REPLACE_STALE:-}" ] ||
          err "rpc error: code = Aborted desc = $3 is at revision $(rev "$2" "$3"), not $4" ;;
    esac
  }
  case $cmd in
    "record put") written "$level" "$1" "$2" ;;
    "record insert-if-absent") check insert-if-absent "$level" "$1"; written "$level" "$1" "$2" ;;
    "record replace-if-unchanged") check replace-if-unchanged "$level" "$1" "$revision"; written "$level" "$1" "$2" ;;
    "record get")
      if [ -f "$store/$level/$1" ] && [ -z "${STUB_RECORDS_LOSE:-}" ]; then
        IFS=$'\t' read -r r v o < "$store/$level/$1"
        jq -cn --arg v "$v" --arg r "$r" --arg o "$o" '{found: true, value: $v, revision: $r, owner: $o}'
      else echo '{"found":false,"value":"","revision":"0","owner":""}'; fi ;;
    "record apply")
      revs=() i=0
      for opspec; do
        verb=${opspec%%:*} rest=${opspec#*:} lvl=${rest%%:*} kv=${rest#*:} k=${kv%%=*} v=${kv#*=} r=""
        [ "$verb" != replace-if-unchanged ] || { r=${v##*@} v=${v%@*}; }
        ( check "$verb" "$lvl" "$k" "$r" ) > "$STUB_KERNEL/apply.err" || {
          if [ -n "${STUB_APPLY_PARTIAL:-}" ]; then
            for done_op in "${@:1:i}"; do rest=${done_op#*:}; kv=${rest#*:}; write "${rest%%:*}" "${kv%%=*}" "${kv#*=}" > /dev/null; done
          fi
          cat "$STUB_KERNEL/apply.err"; exit 1; }
        i=$((i + 1))
      done
      for opspec; do
        rest=${opspec#*:} lvl=${rest%%:*} kv=${rest#*:} v=${kv#*=}
        [ "${opspec%%:*}" != replace-if-unchanged ] || v=${v%@*}
        r=$(write "$lvl" "${kv%%=*}" "$v") || { echo "$r"; exit 1; }; revs+=("$r")
      done
      printf '%s\n' "${revs[@]}" | jq -R . | jq -sc '{revisions: .}' ;;
    "record watch")
      changes=$(awk -F'\t' -v from="$from" -v rep="${STUB_WATCH_REPEAT:-}" '$1 > from || (rep != "" && $1 == from)' "$store/$level.log" 2>/dev/null)
      [ "${STUB_WATCH_MISS:-}" != "$from" ] || changes=$(tail -n +2 <<<"$changes")
      if [ -n "$until" ] && awk -F'\t' -v k="$until" '$3 == k {f = 1} END {exit !f}' <<<"$changes"; then
        changes=$(awk -F'\t' -v k="$until" '{print} $3 == k {exit}' <<<"$changes"); ended=until
      else ended=none; fi
      json=$(grep . <<<"$changes" | jq -R 'split("\t") | {kind: "RECORD_CHANGE_KIND_\(.[1])", key: .[2], value: .[3], revision: .[0]}' | jq -sc .)
      if [ "$ended" = until ]; then jq -cn --argjson c "$json" '{changes: $c, ended: "until", seconds: 0.2}'; exit 0; fi
      if [ "$ttl" = 0 ] || [ "${STUB_STREAM:-}" = open ]; then
        jq -cn --argjson c "$json" --argjson s "$timeout" --argjson t "$ttl" \
          '{changes: $c, ended: "timeout", code: "DeadlineExceeded", seconds: $s, error: "the stream was still open after \($s)s"}
           + (if $t > 0 then {token_expires_in: ($t - 0.4)} else {} end)'
      else
        case ${STUB_STREAM:-} in
          early) code=Unauthenticated secs=3 ;; other) code=Internal secs=$((ttl / 2)) ;; *) code=Unauthenticated secs=$((ttl + 1)) ;;
        esac
        jq -cn --argjson c "$json" --argjson s "$secs" --argjson t "$ttl" --arg code "$code" \
          '{changes: $c, ended: "server", code: $code, message: "token expired", seconds: ($s + 0.3), token_expires_in: ($t - 0.4),
            error: "rpc error: code = \($code) desc = token expired"}'
      fi
      exit 1 ;;
    pingpeer)
      peer=$(nameof "$1")
      if [ "$peer" != "$target" ] && [ -z "${STUB_PEER_CROSS:-}" ]; then
        jq -cn --arg c "$owner" --arg own "$tenant" --arg p "$1" '{code: 7, code_name: "PermissionDenied",
          message: "route field tenant is \"\($p)\", but the caller is a service of tenant \"\($own)\": S2S never crosses tenants", served_by: "", caller: $c}'
      elif [ "$peer" = "$target" ] && [ -n "${STUB_PEER_OWN_REFUSED:-}" ]; then
        jq -cn --arg c "$owner" '{code: 14, code_name: "Unavailable", message: "no route to tenantecho", served_by: "", caller: $c}'
      else
        jq -cn --arg c "$owner" --arg s "spiffe://tacplus.dev/tenants/$peer/services/tenantecho" '{code: 0, code_name: "OK", message: "", served_by: $s, caller: $c}'
      fi ;;
    *) err "unexpected seatrials $cmd $*" ;;
  esac
  exit 0
fi
case "$1 ${2:-}" in
  "context push")
    awk '{print $NF}' "$5/boat.md" | tr -d . >"$home/$4.fact"
    echo '{}' ;;
  "ask --as")
    echo "session: s-$3" >&2
    if [ "$4" = --session ] && [ -z "${STUB_SHARE_SESSION:-}" ]; then
      err "rpc error: code = NotFound desc = session"
    fi
    fact=$(cat "$home/$3.fact")
    [ -z "${STUB_SHARE_CONTEXT:-}" ] || fact=$(cat "$home/personal-a.fact")
    if [ -n "${STUB_FORGET:-}" ] && [ -s "$STUB_KERNEL/faults.created" ]; then fact=lost; fi
    jq -cn --arg answer "$fact" '{answer:$answer}' ;;
  "keygen --tenant")
    if [ "$4" = --user ]; then set -- "$1" "$2" "$3" "$5"; fi
    printf '{"key":{"d":"TENANT-PRIVATE-KEY"},"pair_id":"%s-%s","tenant":"%s"}\n' "$4" "$RANDOM" "$3" > "$home/$4.cred.json"
    printf '{"credential":"%s"}\n' "$4" ;;
  "login --as")
    [ -f "$home/$3.cred.json" ] || err "no credential $3"
    echo "TOKEN-OF-$3" > "$home/$3.token"; jq -cn --arg subject "$3" '{token_received:true,subject:$subject,tid:"741kqltx"}' ;;
  "tenant cred")
    [ "$3" = --replace ] || err "tenant cred without --replace"
    [ -d "$STUB_KERNEL$4" ] || err "rpc error: code = NotFound desc = no tenant $4"
    printf '{"tenant":"%s"}\n' "$4" ;;
  "tenant list")
    [ "$3" = /tenants ] && [ -f "$home/root.token" ] || err "expected root list of /tenants"
    [ -z "${STUB_UNLISTED:-}" ] || { echo '{"tenants":[]}'; exit 0; }
    for d in "$STUB_KERNEL/tenants"/*/; do
      [ -d "$d" ] && printf '{"name":"%s","tid":"%s","created_at":"%s"}\n' "$(basename "$d")" "$(cat "$d/.tid")" "$(cat "$d/.created")"
    done | jq -s '{tenants: .}' ;;
  "ping --as"|"pingpigeon --as")
    caller=$(tenantof "$3") || exit 1; [ "$4" = --tenant ] || err "no --tenant"
    target=$(nameof "$5"); [ -n "$target" ] || err "rpc error: code = InvalidArgument desc = no tenant $5"
    if [ "$1" = pingpigeon ] && [ -n "${STUB_PIGEON_RUNS:-}" ]; then
      # The coop runs the pigeon as pod STUB_PIGEON_RUNS (its log
      # $STUB_LOGS/NS/.run-<pod>) while the call waits, then ends the run: the pod
      # and its log are gone before the call returns.
      d=$STUB_LOGS/tac-seatrials-$5
      printf '{"items":[{"metadata":{"name":"%s","creationTimestamp":"2026-12-10T00:11:47Z"},"status":{"phase":"Running"}}]}\n' \
        "$STUB_PIGEON_RUNS" > "$d/.pigeons.json"
      cp "$d/.run-$STUB_PIGEON_RUNS" "$d/$STUB_PIGEON_RUNS"
      "$REAL_SLEEP" 1.5
      rm -f "$d/.pigeons.json" "$d/$STUB_PIGEON_RUNS"
    fi
    [ "$1" != pingpigeon ] || [ -z "${STUB_PIGEON_DEADLINE:-}" ] ||
      err "rpc error: code = DeadlineExceeded desc = no result from pigeon 01kc0 within 30s"
    [ -z "${STUB_UNAVAILABLE:-}" ] || err "rpc error: code = Unavailable desc = backend unavailable: transport error"
    if [ "/tenants/$target" != "$caller" ]; then
      [ -z "${STUB_OTHER_ERROR:-}" ] || err "rpc error: code = Unavailable desc = backend unavailable"
      [ -n "${STUB_CROSS:-}" ] || err "rpc error: code = PermissionDenied desc = not a member of $target"
    fi
    [ -z "${STUB_MISROUTE:-}" ] || target=alpha
    traced_ping "$(tidof "${caller#/tenants/}")"
    printf '{"served_by":"spiffe://tacplus.dev/tenants/%s/services/tenantecho","caller_namespace":"%s","result":"%s","pigeon_spiffe_id":"spiffe://tacplus.dev/tenants/%s/pigeons/echo"}\n' \
      "$target" "$caller" "${STUB_PIGEON:-${*: -1}}" "$target" ;;
  "trackrecord --as")
    tenantof "$3" >/dev/null || exit 1; echo '{"records":[]}' ;;
  *) err "unexpected seatrials $*" ;;
esac
EOF
# kubectl: kernel's StatefulSet and its pods. Deleting them takes the kernel
# down until a wait; STUB_KERNEL_LOSES=1 makes it come back with no
# tenants; STUB_KERNEL_STAYS_DOWN=1 never brings it back. The log of a
# Deployment NAME, of the pods labelled app=NAME or of the pod NAME is
# $STUB_LOGS/NAMESPACE/NAME; STUB_LOGS_REFUSED=1 refuses every log. A
# namespace's pigeon pods (coop.tacplus.dev/run) are $STUB_LOGS/NAMESPACE/.pigeons.json,
# none without it; STUB_PODS_REFUSED=1 refuses the list. As the deploy account in
# a tenant's namespace (cluster#70: pods, pods/log, events), a Deployment is refused.
# A tenant's Stratum pods are $STUB_KERNEL/stratum/NAMESPACE/NAME, each holding
# its uid; the deploy account may not delete them (it reads there only), and
# asks deploymentproxy: a PodFault is $STUB_KERNEL/faults/NAMESPACE/NAME, its
# status deploymentproxy's. A Kill of a Stratum pod, asked from tac-seatrials,
# gives the pod a new uid and empties the tenant's memory records, its local
# ones too with STUB_STRATUM_LOSES=1; STUB_STRATUM_STAYS_DOWN=1 leaves the pods not
# Ready. Each PodFault created is also kept in $STUB_KERNEL/faults.created. STUB_NO_PODFAULT=1: the cluster serves no PodFault (deploymentproxy
# 0.2); STUB_FAULTS_REFUSED=VERB: the deploy account may not VERB PodFaults (a
# create is then Forbidden too); STUB_FAULT_REFUSED=1: deploymentproxy refuses
# the fault (SecretMaterial); STUB_FAULT_PENDING=1: it never answers. A Failure leaves the pods not Ready until its
# PodFault is deleted (after which STUB_STRATUM_STAYS_DOWN=1 still does); STUB_FAILURE_IGNORED=1: they stay Ready;
# STUB_FAILURE_ENDS=1: they are Ready again once kernel's pods are deleted; STUB_POD_REPLACED=1: then they are new pods, not Ready.
cat > "$work/bin/kubectl" <<'EOF'
#!/usr/bin/env bash
echo "kubectl $*" >> "$STUB_CALLS"
if [ "$1" = get ] && [ -n "${STUB_KUBECTL_WARNING:-}" ]; then
  echo "Warning: client and server versions differ" >&2
fi
faults=podfaults.deploymentproxy.tacplus.dev
if [ "$1 $2" = "api-resources --api-group=deploymentproxy.tacplus.dev" ]; then
  echo tenantnamespaces.deploymentproxy.tacplus.dev
  [ -n "${STUB_NO_PODFAULT:-}" ] || echo "$faults"; exit 0
fi
if [ "$1 $2" = "auth can-i" ]; then
  [ "$4 $5 $6" = "$faults -n tac-seatrials" ] && [ "${STUB_FAULTS_REFUSED:-}" != "$3" ]; exit
fi
if [ "$1 $2 $3" = "create -f -" ]; then
  f=$(yq -o=json .) && [ "$(jq -r .kind <<<"$f")" = PodFault ] || { echo "unexpected kubectl create: $f" >&2; exit 1; }
  echo "$f" >> "$STUB_KERNEL/faults.created"
  ns=$(jq -r .metadata.namespace <<<"$f") name=$(jq -r .metadata.name <<<"$f")
  [ -z "${STUB_FAULTS_REFUSED:-}" ] || {
    echo "Error from server (Forbidden): podfaults.deploymentproxy.tacplus.dev is forbidden: User \"seatrials-deploy\" cannot create resource \"podfaults\" in the namespace \"$ns\"" >&2; exit 1; }
  mkdir -p "$STUB_KERNEL/faults/$ns"
  [ ! -f "$STUB_KERNEL/faults/$ns/$name" ] || { echo "Error from server (AlreadyExists): podfaults \"$name\" already exists" >&2; exit 1; }
  tns=$(jq -r .spec.target.namespace <<<"$f") pod=$(jq -r .spec.target.pod <<<"$f")
  # cond STATUS REASON MESSAGE: the fault with deploymentproxy's Applied condition.
  cond() { jq -c --arg s "$1" --arg r "$2" --arg m "$3" '.status.conditions = [{type: "Applied", status: $s, reason: $r, message: $m}]' <<<"$f"; }
  if [ -n "${STUB_FAULT_PENDING:-}" ]; then f=$(jq -c '.status = {}' <<<"$f")
  elif [ -n "${STUB_FAULT_REFUSED:-}" ]; then f=$(cond False SecretMaterial "pod $tns/$pod mounts secret material (volume config-0)")
  elif [ "$ns" != tac-seatrials ]; then f=$(cond False InTenantNamespace "the PodFault is in a tenant namespace")
  elif [ ! -f "$STUB_KERNEL/stratum/$tns/$pod" ]; then
    f=$(cond False TargetNotFound "pod $tns/$pod does not exist")
  elif [ "$(jq -r .spec.action <<<"$f")" = Failure ]; then
    [ -n "${STUB_FAILURE_IGNORED:-}" ] || touch "$STUB_KERNEL/stratum/.down"
    f=$(cond True Applied "Failure of pod $tns/$pod")
  else
    echo "uid-$RANDOM" > "$STUB_KERNEL/stratum/$tns/$pod"
    case $tns in *741kqltx) t=alpha ;; *ewqybj38) t=beta ;; esac
    rm -rf "$STUB_KERNEL/records/$t/memory"
    [ -z "${STUB_STRATUM_LOSES:-}" ] || rm -rf "$STUB_KERNEL/records/$t/local"
    [ -z "${STUB_STRATUM_STAYS_DOWN:-}" ] || touch "$STUB_KERNEL/stratum/.down"
    f=$(cond True Applied "Kill of pod $tns/$pod")
  fi
  echo "$f" > "$STUB_KERNEL/faults/$ns/$name"; exit 0
fi
if [ "$1 $2" = "get $faults" ]; then
  [ "$4 $6 $7" = "-n -o json" ] || { echo "unexpected kubectl $*" >&2; exit 1; }
  cat "$STUB_KERNEL/faults/$5/$3" 2>/dev/null || { echo "Error from server (NotFound): podfaults \"$3\" not found" >&2; exit 1; }
  exit 0
fi
if [ "$1 $2" = "delete $faults" ]; then
  [ "$3" = -n ] && [ "${@: -1}" = --ignore-not-found ] || { echo "unexpected kubectl $*" >&2; exit 1; }
  ns=$4; shift 4
  if [ "$1" = -l ]; then
    for f in "$STUB_KERNEL/faults/$ns"/*; do
      [ -f "$f" ] && [ "$(jq -r '.metadata.labels["e2e.tacplus.dev/item"]' "$f")" = "${2#*=}" ] && rm "$f"
    done
  else
    for name; do
      [ "$name" != --ignore-not-found ] && [ -f "$STUB_KERNEL/faults/$ns/$name" ] || continue
      [ "$(jq -r .spec.action "$STUB_KERNEL/faults/$ns/$name")" != Failure ] || [ -n "${STUB_STRATUM_STAYS_DOWN:-}" ] ||
        rm -f "$STUB_KERNEL/stratum/.down"
      rm -f "$STUB_KERNEL/faults/$ns/$name"
    done
  fi
  exit 0
fi
if [ "$1 $2" = "get pods" ] && [ "$5 $6" = "-o json" ]; then
  ready=True; [ ! -f "$STUB_KERNEL/stratum/.down" ] || ready=False
  for f in "$STUB_KERNEL/stratum/$4"/*; do
    [ -f "$f" ] && jq -cn --arg n "${f##*/}" --arg u "$(cat "$f")" --arg r "$ready" \
      '{metadata: {name: $n, uid: $u}, spec:{serviceAccountName:$n}, status: {conditions: [{type: "Ready", status: $r}]}}'
  done | jq -sc '{items: .}'; exit 0
fi
if [ "$1 $2" = "delete pod" ] && [ "$4" != tac-seatrials ]; then
  echo "Error from server (Forbidden): pods \"$5\" is forbidden: User \"seatrials-deploy\" cannot delete resource \"pods\" in API group \"\" in the namespace \"$4\"" >&2; exit 1
fi
if [ "$1 $2" = "get pods" ]; then
  [ "$3" = -n ] && [ "$5 $6 $7 $8" = "-l coop.tacplus.dev/run -o json" ] || { echo "unexpected kubectl $*" >&2; exit 1; }
  [ -z "${STUB_PODS_REFUSED:-}" ] || { echo "Error from server (Forbidden): pods is forbidden in $4" >&2; exit 1; }
  cat "$STUB_LOGS/$4/.pigeons.json" 2>/dev/null || echo '{"items":[]}'; exit 0
fi
if [ "$1" = logs ] && [ "$5 $6" = "-f --pod-running-timeout=60s" ]; then
  # A pigeon pod's log, followed while the call runs: what it has written.
  [ -z "${STUB_LOGS_REFUSED:-}" ] || { echo "Error from server (Forbidden): pods/log is forbidden in $3" >&2; exit 1; }
  # STUB_PIGEON_WAITING=N: the first N asks find the container still being
  # created, answered at once (kubectl does not wait for it).
  if [ -n "${STUB_PIGEON_WAITING:-}" ]; then
    n=$(cat "$STUB_LOGS/$3/.waited-$4" 2>/dev/null || echo 0)
    if [ "$n" -lt "$STUB_PIGEON_WAITING" ]; then
      echo $((n + 1)) > "$STUB_LOGS/$3/.waited-$4"
      echo "Error from server (BadRequest): container \"pigeon\" in pod \"$4\" is waiting to start: ContainerCreating" >&2; exit 1
    fi
  fi
  cat "$STUB_LOGS/$3/$4" 2>/dev/null || { echo "Error from server (NotFound): pods \"$4\" not found" >&2; exit 1; }
  exit 0
fi
if [ "$1 $2" = "get events" ]; then
  # A pod's events ($STUB_LOGS/NS/.events-POD, a JSON list), which outlive it.
  [ "$3" = -n ] && [[ "$5" == --field-selector ]] && [ "$7 $8" = "-o json" ] || { echo "unexpected kubectl $*" >&2; exit 1; }
  cat "$STUB_LOGS/$4/.events-${6#involvedObject.name=}" 2>/dev/null || echo '{"items":[]}'; exit 0
fi
if [ "$1" = logs ]; then
  [ "$2" = -n ] && [[ "${@: -1}" == --tail=* || "${@: -1}" == --since=* ]] || { echo "unexpected kubectl $*" >&2; exit 1; }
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
  "delete pod") touch "$STUB_KERNEL/.down"
    [ -z "${STUB_FAILURE_ENDS:-}" ] || rm -f "$STUB_KERNEL/stratum/.down"
    [ -z "${STUB_POD_REPLACED:-}" ] || echo uid-new > "$STUB_KERNEL/stratum/tac-seatrials-741kqltx/stratum-alpha-1" ;;
  "wait pod")
    [ -z "${STUB_KERNEL_STAYS_DOWN:-}" ] || exit 1
    [ -z "${STUB_KERNEL_LOSES:-}" ] || rm -rf "$STUB_KERNEL"/tenants/*/
    [ -z "${STUB_RESEED:-}" ] || echo '2026-02-02T00:00:00Z' > "$STUB_KERNEL/tenants/beta/.created"
    rm -f "$STUB_KERNEL/.down" ;;
  "auth whoami") echo seatrials-deploy ;;
  *) echo "unexpected kubectl $*" >&2; exit 1 ;;
esac
EOF
printf '#!/bin/sh\nexec "%s" 0.05\n' "$real_sleep" > "$work/bin/sleep"
# curl: the gateway's REST leg (gateway#101), the URL from its config on stdin
# (-K -), the body from a file. A ?trace_id= that is not one of the stub
# kernel's tokens is refused 400; a token whose trace the body's traceId does
# not name, too; else 200. Without ?trace_id=, a malformed body traceId is
# refused 400 naming the field and the reason. STUB_GATEWAY_TAKES_MALFORMED=1
# answers a malformed query token 200, STUB_GATEWAY_TAKES_MALFORMED_BODY=1 a
# malformed body id; STUB_GATEWAY_UNNAMED_REASON=1 omits the body's reason.
# STUB_GATEWAY_ECHOES=1 repeats the value in the refusal.
cat > "$work/bin/curl" <<'EOF'
#!/usr/bin/env bash
echo "curl $*" >> "$STUB_CALLS"
url=$(sed -n 's/^url = "\(.*\)"$/\1/p') out="" data=""
while [ $# -gt 0 ]; do case $1 in -o) out=$2; shift ;; --data) data=$(cat "${2#@}"); shift ;; esac; shift; done
param=${url#*trace_id=}
refuse() { printf '{"code":3,"message":"%s%s"}' "$1" "${STUB_GATEWAY_ECHOES:+ ($param)}" > "$out"; printf 400; exit 0; }
if [ "$param" = "$url" ]; then
  if [ -n "${STUB_TRACE_DISABLED:-}" ] && [ -z "${STUB_TRACE_FORWARDS:-}" ] &&
      jq -e '.traceId | length == 22' <<<"$data" >/dev/null; then
    echo '{"error":"tracing is disabled for this fleet","code":7}' > "$out"; printf 403; exit 0
  fi
  reason=$(jq -r '.traceId // "" |
    if . == "" then empty
    elif test("[^A-Za-z0-9_-]") then "invalid character"
    elif length != 22 then "wrong length"
    elif (explode | unique | length) < 10 then "low entropy"
    else empty end' <<<"$data")
  if [ -n "$reason" ] && [ -z "${STUB_GATEWAY_TAKES_MALFORMED_BODY:-}" ]; then
    param=$(jq -r .traceId <<<"$data")
    [ -z "${STUB_GATEWAY_UNNAMED_REASON:-}" ] || reason=invalid
    refuse "field trace_id: $reason"
  fi
elif [ ! -f "$STUB_KERNEL/trace/tokens/$param" ]; then
  [ -n "${STUB_GATEWAY_TAKES_MALFORMED:-}" ] || refuse "trace_id: not a trace token"
else
  read -r id _ < "$STUB_KERNEL/trace/tokens/$param"
  body=$(jq -r '.traceId // ""' <<<"$data")
  [ -z "$body" ] || [ "$body" = "$id" ] || refuse "trace_id: the query parameter and the request's trace_id name different traces"
fi
echo '{"providers":[]}' > "$out"; printf 200
EOF
# python3: the restart check gets a different principal per fixture. The traced sign-in records its hops.
cat > "$work/bin/python3" <<'EOF'
#!/usr/bin/env bash
echo "python3 $*" >> "$STUB_CALLS"
if [ "$2" = tacplus-principal ]; then
  case "$4 $6 $7" in
    */realms/google\ ada@alpha.test\ /tenants/alpha) mark=a ;;
    */realms/microsoft\ bo@beta.test\ /tenants/beta) mark=b ;;
    *) exit 1 ;;
  esac
  if grep -q '^kubectl delete pod ' "$STUB_CALLS" && [ "${STUB_CHANGED:-}" = "$6" ]; then mark=c; fi
  printf "%064d\n" 0 | tr 0 "$mark"
  exit 0
fi
if [ "$2 $6" = "tacplus ada@alpha.test" ] && [ -z "${TACPLUS_TRACE_TOKEN_FILE:-}" ]; then
  [ -f "$STUB_KERNEL/stratum/.down" ] || echo "signed in with Stratum up" >> "$STUB_CALLS"
  [ -z "${STUB_NO_SETTINGS:-}" ] || { echo "FAIL HTTP 403 (grpc-status 7): tenant /tenants/alpha has no sign-in settings: set them with kernel.TenantAdmin.UpdateTenantConfig"; exit 1; }
  echo "ok   tacplus $3 Test Google/$6: kernel session"; exit 0
fi
[ "$2" = tacplus ] && [ -f "${TACPLUS_TRACE_TOKEN_FILE:-}" ] || { echo "FAIL unexpected python3 $*"; exit 1; }
read -r id _ < "$STUB_KERNEL/trace/tokens/$(cat "$TACPLUS_TRACE_TOKEN_FILE")"
for s in gateway oauth kernel oauth gateway; do
  jq -cn --arg id "$id" --arg s "$s" --argjson ms "$(date +%s%3N)" '{trace_id: $id, round: {service: $s, timestamp_ms: $ms}, kind: "TRACE_EVENT_KIND_INTERNAL_REQUEST"}' \
    >> "$STUB_KERNEL/trace/$id.events"
done
echo "ok   tacplus $3 Test Google/$6: kernel session"
EOF
chmod +x "$work/bin/seatrials" "$work/bin/kubectl" "$work/bin/sleep" "$work/bin/curl" "$work/bin/python3"

# The checkout: the script, namespaces.sh, and an operator.yaml of two tenants.
src=$work/src
mkdir -p "$src/deploy/bootstrap"
mkdir -p "$src/test-idp"
cp -R "$here/test-idp/realms" "$src/test-idp/"
cp "$here/deploy/e2e-rpc.sh" "$here/deploy/namespaces.sh" "$src/deploy/"
cat > "$src/deploy/bootstrap/operator.yaml" <<'EOF'
deployment: seatrials
topology: {stratum_members: 1}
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
  for t in alpha beta; do echo '2026-01-01T00:00:00Z' > "$work/kernel/tenants/$t/.created"; done
  mkdir -p "$work/kernel/records" "$work/kernel/stratum/tac-seatrials-741kqltx" "$work/kernel/stratum/tac-seatrials-ewqybj38"
  echo uid-a0 > "$work/kernel/stratum/tac-seatrials-741kqltx/stratum-alpha-0"
  echo uid-b0 > "$work/kernel/stratum/tac-seatrials-ewqybj38/stratum-beta-0"
  echo '{"key":{"d":"THE-ROOT-PRIVATE-KEY"},"pair_id":"root-1","tenant":"/"}' > "$work/home/root.cred.json"
}
# run ITEM [VAR=VALUE...]: the item, its output in $work/out, its status returned.
run() {
  local item=$1; shift
  : > "$work/calls"
  env PATH="$work/bin:$PATH" SEATRIALS_HOME="$work/home" STUB_KERNEL="$work/kernel" STUB_CALLS="$work/calls" E2E_ID=7 \
    STUB_LOGS="$work/logs" REAL_SLEEP="$real_sleep" E2E_TRACE_WAIT=60 \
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
  ! grep -qE 'paJayzqos0_8ZJp_FJp3rg|Jp7xiQADgGIzqqKs6SJV9g|nO0bQFINYxpW6itbcBpIaw|Zk3-_q9TmW0xR7vB2nL8c|Zk3\+_q9TmW0xR7vB2nL8cY|AAAAAAAAAAAAAAAAAAAAAA|q9Zx_3LmP0Zq_x9mL3P0qZ|ABCDEFGHIJKq9Zx_3mP0wT' "$work/out" ||
    { fail "$name: a trace id in the output"; return; }
  ok "$name"
}
passes() { check pass "$@"; }
fails() { check fail "$@"; }

fresh
cp "$src/deploy/bootstrap/operator.yaml" "$work/full.yaml"
yq -i '.tenants = []' "$src/deploy/bootstrap/operator.yaml"
passes "tenants-list: an empty fixture requires no tenant" tenants-list "no configured tenant fixtures"
cp "$work/full.yaml" "$src/deploy/bootstrap/operator.yaml"
passes "tenants-list: root sees both configured tenants" tenants-list "/tenants/alpha: listed" "/tenants/beta: listed"
! grep -Eq '^seatrials tenant (create|delete)' "$work/calls" && ok "inventory is read only" || fail "inventory wrote a tenant"
fails "tenants-list: no records refused" tenants-list "/tenants/alpha: missing" -- STUB_UNLISTED=1
echo wrong > "$work/kernel/tenants/beta/.tid"
fails "tenants-list: wrong tid refused" tenants-list "/tenants/beta: missing"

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
passes "s2s: each tenant's PingPigeon echoes its request from its own instance" s2s \
  "pingpigeon as e2e-alpha: pigeon spiffe://tacplus.dev/tenants/alpha/pigeons/echo echoed the request" \
  "pingpigeon as e2e-beta: pigeon spiffe://tacplus.dev/tenants/beta/pigeons/echo echoed the request"
fails "s2s: a pigeon that does not echo the request fails, saying what it answered" s2s \
  'pingpigeon as e2e-alpha: the pigeon answered "pong", not the request "e2e s2s alpha"' -- STUB_PIGEON=pong

fresh
passes "kernel-restart: records survive" kernel-restart \
  "kernel's pods (app=kernel) in tac-seatrials deleted" "kernel is back: its pods Ready and root signs in" \
  "tenant records retained their IDs and creation times"
grep -q '^kubectl delete pod -n tac-seatrials -l app=kernel ' "$work/calls" && ok "kernel-restart deletes kernel's pods in the platform namespace" ||
  fail "kernel-restart: $(cat "$work/calls")"
fresh
passes "kernel-restart: a kubectl warning leaves the selector readable" kernel-restart \
  "kernel's pods (app=kernel) in tac-seatrials deleted" -- STUB_KUBECTL_WARNING=1
fresh
passes "kernel-restart: same principal per fixture" kernel-restart \
  "both fixture sign-ins retained their principals" -- TEST_IDP_SEED=s TEST_IDP_CLIENT_SEED=c
fresh
fails "kernel-restart: incomplete IdP seeds fail before deletion" kernel-restart "incomplete test IdP seeds" \
  -- TEST_IDP_SEED=s TEST_IDP_CLIENT_SEED=
for user in ada@alpha.test bo@beta.test; do
  fresh
  fails "kernel-restart: a changed principal fails for $user" kernel-restart "principal changed after restart" \
    -- TEST_IDP_SEED=s TEST_IDP_CLIENT_SEED=c STUB_CHANGED="$user"
done
fresh
fails "kernel-restart: a kernel that loses its tenants fails" kernel-restart "/tenants/alpha: missing" -- STUB_KERNEL_LOSES=1
fresh
fails "kernel-restart: reseeding with unchanged TID fails" kernel-restart "tenant creation times changed" -- STUB_RESEED=1
fresh
fails "kernel-restart: a kernel that does not come back fails, saying so" kernel-restart \
  "kernel is not back after 30s: no Ready pod (app=kernel), or login refused" -- STUB_KERNEL_STAYS_DOWN=1

# kernel#134: alpha's Stratum, two pods, is down from before kernel stops until after the sign-in, then put back.
held() { fresh; echo uid-a1 > "$work/kernel/stratum/tac-seatrials-741kqltx/stratum-alpha-1"; }
# restored NAME: no PodFault is left, whatever the item did.
restored() {
  [ -z "$(ls "$work/kernel/faults/tac-seatrials" 2>/dev/null)" ] && ok "$1: no PodFault left" || fail "$1: left $(ls "$work/kernel/faults/tac-seatrials")"
}
yq -i '.topology.stratum_members = 2' "$src/deploy/bootstrap/operator.yaml"
held
passes "signin-without-stratum: a user signs in after a kernel restart, the tenant's Stratum down" signin-without-stratum \
  "alpha's Stratum pods (stratum-alpha-0 stratum-alpha-1) in tac-seatrials-741kqltx are held down by deploymentproxy" \
  "kernel is back: its pods Ready and root signs in" "Test Google/ada@alpha.test: kernel session" \
  "alpha's Google user signed in after the kernel restart, alpha's Stratum still down" "alpha's Stratum is back: its pods Ready, and the record plane answers"
restored "signin-without-stratum"
[ ! -f "$work/kernel/stratum/.down" ] && ! grep -q 'stratum-beta\|signed in with Stratum up' "$work/calls" &&
  [ "$(grep -oE '^(kubectl create|kubectl delete pod |python3|seatrials record get)' "$work/calls" | uniq | paste -sd,)" = "kubectl create,kubectl delete pod ,python3,seatrials record get" ] &&
  ok "signin-without-stratum: alpha's Stratum alone, down before kernel's pods go and back after the sign-in" ||
  fail "signin-without-stratum: order: $(cat "$work/calls")"
jq -se 'length == 2 and all(.[]; .metadata.namespace == "tac-seatrials" and .spec.action == "Failure" and .spec.duration == "300s"
  and (.spec | has("gracePeriodSeconds") | not) and .spec.target.namespace == "tac-seatrials-741kqltx"
  and .spec.tag == "e2e=7,item=kernel/signin-without-stratum") and (map(.spec.target.pod) == ["stratum-alpha-0", "stratum-alpha-1"])' \
  "$work/kernel/faults.created" >/dev/null && ok "signin-without-stratum: a Failure of each pod, within deploymentproxy's bounds" ||
  fail "signin-without-stratum's PodFaults: $(cat "$work/kernel/faults.created")"
while IFS='|' read -r stub reason; do
  held
  fails "signin-without-stratum: $stub fails" signin-without-stratum "$reason" -- "$stub"
  restored "$stub"
done <<'EOF'
STUB_NO_SETTINGS=1|tenant /tenants/alpha has no sign-in settings: set them with kernel.TenantAdmin.UpdateTenantConfig
STUB_FAILURE_IGNORED=1|alpha's Stratum pods are not all down 90s after their PodFaults
STUB_FAILURE_ENDS=1|alpha's Stratum came back before the sign-in, so it proves nothing
STUB_POD_REPLACED=1|alpha's Stratum came back before the sign-in, so it proves nothing
STUB_KERNEL_STAYS_DOWN=1|kernel is not back after 30s
E2E_FAILURE_SECONDS=0|alpha's PodFaults, which last 0s, so it proves nothing: kernel took too long to restart
STUB_FAULT_REFUSED=1|deploymentproxy refused PodFault e2e-7-kernel-stratum-alpha-0 in tac-seatrials (failure stratum-alpha-0 in tac-seatrials-741kqltx): SecretMaterial
STUB_STRATUM_STAYS_DOWN=1|alpha's Stratum is not back after 30s
EOF
fresh
fails "signin-without-stratum: a Stratum already short of a member fails before anything is touched" signin-without-stratum \
  "expected every Stratum pod in tac-seatrials-741kqltx Ready before the restart"
! grep -q '^kubectl \(create\|delete pod\)' "$work/calls" || fail "signin-without-stratum touched a partial Stratum: $(cat "$work/calls")"
yq -i '.topology.stratum_members = 1' "$src/deploy/bootstrap/operator.yaml"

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
# The coop deletes the run's Job when the run ends (tacplus#1169, deploy of
# d3fabb4: "no pigeon pod" after a pigeon ran 28 s): its log, followed while the
# call ran, is still shown, and a pod there before the call is not followed.
cat > "$work/logs/tac-seatrials-741kqltx/.run-pigeon-01kc0-zzzzz" <<'PIGEON'
{"level":"info","msg":"pigeon","self":"spiffe://tacplus.dev/tenants/741kqltx/services/tenantecho/workloads/pigeon-01kc0"}
{"level":"warn","msg":"Failed to publish initial health report","error":"rpc error: code = Unavailable"}
PIGEON
# The run of 5204db6 (tacplus#1169): the pigeon reached kernel and was refused its certificate; kernel's own lines
# (its pod is Ready, so diagnose.sh never shows them) say which input and why.
cat > "$work/logs/tac-seatrials/kernel" <<'KERNEL'
INFO  X509Mint[t-1] resolving intermediate CA service=tenantecho/workloads/pigeon-01kc0, spiffeId=spiffe://tacplus.dev/tenants/741kqltx/services/tenantecho/workloads/pigeon-01kc0
ERROR X509Mint failed
java.lang.IllegalArgumentException: failed to build certificate
	at com.example.ImmutableCertChain.buildCertificate(ImmutableCertChain.java:600)
Caused by: java.lang.IllegalArgumentException: badly formatted directory string
INFO  ServiceHealth: something unrelated
KERNEL
fails "s2s: a pigeon the coop removed still shows the log followed while the call ran" s2s \
  "pigeon pod pigeon-01kc0-zzzzz (tac-seatrials-741kqltx), its log followed while the call ran:" \
  'pigeon-01kc0-zzzzz (tac-seatrials-741kqltx): {"level":"warn","msg":"Failed to publish initial health report"' \
  "no pigeon pod (coop.tacplus.dev/run) in tac-seatrials-741kqltx: the coop started none, or its Jobs are gone" \
  "kernel (tac-seatrials): INFO  X509Mint[t-1] resolving intermediate CA service=tenantecho/workloads/pigeon-01kc0" \
  "kernel (tac-seatrials): ERROR X509Mint failed" \
  "kernel (tac-seatrials): Caused by: java.lang.IllegalArgumentException: badly formatted directory string" \
  -- STUB_UNAVAILABLE=1 STUB_PIGEON_RUNS=pigeon-01kc0-zzzzz
! grep -q 'something unrelated\|at com.example' "$work/out" && ok "s2s: of kernel's log only its X509Mint lines and their causes" ||
  fail "s2s: kernel lines beyond X509Mint: $(grep 'kernel (' "$work/out")"
rm "$work/logs/tac-seatrials/kernel"
# The deploy of 8f410de (tacplus#1169): the follower asked while the container
# was being created, kept only that BadRequest, and the pod was gone by the
# evidence. It asks again until the container starts; the pod's events show.
cat > "$work/logs/tac-seatrials-741kqltx/.events-pigeon-01kc0-zzzzz" <<'EVENTS'
{"items":[
 {"lastTimestamp":"2026-12-10T05:40:02Z","type":"Normal","reason":"Started","message":"Started container pigeon"},
 {"lastTimestamp":"2026-12-10T05:40:00Z","type":"Normal","reason":"Scheduled","message":"Successfully assigned tac-seatrials-741kqltx/pigeon-01kc0-zzzzz"}
]}
EVENTS
fails "s2s: a pigeon still being created when first asked still has its log followed" s2s \
  'pigeon-01kc0-zzzzz (tac-seatrials-741kqltx): {"level":"warn","msg":"Failed to publish initial health report"' \
  "pigeon-01kc0-zzzzz (tac-seatrials-741kqltx) event: 2026-12-10T05:40:00Z Normal Scheduled: Successfully assigned" \
  "pigeon-01kc0-zzzzz (tac-seatrials-741kqltx) event: 2026-12-10T05:40:02Z Normal Started: Started container pigeon" \
  -- STUB_UNAVAILABLE=1 STUB_PIGEON_RUNS=pigeon-01kc0-zzzzz STUB_PIGEON_WAITING=2
! grep -q 'is waiting to start' "$work/out" && ok "the waiting answer gives way to the log" || fail "waiting kept: $(cat "$work/out")"
rm -f "$work/logs/tac-seatrials-741kqltx/.waited-pigeon-01kc0-zzzzz" "$work/logs/tac-seatrials-741kqltx/.events-pigeon-01kc0-zzzzz"
fails "s2s: a PingPigeon that ends DeadlineExceeded shows the hop behind tenantecho too" s2s \
  "seatrials pingpigeon --as e2e-alpha --tenant 741kqltx e2e s2s alpha failed: rpc error: code = DeadlineExceeded" \
  "e2e-rpc: behind alpha's tenantecho, the hop its PingPigeon waits on (coop, the pigeon, eventbus):" \
  'pigeon-01kc0-zzzzz (tac-seatrials-741kqltx): {"level":"info","msg":"pigeon"' \
  -- STUB_PIGEON_DEADLINE=1 STUB_PIGEON_RUNS=pigeon-01kc0-zzzzz
! grep -q "the gateway's route" "$work/out" && ok "a DeadlineExceeded reads no gateway route" || fail "gateway evidence: $(cat "$work/out")"
fails "s2s: no pigeon pod while the call ran is said" s2s \
  "no pigeon pod appeared in tac-seatrials-741kqltx while the call ran" -- STUB_PIGEON_DEADLINE=1
! pgrep -f 'pod-running-timeout=60s' >/dev/null && ok "no pigeon log follower outlives the item" || fail "a follower is still running"
rm "$work/logs/tac-seatrials-741kqltx/.run-pigeon-01kc0-zzzzz"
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

# tenantecho's test surface (tacplus-dev/tenantecho#19): the record, member,
# stream, stratum and cross-tenant-service items.
fresh
passes "records-get: a record written reads back with its revision and owner, and a key never written is not found" records-get \
  'record get as e2e-alpha: e2e-7-get-alpha reads back "get 7" at revision 101, the put'"'"'s, owner spiffe://tacplus.dev/tenants/alpha/services/tenantecho' \
  'record get as e2e-beta: e2e-7-get-beta reads back "get 7" at revision 102' \
  "record get as e2e-beta: e2e-7-get-beta-never, never written, is found: false"
grep -q '^seatrials record put --as e2e-beta --tenant ewqybj38 e2e-7-get-beta get 7$' "$work/calls" &&
  ok "records-get writes as each tenant's pair, routed by its tid" || fail "records-get: $(cat "$work/calls")"
fresh
fails "records-get: a record that does not read back fails, naming it" records-get \
  'record get as e2e-alpha, memory e2e-7-get-alpha: not found, though written ("get 7")' -- STUB_RECORDS_LOSE=1
fresh
fails "records-get: an Unavailable record call shows the gateway's route to the tenant's tenantecho" records-get \
  "seatrials record put --as e2e-alpha --tenant 741kqltx e2e-7-get-alpha get 7 failed: rpc error: code = Unavailable" \
  "the gateway's route to alpha's tenantecho (tenantecho-741kqltx):" -- STUB_UNAVAILABLE=1

fresh
passes "records-insert-if-absent: the first insert writes, a second is refused AlreadyExists, the first kept" records-insert-if-absent \
  "record insert-if-absent as e2e-alpha: e2e-7-insert-alpha written at revision 101" \
  "record insert-if-absent as e2e-alpha: e2e-7-insert-alpha a second time refused (code = AlreadyExists)" \
  "record get as e2e-alpha: e2e-7-insert-alpha is still the first insert's, at revision 101"
fresh
fails "records-insert-if-absent: a second insert that overwrites fails, saying what it answered" records-insert-if-absent \
  'record insert-if-absent as e2e-alpha, e2e-7-insert-alpha a second time: answered {"revision":"102"}, not refused (AlreadyExists)' \
  -- STUB_INSERT_OVERWRITES=1

fresh
passes "records-replace-if-unchanged: a replace on the current revision applies, one on a stale revision is Aborted" records-replace-if-unchanged \
  "record replace-if-unchanged as e2e-alpha: e2e-7-replace-alpha on its current revision 101 applied, now revision 102" \
  "record replace-if-unchanged as e2e-alpha: e2e-7-replace-alpha on the stale revision 101 refused (code = Aborted)" \
  "record get as e2e-alpha: e2e-7-replace-alpha is the applied replace's, at revision 102"
fresh
fails "records-replace-if-unchanged: a stale replace that applies fails, saying so" records-replace-if-unchanged \
  'record replace-if-unchanged as e2e-alpha, e2e-7-replace-alpha on the stale revision 101: answered {"revision":"103"}, not refused (Aborted)' \
  -- STUB_REPLACE_STALE=1

fresh
passes "records-apply: an Apply across two types with a refused op writes neither; one whose ops apply writes both" records-apply \
  "record apply as e2e-alpha: a local put of e2e-7-apply-alpha-new with a memory insert-if-absent of e2e-7-apply-alpha-held, held, refused (code = AlreadyExists)" \
  'record apply as e2e-alpha: neither op landed: local e2e-7-apply-alpha-new is found: false, memory e2e-7-apply-alpha-held still "before" at revision 101' \
  "record apply as e2e-alpha: a local put of e2e-7-apply-alpha-new and a memory put of e2e-7-apply-alpha-other both landed, at revisions 102 and 103"
grep -q '^seatrials record apply --as e2e-alpha --tenant 741kqltx put:local:e2e-7-apply-alpha-new=after insert-if-absent:memory:e2e-7-apply-alpha-held=after$' "$work/calls" &&
  ok "records-apply's refused Apply spans the local and memory types" || fail "records-apply: $(cat "$work/calls")"
fresh
fails "records-apply: a refused Apply that wrote an op fails, naming what landed" records-apply \
  'record get as e2e-alpha, local e2e-7-apply-alpha-new: found ({"value":"after","revision":"102"' \
  "though the Apply that would have written it was refused" -- STUB_APPLY_PARTIAL=1

fresh
passes "records-watch-resume: a watch resumed from its last revision gives each later change once, none before" records-watch-resume \
  "record watch as e2e-alpha from revision 101: e2e-7-watch-alpha-b at 102, then cut" \
  "record watch as e2e-alpha resumed from revision 102: e2e-7-watch-alpha-c at 103 and e2e-7-watch-alpha-d at 104, each once, e2e-7-watch-alpha-b not again"
fresh
fails "records-watch-resume: a resumed watch that repeats its last change fails" records-watch-resume \
  "record watch as e2e-alpha from revision 101, until e2e-7-watch-alpha-b: got [e2e-7-watch-alpha-a@101 e2e-7-watch-alpha-b@102], not [e2e-7-watch-alpha-b@102]" \
  -- STUB_WATCH_REPEAT=1
fresh
fails "records-watch-resume: a resumed watch that misses a change fails" records-watch-resume \
  "record watch as e2e-alpha resumed from revision 102, until e2e-7-watch-alpha-d: got [e2e-7-watch-alpha-d@104], not [e2e-7-watch-alpha-c@103 e2e-7-watch-alpha-d@104]" \
  -- STUB_WATCH_MISS=102

fresh
passes "members-two-tenants: the same key reads back each tenant's own; a key of one tenant's is absent in the other" members-two-tenants \
  'record get as e2e-alpha: e2e-7-members reads alpha'"'"'s own "alpha 7", owner spiffe://tacplus.dev/tenants/alpha/services/tenantecho' \
  'record get as e2e-beta: e2e-7-members reads beta'"'"'s own "beta 7", owner spiffe://tacplus.dev/tenants/beta/services/tenantecho' \
  "record get as e2e-alpha: e2e-7-members-beta-only, written in beta only, is found: false" \
  "record get as e2e-beta: e2e-7-members-alpha-only, written in alpha only, is found: false"
fresh
fails "members-two-tenants: tenants sharing a store fail, naming whose row was read" members-two-tenants \
  'record get as e2e-alpha, memory e2e-7-members: value "beta 7", not "alpha 7"' -- STUB_SHARED_STORE=1

fresh
passes "stream-token-expiry: a watch with a short-lived token delivers, then is ended Unauthenticated at its expiry" stream-token-expiry \
  "record watch as e2e-alpha with a token expiring in 59s: delivered e2e-7-stream-alpha at 101, then ended by the server after 61s, Unauthenticated"
grep -q '^seatrials record watch --as e2e-alpha --tenant 741kqltx --from 100 --until e2e-7-stream-alpha-never --timeout 90s --ttl 60$' "$work/calls" &&
  ok "stream-token-expiry asks for a 60s token and waits 30s past it" || fail "stream-token-expiry: $(cat "$work/calls")"
fresh
passes "stream-token-expiry: E2E_STREAM_TTL and E2E_STREAM_GRACE set the token and the wait" stream-token-expiry \
  "with a token expiring in 19s" -- E2E_STREAM_TTL=20 E2E_STREAM_GRACE=5
fresh
fails "stream-token-expiry: a stream the server leaves open past its token fails, saying so" stream-token-expiry \
  "record watch as e2e-alpha with a token expiring in 59s: still open after 90s, 30s past its expiry: the server did not end it" -- STUB_STREAM=open
fresh
fails "stream-token-expiry: a stream ended before its token expired fails" stream-token-expiry \
  "ended Unauthenticated after 3s, before its token expired" -- STUB_STREAM=early
fresh
fails "stream-token-expiry: a stream ended for another reason fails, naming it" stream-token-expiry \
  "the server ended it after 30s with Internal (token expired), not Unauthenticated" -- STUB_STREAM=other

fresh
passes "restart-ready: the cluster serves PodFaults and the deploy account may ask for them" restart-ready
for verb in create get list delete; do
  grep -q "^kubectl auth can-i $verb podfaults.deploymentproxy.tacplus.dev -n tac-seatrials$" "$work/calls" ||
    fail "restart-ready does not check that the deploy account may $verb PodFaults in tac-seatrials: $(cat "$work/calls")"
done
fails "restart-ready: a cluster serving no PodFault waits, saying so" restart-ready \
  "the cluster serves no PodFault (deploymentproxy before 0.3 has none), so the item cannot restart alpha's Stratum" -- STUB_NO_PODFAULT=1
fails "restart-ready: a deploy account that may not create PodFaults waits, saying so" restart-ready \
  "the deploy account may not create PodFaults in tac-seatrials, so the item cannot ask deploymentproxy to restart alpha's Stratum" \
  -- STUB_FAULTS_REFUSED=create
[ "$(head -n1 "$work/out")" = "e2e-rpc: the deploy account may not create PodFaults in tac-seatrials, so the item cannot ask deploymentproxy to restart alpha's Stratum (cluster's fleet-deploy)" ] &&
  ok "restart-ready's reason is its first line (what e2e.sh reports of a ready check)" || fail "first line: $(head -n1 "$work/out")"
fails "restart-ready: a deploy account that may not delete PodFaults waits too" restart-ready \
  "the deploy account may not delete PodFaults in tac-seatrials" -- STUB_FAULTS_REFUSED=delete
fresh
mkdir -p "$work/kernel/faults/tac-seatrials"
echo '{"kind":"PodFault","metadata":{"name":"e2e-6-stratum-stratum-alpha-0","labels":{"e2e.tacplus.dev/item":"stratum"}}}' > "$work/kernel/faults/tac-seatrials/e2e-6-stratum-stratum-alpha-0"
echo '{"kind":"PodFault","metadata":{"name":"chaos-round-1","labels":{}}}' > "$work/kernel/faults/tac-seatrials/chaos-round-1"
passes "stratum: LOCAL is back after the tenant's Stratum restarts; MEMORY lost is said" stratum \
  "memory: e2e-7-stratum-alpha-memory acked at revision 101" "local: e2e-7-stratum-alpha-local acked at revision 102" \
  "alpha's Stratum pods (stratum-alpha-0) in tac-seatrials-741kqltx killed by deploymentproxy (a PodFault each, in tac-seatrials)" \
  "alpha's Stratum is back: its pods new and Ready, and the record plane answers" \
  "local: e2e-7-stratum-alpha-local is back after the restart, at revision 102" \
  "memory: e2e-7-stratum-alpha-memory lost on the restart, as MEMORY may be"
[ -s "$work/out" ] && [ -s "$work/calls" ] && ! grep -Eq -- '--level remote|stratum-[a-z0-9]+-remote|remote: ' "$work/out" "$work/calls" &&
  ok "stratum writes and reads no REMOTE record (retired, tacplus#1320)" ||
  fail "stratum still tries REMOTE: $(grep -E -- '--level remote|stratum-[a-z0-9]+-remote|remote: ' "$work/out" "$work/calls")"
grep -q '^kubectl create -f -$' "$work/calls" && ! grep -q '^kubectl delete pod ' "$work/calls" &&
  ok "stratum asks deploymentproxy to kill the pods, and deletes none itself" || fail "stratum: $(cat "$work/calls")"
grep -q '^kubectl delete podfaults.deploymentproxy.tacplus.dev -n tac-seatrials e2e-7-stratum-stratum-alpha-0 --ignore-not-found$' "$work/calls" &&
  [ "$(ls "$work/kernel/faults/tac-seatrials")" = chaos-round-1 ] &&
  ok "stratum deletes its PodFault once applied, and an earlier run's, and no other" || fail "the PodFaults left: $(ls "$work/kernel/faults/tac-seatrials"); $(cat "$work/calls")"
! grep -q 'stratum-beta' "$work/calls" && ok "stratum leaves the other tenant's Stratum" || fail "stratum touched beta: $(cat "$work/calls")"
# The PodFault stratum asked for, as deploymentproxy reads it (README, PodFault).
jq -e '.apiVersion == "deploymentproxy.tacplus.dev/v1" and .metadata.namespace == "tac-seatrials" and .spec.action == "Kill"
  and .spec.target == {namespace: "tac-seatrials-741kqltx", pod: "stratum-alpha-0"} and .spec.duration == "30s"
  and .spec.gracePeriodSeconds == 30 and .spec.tag == "e2e=7,item=stratum/durability-levels"' \
  "$work/kernel/faults.created" >/dev/null 2>&1 &&
  ok "stratum's PodFault: in tac-seatrials, a Kill of the named pod in the tenant's namespace, 30s grace, tagged" ||
  fail "stratum's PodFault: $(cat "$work/kernel/faults.created" 2>&1)"
fresh
yq -i '.topology.stratum_members = 3' "$src/deploy/bootstrap/operator.yaml"
fails "stratum: a partial restart cannot prove recovery" stratum "expected 3 Ready Stratum pods"
! grep -q '^kubectl create' "$work/calls" || fail "a partial set must not be restarted"
echo uid-a1 > "$work/kernel/stratum/tac-seatrials-741kqltx/stratum-alpha-1"
echo uid-a2 > "$work/kernel/stratum/tac-seatrials-741kqltx/stratum-alpha-2"
passes "stratum: a Stratum of three members gets a PodFault each, every pod new before the reads" stratum \
  "alpha's Stratum pods (stratum-alpha-0 stratum-alpha-1 stratum-alpha-2) in tac-seatrials-741kqltx killed by deploymentproxy" \
  "local: e2e-7-stratum-alpha-local is back after the restart, at revision 102"
[ "$(grep -c '^kubectl create -f -$' "$work/calls")" = 3 ] && ! grep -q "^uid-a[012]$" "$work/kernel/stratum/tac-seatrials-741kqltx"/stratum-alpha-* &&
  ok "one PodFault per pod (deploymentproxy acts on one pod each)" || fail "three members: $(cat "$work/calls")"
yq -i '.topology.stratum_members = 1' "$src/deploy/bootstrap/operator.yaml"
fresh
fails "stratum: a PodFault deploymentproxy refuses fails, with its reason, and is deleted" stratum \
  "deploymentproxy refused PodFault e2e-7-stratum-stratum-alpha-0 in tac-seatrials (kill stratum-alpha-0 in tac-seatrials-741kqltx): SecretMaterial: pod tac-seatrials-741kqltx/stratum-alpha-0 mounts secret material (volume config-0)" \
  -- STUB_FAULT_REFUSED=1
[ -z "$(ls "$work/kernel/faults/tac-seatrials")" ] && ok "a refused PodFault is not left behind" || fail "left: $(ls "$work/kernel/faults/tac-seatrials")"
fresh
fails "stratum: a PodFault deploymentproxy never answers fails after E2E_FAULT_WAIT, saying so" stratum \
  "PodFault e2e-7-stratum-stratum-alpha-0 in tac-seatrials not applied after 60s: no status (is deploymentproxy running?)" \
  -- STUB_FAULT_PENDING=1
[ -z "$(ls "$work/kernel/faults/tac-seatrials")" ] && ok "an unanswered PodFault is not left behind" || fail "left: $(ls "$work/kernel/faults/tac-seatrials")"
fresh
passes "stratum: a kubectl warning leaves the pod inventory readable" stratum \
  "local: e2e-7-stratum-alpha-local is back after the restart, at revision 102" -- STUB_KUBECTL_WARNING=1
fresh
fails "stratum: a LOCAL write lost on the restart fails, naming it" stratum \
  'record get as e2e-alpha, local e2e-7-stratum-alpha-local: not found, though written ("stratum 7 local")' -- STUB_STRATUM_LOSES=1
fresh
fails "stratum: a Stratum that does not come back fails, saying so" stratum \
  "alpha's Stratum is not back after 30s: its pods [stratum-alpha-0" -- STUB_STRATUM_STAYS_DOWN=1
fresh
fails "stratum: a deploy account that may not ask for PodFaults fails before any write" stratum \
  "the deploy account may not create PodFaults in tac-seatrials" -- STUB_FAULTS_REFUSED=create
! grep -q '^seatrials record' "$work/calls" && ok "stratum writes nothing it cannot restart" || fail "stratum wrote: $(cat "$work/calls")"

fresh
passes "cross-tenant-service: each tenant's tenantecho calling another's over S2S is refused, its own tenant's answers" cross-tenant-service \
  "pingpeer as e2e-alpha: alpha's tenantecho calling beta's over S2S refused, PermissionDenied: route field tenant is \"ewqybj38\"" \
  "pingpeer as e2e-alpha: its own tenant's tenantecho answered, served by spiffe://tacplus.dev/tenants/alpha/services/tenantecho" \
  "pingpeer as e2e-beta: beta's tenantecho calling alpha's over S2S refused, PermissionDenied"
grep -q '^seatrials pingpeer --as e2e-alpha --tenant 741kqltx ewqybj38$' "$work/calls" &&
  ok "cross-tenant-service routes to the caller's own tenant and names the other as the peer" || fail "cross-tenant-service: $(cat "$work/calls")"
fresh
fails "cross-tenant-service: a cross-tenant S2S call answered fails, naming who served it" cross-tenant-service \
  "pingpeer as e2e-alpha: alpha's tenantecho calling beta's over S2S got OK (), served by spiffe://tacplus.dev/tenants/beta/services/tenantecho, not PermissionDenied" \
  -- STUB_PEER_CROSS=1
fresh
fails "cross-tenant-service: a refusal with the tenant's own call refused too is the wiring, not the boundary" cross-tenant-service \
  "pingpeer as e2e-alpha: alpha's tenantecho calling its own tenant's got Unavailable (no route to tenantecho), served by nobody: the S2S wiring, not the boundary" \
  -- STUB_PEER_OWN_REFUSED=1

# The event trace (#132). The gateway's log for its check: no token and no trace id in it.
echo '{"level":"INFO","message":"request","path":"/oauth/Auth/ListProviders"}' > "$work/logs/tac-seatrials/gateway0"
fresh
passes "trace-two-terminal: a traced ping's hops in order on its tenant's watch; another tenant's trace as markers only; ?trace_id= refused when malformed or mismatched" \
  trace-two-terminal \
  "trace start as e2e-alpha: trace " ", scope 741kqltx, its token expiring in " \
  "trace watch as e2e-alpha: its first event names trace " "trace watch as e2e-beta: its first event names trace " \
  "trace watch as e2e-alpha: the traced ping's events in order, gateway (#1), kernel (#2), tenantecho's request (#4) and response (#5), each with alpha's tid (741kqltx), 0 crossed-context markers" \
  "the sign-in with ?trace_id=: not run, the test IdP's seeds are not in this job" \
  "trace watch as e2e-beta: e2e-alpha's ping on beta's trace shows only as 6 crossed-context markers (the trace id, the kind, the time), nothing of alpha's whole" \
  "trace watch as e2e-beta of alpha's trace: refused (PermissionDenied)" \
  "POST /oauth/Auth/ListProviders?trace_id=not-a-trace-token: refused 400, naming trace_id, the value not repeated" \
  "POST /oauth/Auth/ListProviders, the body's traceId of wrong length: refused 400, naming trace_id and \"wrong length\", the value not repeated" \
  "POST /oauth/Auth/ListProviders, the body's traceId of invalid character: refused 400, naming trace_id and \"invalid character\", the value not repeated" \
  "POST /oauth/Auth/ListProviders, the body's traceId of low entropy: refused 400, naming trace_id and \"low entropy\", the value not repeated" \
  "POST /oauth/Auth/Authorize?trace_id=<alpha's token>, the body naming beta's trace: refused 400, naming trace_id, neither value repeated" \
  "POST /oauth/Auth/ListProviders?trace_id=<alpha's token>: answered 200" \
  "gateway0's log (15 minutes): no trace token and no trace id of this run in it" \
  "each watch saw its own trace only"
# The stub mints exp = now + 3600 and the item reports exp - now a moment later: 3599 when a second turns between
# them (the land of 2026-12-10 08:28Z), so either second is the token's hour.
grep -qE ', scope 741kqltx, its token expiring in (3599|3600)s$' "$work/out" &&
  ok "trace-two-terminal: the trace token's lifetime is reported (3600s, or 3599s a second later)" ||
  fail "trace-two-terminal: no lifetime of 3600s (or 3599s) in: $(grep 'trace start' "$work/out")"
grep -q '^seatrials --trace-token-file .*/e2e-trace/alpha.token ping --as e2e-alpha --tenant 741kqltx ' "$work/calls" &&
  grep -q '^seatrials --trace-token-file .*/e2e-trace/beta.token ping --as e2e-alpha --tenant 741kqltx ' "$work/calls" &&
  ok "trace-two-terminal pings as alpha's pair on alpha's trace, then on beta's" || fail "trace-two-terminal: $(cat "$work/calls")"
! grep -qE 'TRACE-TOKEN-OF|paJayzqos0_8ZJp_FJp3rg|Jp7xiQADgGIzqqKs6SJV9g|nO0bQFINYxpW6itbcBpIaw|Zk3-_q9TmW0xR7vB2nL8cY' "$work/calls" &&
  ok "no trace token or trace id is in an argument (curl and seatrials read them from files)" || fail "an argument holds one: $(cat "$work/calls")"
[ ! -e "$work/home/e2e-trace" ] && [ ! -e "$work/home/e2e-trace-ready.token" ] &&
  ok "trace-two-terminal leaves no trace token behind" || fail "left: $(ls "$work/home")"
fresh
passes "trace-two-terminal: with the test IdP's seeds, a sign-in with ?trace_id= shows on the watch" trace-two-terminal \
  "trace watch as e2e-alpha: ada@alpha.test's sign-in with ?trace_id= gave 5 events (no service named; 5 crossed-context markers, hops in no tenant)" \
  -- TEST_IDP_SEED=s TEST_IDP_CLIENT_SEED=c
grep -q '^python3 .*/test-idp/testidp.py tacplus seatrials.tacplus.dev https://idp.test.tacplus.dev:8443/realms/google /dev/fd/[0-9]* ada@alpha.test$' "$work/calls" &&
  ok "the traced sign-in is testidp.py's tacplus check of ada@alpha.test, TACPLUS_TRACE_TOKEN_FILE set" || fail "the sign-in: $(cat "$work/calls")"
fresh
fails "trace-two-terminal: no gateway hop fails, saying why there may be none, and listing the hops" trace-two-terminal \
  "trace watch as e2e-alpha: no event of the gateway's with alpha's tid for the traced ping (the gateway publishes none yet" \
  "#1 INTERNAL_REQUEST service=kernel rpc= tid=741kqltx" "#3 INTERNAL_REQUEST service=tenantecho rpc=TENANTECHO_RPCS_PING tid=741kqltx" \
  -- STUB_TRACE_GATEWAY=none
fresh
fails "trace-two-terminal: a gateway hop in no tenant is a marker to the tenant's watch, and fails the same" trace-two-terminal \
  "no event of the gateway's with alpha's tid for the traced ping" "#1 CROSSED_CONTEXT service= rpc= tid= peer=" -- STUB_TRACE_GATEWAY=notenant
fresh
fails "trace-two-terminal: hops out of order fail, listing them" trace-two-terminal \
  "the traced ping's events are not gateway, kernel, tenantecho's request, its response, in order (#1, #4, #2, #3)" -- STUB_TRACE_ORDER=tenantecho-first
fresh
fails "trace-two-terminal: another tenant's watch seeing a hop whole fails, naming it" trace-two-terminal \
  "trace watch as e2e-beta: e2e-alpha's ping on beta's trace shows there as more than crossed-context markers:" \
  "#1 EXTERNAL_REQUEST service=gateway rpc= tid=741kqltx" -- STUB_TRACE_LEAK=1
fresh
fails "trace-two-terminal: a pair watching another tenant's trace fails" trace-two-terminal \
  "trace watch as e2e-beta of alpha's trace: allowed" -- STUB_TRACE_ANY_WATCHER=1
fresh
fails "trace-two-terminal: a malformed ?trace_id= answered fails" trace-two-terminal \
  "POST /oauth/Auth/ListProviders?trace_id=not-a-trace-token: HTTP 200, not 400" -- STUB_GATEWAY_TAKES_MALFORMED=1
fresh
fails "trace-two-terminal: a malformed body traceId answered fails" trace-two-terminal \
  "POST /oauth/Auth/ListProviders, the body's traceId of wrong length: HTTP 200, not 400: {\"providers\":[]}" -- STUB_GATEWAY_TAKES_MALFORMED_BODY=1
fresh
fails "trace-two-terminal: a malformed body traceId refused without its reason fails" trace-two-terminal \
  "POST /oauth/Auth/ListProviders, the body's traceId of wrong length: refused 400, but the refusal does not name \"wrong length\"" \
  "field trace_id: invalid" -- STUB_GATEWAY_UNNAMED_REASON=1
fresh
fails "trace-two-terminal: a refusal repeating the value fails" trace-two-terminal \
  "POST /oauth/Auth/ListProviders?trace_id=not-a-trace-token: the refusal repeats the value it was given" -- STUB_GATEWAY_ECHOES=1
fresh; echo '{"level":"DEBUG","message":"trace","trace_id":"nO0bQFINYxpW6itbcBpIaw"}' > "$work/logs/tac-seatrials/gateway0"
fails "trace-two-terminal: a trace id in the gateway's log fails" trace-two-terminal \
  "gateway0's log holds a trace token or a trace id of this run"
[ ! -e "$work/home/e2e-trace" ] && ok "a failed trace-two-terminal leaves no trace token behind" || fail "left: $(ls "$work/home/e2e-trace")"
rm -f "$work/logs/tac-seatrials/gateway0"
fresh
passes "trace-two-terminal: a gateway log the deploy account may not read is said, not checked" trace-two-terminal \
  "gateway0's log: not read (Error from server (NotFound): deployments.apps \"gateway0\" not found), so not checked"

fresh
echo original > "$work/kernel/stratum/tac-seatrials-741kqltx/doppelganger-alpha"
passes "personal context survives restart" personal-context
fails "shared session fails" personal-context "session was accessible" -- STUB_SHARE_SESSION=1
fails "shared context fails" personal-context "wrong personal answer" -- STUB_SHARE_CONTEXT=1
rm -f "$work/kernel/faults.created"
fails "lost context fails" personal-context "wrong personal answer after restart" -- STUB_FORGET=1
fresh
passes "release refuses trace issuance and propagation" trace-disabled -- STUB_TRACE_DISABLED=1
fails "gateway forwarding still blocks release" trace-disabled "expected disabled gateway" -- STUB_TRACE_DISABLED=1 STUB_TRACE_FORWARDS=1
fails "release cannot mint even when watch is denied" trace-disabled "trace token issued" -- STUB_TRACE_NO_ROLE=1
[ ! -e "$work/home/e2e-trace-disabled.token" ] && ok "disabled check leaves no token" || fail "disabled check left its token"
fails "unimplemented is not disabled" trace-disabled "expected PermissionDenied" -- STUB_TRACE_NO_MINT=1
fresh
fails "an outage is not disabled" trace-disabled "expected PermissionDenied" -- STUB_TRACE_MINT_DOWN=1
fails "scope denial is not disabled" trace-disabled "expected PermissionDenied" -- STUB_TRACE_OTHER_DENIAL=1
passes "enabled issuance can still deny watches" trace-denied -- STUB_TRACE_NO_ROLE=1
fails "an allowed watch fails the watch-only check" trace-denied "trace watch allowed"
fails "an outage is not a denial" trace-denied "expected PermissionDenied" -- STUB_TRACE_UNAVAILABLE=1
passes "trace-ready: the first tenant's pair gets a trace token and watches it" trace-ready
fails "trace-ready: disabled issuance leaves 3.1 waiting" trace-ready "tracing is disabled for this fleet" -- STUB_TRACE_DISABLED=1
fails "trace-expiry-ready: disabled issuance leaves 3.1 waiting" trace-expiry-ready "tracing is disabled for this fleet" -- STUB_TRACE_DISABLED=1
fails "trace-ready: no MintTraceToken waits, saying so" trace-ready \
  "kernel mints e2e-alpha no trace token (kernel.UserMint/MintTraceToken, kernel#113): rpc error: code = Unimplemented" -- STUB_TRACE_NO_MINT=1
[ "$(head -n1 "$work/out")" = "e2e-rpc: kernel mints e2e-alpha no trace token (kernel.UserMint/MintTraceToken, kernel#113): rpc error: code = Unimplemented desc = unknown method MintTraceToken for service kernel.UserMint" ] &&
  ok "trace-ready's reason is its first line" || fail "first line: $(head -n1 "$work/out")"
fails "trace-ready: no trace role waits, naming kernel's trace_roles" trace-ready \
  "e2e-alpha may not watch its own trace: kernel grants it no trace role (kernel#113's trace_roles: a requester watches its own trace only with requester_may_watch, off by default" \
  -- STUB_TRACE_NO_ROLE=1
fails "trace-ready: eventbus refusing every watch waits, naming its missing kernel call" trace-ready \
  "eventbus refuses the watch, Unavailable: it asks kernel's Mint/AuthorizeTraceWatch, which its kernel client does not have yet (eventbus#63)" \
  -- STUB_TRACE_UNAVAILABLE=1
[ ! -e "$work/home/e2e-trace-ready.token" ] && ok "trace-ready leaves no trace token behind" || fail "trace-ready left its token"

fresh
# The stub mints exp = now + 3600 and the item reads exp - now a moment later: 3599 when a second turns between.
fails "trace-expiry-ready: an hour's token waits, saying the item cannot wait for it" trace-expiry-ready \
  "s after they are minted (kernel#113: exp is iat + 3600, and no shorter lifetime can be asked for), longer than the item may wait (480s)"
grep -qE "kernel's trace tokens expire (3599|3600)s after they are minted" "$work/out" &&
  ok "trace-expiry-ready: the token's lifetime is named (3600s, or 3599s a second later)" ||
  fail "trace-expiry-ready: no lifetime of 3600s (or 3599s) in: $(grep 'expire' "$work/out")"
passes "trace-expiry-ready: a token the item can wait for" trace-expiry-ready -- STUB_TRACE_TTL=3
fresh
passes "trace-expiry: a watch ends at its token's exp, and one opened after it is refused Unauthenticated" trace-expiry \
  "at its token's exp (3s, OK)" "trace watch as e2e-alpha after its token's exp: refused, Unauthenticated (trace token: expired)" -- STUB_TRACE_TTL=3
fresh
fails "trace-expiry: a watch left open past its token's exp fails" trace-expiry \
  "trace watch as e2e-alpha: still open 1s past its token's exp (3s): eventbus did not end it" -- STUB_TRACE_TTL=3 STUB_TRACE_NO_END=1 E2E_STREAM_GRACE=1

rm -rf "$work/home"; mkdir -p "$work/home"
fails "no root credential: refused, naming ci_crypto root" routing "no root credential in \$SEATRIALS_HOME/root.cred.json: the test job's ci_crypto root places it"
[ ! -s "$work/calls" ] && ok "no root credential: the client is not run" || fail "no root credential: $(cat "$work/calls")"
run nothing; [ $? = 2 ] && ok "an unknown item is a usage error" || fail "an unknown item: $(cat "$work/out")"

[ "$failed" = 0 ] && echo "all passed" || { echo "e2e-rpc tests failed"; exit 1; }
