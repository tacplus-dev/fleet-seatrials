#!/usr/bin/env bash
# Copyright (c) 2026 Jody Scott
# SPDX-License-Identifier: Apache-2.0
#
# The fleet's pods as the cluster sees them, for a person reading the deploy pipeline's log (#140): the test
# job's after_script runs it when the job failed, as the deploy account (ci_kube), because nobody else can see
# the cluster. Read-only, and it never changes the job's verdict: it always exits 0. For each namespace
# deploy/namespaces.sh prints (the platform one, each tenant's, people's, restore's), or each one named:
#
#   - its ReplicaSets and pods (kubectl get rs,pods -o wide): an old ReplicaSet Ready beside a new one not;
#   - its last 30 events, by time;
#   - for each pod that is not Ready (as deploy/checks.sh decides it: not Succeeded or Failed, and no
#     Ready=True condition), and for each pod that is Ready but one of whose containers ended a run within
#     the last hour (a service the launcher kills and restarts every few minutes is Ready between the kills;
#     its previous run's log says why), kubectl describe pod, with every Environment and Environment
#     Variables from value printed as <redacted> (the names kept), and the last 80 lines of each of its
#     containers' logs, the current run's and the previous one's;
#   - after the namespaces, the last 20 matching lines about settings pushes and refused sign-ins from the
#     kernel, each tenant's Stratum pods and oauth0, with tokens redacted.
#
# Nothing else: no Secret, no ConfigMap (a tenant's config holds credentials), no pod as YAML or JSON (its
# env values). Where the deploy account is refused (a tenant namespace before deploymentproxy binds it
# there), the refusal is printed, named, and it goes on.
#
#   deploy/diagnose.sh [NAMESPACE...]   # default: every namespace of deploy/namespaces.sh
set -uo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
started=$SECONDS
tail_lines=80
signin_window=5000
signin_lines=20
stratums=()
events=30
restart_window=3600 # seconds: a Ready pod whose container ended a run this recently is described too

echo "=== deploy/diagnose.sh: the fleet's pods, read-only, because the test job failed (#140)"
echo "=== (no Secret, ConfigMap or pod YAML is read; describe's environment values are <redacted>)"

# k ARGS...: kubectl, never waiting long on a cluster that does not answer (after_script has five minutes).
k() { kubectl --request-timeout=10s "$@"; }

# refused NAMESPACE WHAT ERR: kubectl's error, named as deploy/checks.sh names it.
refused() {
  if [[ "$3" == *Forbidden* ]]; then
    echo "  $1: the deploy account may not read $2 here (deploymentproxy binds it there: tacplus-dev/deploymentproxy#39):"
  else echo "  $1: $2 cannot be read:"; fi
  head -n3 <<<"$3" | cut -c1-400 | sed 's/^/    /'
}

# show NAMESPACE WHAT ARGS...: kubectl ARGS, its output indented; its error, named, when it fails. Output and
# error apart: a refusal of one kind (rs) beside the other's listing (pods).
show() {
  local ns=$1 what=$2 out err rc
  shift 2
  err=$(mktemp)
  out=$(k "$@" 2>"$err"); rc=$?
  [ -z "$out" ] || cut -c1-1000 <<<"$out" | sed 's/^/    /'
  [ "$rc" = 0 ] || refused "$ns" "$what" "$(cat "$err")"
  rm -f "$err"
}

# redact: kubectl describe pod's output with each line under Environment: and Environment Variables from:
# printed as its name and <redacted>; a value's further lines (a multi-line value) not at all. An
# annotation's last-applied-configuration (the whole pod, its env values with it) is redacted too.
redact() {
  awk '
    function indent(s) { match(s, /^ */); return RLENGTH }
    in_env && indent($0) <= env_at && $0 !~ /^ *$/ { in_env = 0 }
    in_env {
      if (child_at < 0) child_at = indent($0)
      if (indent($0) != child_at) next
      name = substr($0, child_at + 1)
      sub(/(:[ \t]|[ \t]).*$/, "", name); sub(/:$/, "", name)
      printf "%" child_at "s%s: <redacted>\n", "", name
      next
    }
    /^ *Environment( Variables from)?:/ {
      head = $0; sub(/:.*$/, ":", head); rest = $0; sub(/^[^:]*:[ \t]*/, "", rest)
      print head (rest == "" ? "" : rest == "<none>" ? "  <none>" : "  <redacted>")
      if (rest == "") { in_env = 1; env_at = indent($0); child_at = -1 }
      next
    }
    /last-applied-configuration/ { sub(/last-applied-configuration.*$/, "last-applied-configuration: <redacted>") }
    { print }'
}

