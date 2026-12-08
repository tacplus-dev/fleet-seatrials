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
#     Ready=True condition), kubectl describe pod, with every Environment and Environment Variables from
#     value printed as <redacted> (the names kept), and the last 80 lines of each of its containers' logs,
#     the current run's and the previous one's.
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
events=30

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

# not_ready PODS-JSON: each pod not Ready, a line NAME CONTAINER..., its init containers first.
not_ready() {
  jq -r '.items[] | select(.status.phase | IN("Succeeded", "Failed") | not)
    | select([.status.conditions[]? | select(.type == "Ready" and .status == "True")] | length == 0)
    | [.metadata.name, (.spec.initContainers[]?.name), (.spec.containers[]?.name)] | join(" ")' <<<"$1"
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
  # The pods once more, to decide which is not Ready: read here, never printed (they hold env values).
  if ! json=$(k get pods -n "$ns" -o json 2>"$err"); then
    refused "$ns" "its pods" "$(cat "$err")"; rm -f "$err"; return
  fi
  rm -f "$err"
  while read -r pod containers; do
    [ -n "$pod" ] || continue
    echo "  --- not Ready: kubectl describe pod $pod (environment values redacted)"
    err=$(mktemp)
    if out=$(k describe pod -n "$ns" "$pod" 2>"$err"); then
      redact <<<"$out" | cut -c1-1000 | sed 's/^/    /'
    else refused "$ns" "the pod $pod" "$(cat "$err")"; fi
    rm -f "$err"
    for c in $containers; do
      logs "$ns" "$pod" "$c"
      logs "$ns" "$pod" "$c" --previous
    done
  done < <(not_ready "$json")
}

if [ $# -gt 0 ]; then
  namespaces=$(printf '%s\n' "$@")
elif ! namespaces=$("$here/deploy/namespaces.sh"); then
  echo "deploy/diagnose.sh: deploy/namespaces.sh named no namespace; nothing to read"
  namespaces=
fi
for ns in $namespaces; do diagnose "$ns"; done
echo
echo "=== deploy/diagnose.sh: done in $((SECONDS - started))s"
exit 0