# to_describe PODS-JSON: each pod to describe, a line WHY RESTARTS NAME CONTAINER... (its init containers
# first): WHY is not-Ready (no Ready=True condition; RESTARTS 0), or restarted (Ready, but a container of its
# ended a run less than restart_window seconds ago; RESTARTS the sum of its containers' restart counts). A
# pod Ready whose last restart is older is nothing to read: it is serving.
to_describe() {
  jq -r --argjson window "$restart_window" '.items[] | select(.status.phase | IN("Succeeded", "Failed") | not)
    | (([.status.conditions[]? | select(.type == "Ready" and .status == "True")] | length) > 0) as $ready
    | ([.status.containerStatuses[]?, .status.initContainerStatuses[]? | .lastState.terminated.finishedAt? // empty
        | try fromdateiso8601 catch empty | select(. > (now - $window))] | length) as $recent
    | ([.status.containerStatuses[]?, .status.initContainerStatuses[]? | .restartCount? // 0] | add // 0) as $restarts
    | select(($ready | not) or $recent > 0)
    | [(if $ready then "restarted" else "not-Ready" end), ($restarts | tostring), .metadata.name,
       (.spec.initContainers[]?.name), (.spec.containers[]?.name)] | join(" ")' <<<"$1"
}

# logs NAMESPACE POD CONTAINER [--previous]: the last lines of the container's log; none of the run before
# (it has not restarted) said in a line.
logs() {
  local ns=$1 pod=$2 c=$3 which="current run" out err rc
  [ -z "${4:-}" ] || which="previous run"
  echo "  --- logs $pod/$c ($which, last $tail_lines lines)"
  err=$(mktemp)
  out=$(k logs -n "$ns" "$pod" -c "$c" ${4:+"$4"} --tail="$tail_lines" 2>"$err"); rc=$?
  [ -z "$out" ] || cut -c1-1000 <<<"$out" | sed 's/^/    | /'
  if [ "$rc" != 0 ]; then
    if [ -n "${4:-}" ] && [[ "$(cat "$err")" != *Forbidden* ]]; then
      echo "    (none: $(head -n1 "$err" | cut -c1-300))"
    else refused "$ns" "the logs of $pod/$c" "$(cat "$err")"; fi
  elif [ -z "$out" ]; then echo "    (empty)"; fi
  rm -f "$err"
}

signin_log() { # NAMESPACE POD LABEL GREP-ARGS...
  local ns=$1 pod=$2 label=$3 out err
  shift 3
  echo "  --- $pod ($ns): $label (last $signin_lines matching lines of the last $signin_window)"
  err=$(mktemp)
  if out=$(k logs -n "$ns" "$pod" --tail="$signin_window" 2>"$err"); then
    out=$(grep -F "$@" <<<"$out" | tail -n "$signin_lines" | cut -c1-1000 |
      sed -E 's/eyJ[A-Za-z0-9_.-]*/<redacted>/g; s/[A-Za-z0-9_-]{40,}/<redacted>/g')
    if [ -n "$out" ]; then sed 's/^/    | /' <<<"$out"
    else echo "    (no matching line)"; fi
  else refused "$ns" "the logs of $pod" "$(cat "$err")"; fi
  rm -f "$err"
}

diagnose() { # NAMESPACE
  local ns=$1 out json err pod containers c
  echo
  echo "===== namespace $ns"
  echo "  --- ReplicaSets and pods (kubectl get rs,pods -o wide)"
  show "$ns" "its ReplicaSets or pods" get rs,pods -n "$ns" -o wide
  echo "  --- the last $events events, oldest first"
  err=$(mktemp)
  if ! out=$(k get events -n "$ns" --sort-by=.lastTimestamp 2>"$err"); then
    refused "$ns" "its events" "$(cat "$err")"
  elif [ -z "$out" ]; then echo "    (none)"
  else
    { head -n1 <<<"$out"; tail -n +2 <<<"$out" | tail -n "$events"; } | cut -c1-1000 | sed 's/^/    /'
  fi
  # The pods once more, to decide which to describe: read here, never printed (they hold env values).
  if ! json=$(k get pods -n "$ns" -o json 2>"$err"); then
    refused "$ns" "its pods" "$(cat "$err")"; rm -f "$err"; return
  fi
  rm -f "$err"
  if [ "$ns" != "$platform" ]; then
    while read -r pod; do stratums+=("$ns/$pod"); done < <(
      jq -r '.items[].metadata.name | select(startswith("stratum-"))' <<<"$json")
  fi
  while read -r why restarts pod containers; do
    [ -n "$pod" ] || continue
    if [ "$why" = restarted ]; then
      echo "  --- Ready, but restarted within the last $((restart_window / 60)) min ($restarts restarts in all): kubectl describe pod $pod (environment values redacted)"
    else
      echo "  --- not Ready: kubectl describe pod $pod (environment values redacted)"
    fi
    err=$(mktemp)
    if out=$(k describe pod -n "$ns" "$pod" 2>"$err"); then
      redact <<<"$out" | cut -c1-1000 | sed 's/^/    /'
    else refused "$ns" "the pod $pod" "$(cat "$err")"; fi
    rm -f "$err"
    for c in $containers; do
      logs "$ns" "$pod" "$c"
      logs "$ns" "$pod" "$c" --previous
    done
  done < <(to_describe "$json")
}

if [ $# -gt 0 ]; then
  namespaces=$(printf '%s\n' "$@")
elif ! namespaces=$("$here/deploy/namespaces.sh"); then
  echo "deploy/diagnose.sh: deploy/namespaces.sh named no namespace; nothing to read"
  namespaces=
fi
platform=${namespaces%%$'\n'*} # deploy/namespaces.sh prints the platform first
for ns in $namespaces; do diagnose "$ns"; done
if [ -n "$platform" ]; then
  echo
  echo "===== sign-in and settings push"
  signin_log "$platform" kernel-0 "configpush, refused sign-ins" -e 'configpush:' -e 'Refused a sign-in' -e 'refused the session'
  for target in "${stratums[@]}"; do signin_log "${target%/*}" "${target#*/}" configpush -e 'configpush:'; done
  signin_log "$platform" deployment/oauth0 "kernel refused the session" -e 'kernel refused the session'
fi
echo
echo "=== deploy/diagnose.sh: done in $((SECONDS - started))s"
exit 0
