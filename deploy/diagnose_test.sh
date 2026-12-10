#!/usr/bin/env bash
# Copyright (c) 2026 Jody Scott
# SPDX-License-Identifier: Apache-2.0
#
# Tests deploy/diagnose.sh (#140) against a stub kubectl that records every call (and the real jq, yq and
# deploy/namespaces.sh): every namespace of operator.yaml has its ReplicaSets and pods listed; only the pod
# that is not Ready and the Ready one that restarted within the last hour are described, with their
# Environment and Environment Variables from values redacted, and their containers' logs read, the current
# run's and the previous one's, the last 80 lines each (a Ready pod whose restarts are older is not); nothing asks
# kubectl for a Secret, a ConfigMap or YAML, and the pods' JSON is never printed; a namespace the deploy
# account is refused is named and the rest still read; it exits 0 whatever kubectl does, and says how long
# it took.
#
#   deploy/diagnose_test.sh
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
failed=0
fail() { echo "FAIL $*"; failed=1; }
ok() { echo "ok   $*"; }
mkdir -p "$work/bin"
platform=$("$here/namespaces.sh" platform)
mapfile -t namespaces < <("$here/namespaces.sh")
forbidden=${namespaces[1]}
tenant=${namespaces[-1]}

# The platform namespace: web's old ReplicaSet Ready, its new one's pod not Ready (an init container, and app,
# which has restarted); one tenant has a Ready Stratum, and one namespace is refused. STUB_FAIL_ALL: every call fails.
cat > "$work/bin/kubectl" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "\$STUB_LOG"
[ -z "\${STUB_FAIL_ALL:-}" ] || { echo "The connection to the server localhost:8080 was refused" >&2; exit 1; }
[ "\$1" = --request-timeout=10s ] && shift
ns=; prev=
for a in "\$@"; do [ "\$prev" = -n ] && ns=\$a; prev=\$a; done
if [ "\$ns" = "$forbidden" ]; then
  echo "Error from server (Forbidden): \$2 is forbidden: User \"seatrials-deploy@tacplus-dev.iam.gserviceaccount.com\" cannot list resource \"\$2\" in API group \"\" in the namespace \"\$ns\"" >&2
  exit 1
fi
case "\$*" in
  "get rs,pods -n $platform -o wide") cat "$work/listing" ;;
  "get rs,pods -n "*" -o wide") echo "No resources found in \$ns namespace." >&2 ;;
  "get events -n $platform --sort-by=.lastTimestamp") cat "$work/events" ;;
  "get events -n "*) echo "No resources found in \$ns namespace." >&2 ;;
  "get pods -n $platform -o json") cat "$work/pods.json" ;;
  "get pods -n $tenant -o json") cat "$work/tenant.json" ;;
  "get pods -n "*" -o json") echo '{"apiVersion": "v1", "items": []}' ;;
  "describe pod -n $platform web-new-7c9d-x2") cat "$work/describe" ;;
  "logs -n $platform web-new-7c9d-x2 -c migrate --tail=80") echo "migrate: done" ;;
  "logs -n $platform web-new-7c9d-x2 -c migrate --previous --tail=80")
    echo 'Error from server (BadRequest): previous terminated container "migrate" in pod "web-new-7c9d-x2" not found' >&2; exit 1 ;;
  "logs -n $platform web-new-7c9d-x2 -c app --tail=80") echo "app: the run that is: waiting for kernel" ;;
  "logs -n $platform web-new-7c9d-x2 -c app --previous --tail=80") echo "app: the run that ended: no certificate at /tls/tls.crt" ;;
  "describe pod -n $platform oauth0-r-9k") printf 'Name:             oauth0-r-9k\nStatus:           Running\nContainers:\n  app:\n    Environment:\n      FOO:          restartedsecretvalue\n' ;;
  "logs -n $platform oauth0-r-9k -c app --tail=80") echo "app: serving since the launcher restarted me" ;;
  "logs -n $platform oauth0-r-9k -c app --previous --tail=80") echo "launcher: health: 127.0.0.1:8444 not serving for 5m0s — killing child" ;;
  "logs -n $platform kernel-0 --tail=5000") cat "$work/kernel" ;;
  "logs -n $tenant stratum-alpha-0 --tail=5000") printf '%s\n' 'configpush: the owner admitted the stream' 'noise: kernel refused the session' ;;
  "logs -n $platform deployment/oauth0 --tail=5000") printf '%s\n' 'noise: configpush: connected' 'callback: kernel refused the session' ;;
  "logs -n $tenant kernel-0 --tail=5000"|"logs -n $tenant deployment/oauth0 --tail=5000") echo 'noise: serving' ;;
  *) echo "unexpected kubectl \$*" >&2; exit 3 ;;
esac
EOF
chmod +x "$work/bin/kubectl"

cat > "$work/listing" <<'EOF'
NAME                                DESIRED   CURRENT   READY   AGE   CONTAINERS   IMAGES        SELECTOR
replicaset.apps/web-old-5f6b        1         1         1       2d    app          web:1         app=web
replicaset.apps/web-new-7c9d        1         1         0       9m    app          web:2         app=web
NAME                   READY   STATUS                  RESTARTS      AGE   IP          NODE
pod/web-old-5f6b-q1    1/1     Running                 0             2d    10.0.0.4    n1
pod/web-new-7c9d-x2    0/1     Init:CrashLoopBackOff   6 (1m ago)    9m    10.0.0.5    n2
EOF
{ echo "LAST SEEN   TYPE      REASON    OBJECT                MESSAGE"
  for i in $(seq 1 40); do echo "${i}m         Warning   BackOff   pod/web-new-7c9d-x2   event-$i"; done; } > "$work/events"
pod() { # NAME READY [NAMESPACE]: a pod whose spec holds an env value
  jq -n --arg ns "${3:-$platform}" --arg n "$1" --arg r "$2" '{metadata: {namespace: $ns, name: $n},
    spec: {initContainers: [{name: "migrate"}], containers: [{name: "app", env: [{name: "FOO", value: "jsonsecretvalue"}]}]},
    status: {phase: "Running", conditions: [{type: "Ready", status: $r}]}}'
}
restarted() { # NAME RESTARTS FINISHED-AT: a Ready pod of the platform namespace (one container, app) whose last
  # run ended at FINISHED-AT, RESTARTS times in all
  pod "$1" True | jq --argjson n "$2" --arg at "$3" '.spec.initContainers = [] |
    .status.containerStatuses = [{name: "app", restartCount: $n, lastState: {terminated: {finishedAt: $at}}}]'
}
{ pod web-old-5f6b-q1 True; pod web-new-7c9d-x2 False; pod job-done False | jq '.status.phase = "Succeeded"'
  restarted oauth0-r-9k 33 "$(date -u -d '-7 minutes' +%FT%TZ)"   # the launcher's kill loop: Ready between kills
  restarted old-ok-2b 2 "$(date -u -d '-3 days' +%FT%TZ)"         # restarted long ago: serving, nothing to read
} | jq -s '{items: .}' > "$work/pods.json"
pod stratum-alpha-0 True "$tenant" | jq -s '{items: .}' > "$work/tenant.json"
jwt=eyJhbGciOiJFZERTQSJ9.eyJzdWIiOiJ4In0.c2lnbmF0dXJlc2lnbmF0dXJl
opaque=0123456789abcdef0123456789abcdef01234567
for i in $(seq 1 30); do
  if [ "$i" = 25 ]; then echo "$i refused the session: $jwt $opaque"
  elif (( i % 2 )); then echo "$i configpush: refused a tenant the registry does not hold: alpha"
  else echo "$i Refused a sign-in into /tenants/alpha: kernel holds no settings for it yet"; fi
  echo "noise: heartbeat $i"
done > "$work/kernel"
# kubectl describe pod as it prints one: a multi-line value goes on, indented, under its name.
cat > "$work/describe" <<'EOF'
Name:             web-new-7c9d-x2
Namespace:        tac-seatrials
Annotations:      kubectl.kubernetes.io/last-applied-configuration: {"spec":{"containers":[{"env":[{"name":"FOO","value":"annotatedsecretvalue"}]}]}}
Status:           Pending
Init Containers:
  migrate:
    Image:          web:2
    State:          Terminated
    Environment:    <none>
    Mounts:         <none>
Containers:
  app:
    Image:          web:2
    State:          Waiting
      Reason:       PodInitializing
    Environment Variables from:
      app-config  ConfigMap  Optional: false
    Environment:
      FOO:          supersecretvalue
      PEM:          -----BEGIN KEY-----
                    secondlinesecret
      BAR:          <set to the key 'password' in secret 'web-db'>  Optional: false
      EMPTY:
      POD_IP:        (v1:status.podIP)
    Mounts:
      /tls from tls (ro)
Conditions:
  Type              Status
  Ready             False
Events:
  Type     Reason   Age   From     Message
  Warning  BackOff  1m    kubelet  Back-off restarting failed container migrate
EOF

run() { # [NAMESPACE...]: deploy/diagnose.sh, its output in $work/out, its kubectl calls in $work/log, its exit in $rc
  : > "$work/log"
  rc=0
  STUB_LOG="$work/log" PATH="$work/bin:$PATH" "$here/diagnose.sh" "$@" > "$work/out" 2>&1 || rc=$?
}
# A check reads a section from a here-string, never `section … | grep -q`: grep -q quits at its first match, the
# writer's next block then dies of SIGPIPE, and under pipefail the check fails though the text is right (the
# scheduled job of 2026-12-10, 18830290633).
section() { # NAMESPACE: the output's section of NAMESPACE
  awk -v h="===== namespace $1" '$0 == h { f = 1; next } /^===== / { f = 0 } f' "$work/out"
}
signin_section() { sed -n '/^===== sign-in and settings push$/,/^=== deploy\/diagnose.sh: done in /p' "$work/out"; }

run
[ "$rc" = 0 ] && ok "it exits 0 though kubectl is refused a namespace (Forbidden)" || fail "exit $rc: $(cat "$work/out")"
head -n1 "$work/out" | grep -q 'because the test job failed (#140)' &&
  ok "it says at the top what it is and why (#140)" || fail "its first line: $(head -n1 "$work/out")"
grep -qE '^=== deploy/diagnose.sh: done in [0-9]+s$' "$work/out" && [ "$(tail -n1 "$work/out" | cut -c1-28)" = "=== deploy/diagnose.sh: done" ] &&
  ok "it ends saying how long it took" || fail "no runtime line last: $(tail -n2 "$work/out")"
missing=
for ns in "${namespaces[@]}"; do
  grep -qx "===== namespace $ns" "$work/out" && grep -qx -- "--request-timeout=10s get rs,pods -n $ns -o wide" "$work/log" ||
    missing="$missing $ns"
done
[ -z "$missing" ] && [ "${#namespaces[@]}" -ge 4 ] &&
  ok "each of the ${#namespaces[@]} namespaces of operator.yaml has its ReplicaSets and pods listed (get rs,pods -o wide)" ||
  fail "not listed:$missing"
grep -q 'replicaset.apps/web-old-5f6b' <<<"$(section "$platform")" && grep -q 'pod/web-new-7c9d-x2 .*Init:CrashLoopBackOff' <<<"$(section "$platform")" &&
  ok "the listing shows the old ReplicaSet beside the new one's pod not Ready" || fail "listing: $(section "$platform")"
grep -q "$forbidden: the deploy account may not read its ReplicaSets or pods here (deploymentproxy binds it there: tacplus-dev/deploymentproxy#39)" <<<"$(section "$forbidden")" &&
  grep -q 'Error from server (Forbidden)' <<<"$(section "$forbidden")" &&
  ok "a namespace the deploy account is refused is named, with kubectl's refusal" || fail "forbidden: $(section "$forbidden")"
[ "$(grep -c -- " -n $forbidden " "$work/log")" = 3 ] && [ "$(section "$forbidden" | grep -c 'the deploy account may not read')" = 3 ] &&
  ok "a refused read does not skip the namespace's others: rs,pods, events and pods each tried, each refusal named" ||
  fail "in $forbidden: $(grep -- " -n $forbidden " "$work/log")"
[ "$(grep -n "===== namespace ${namespaces[2]}" "$work/out" | cut -d: -f1)" -gt "$(grep -n "===== namespace $forbidden" "$work/out" | cut -d: -f1)" ] 2>/dev/null &&
  grep -qx -- "--request-timeout=10s get pods -n ${namespaces[-1]} -o json" "$work/log" &&
  ok "after a refused namespace it goes on to the next" || fail "it stopped at $forbidden: $(tail -n5 "$work/out")"
grep -q 'event-40$' <<<"$(section "$platform")" && grep -q 'event-11$' <<<"$(section "$platform")" && ! grep -q 'event-10$' <<<"$(section "$platform")" &&
  grep -q 'LAST SEEN' <<<"$(section "$platform")" &&
  ok "the last 30 events, by time, with their header" || fail "events: $(section "$platform" | grep -iE 'event|last seen')"

[ "$(grep ' describe ' "$work/log")" = "--request-timeout=10s describe pod -n $platform web-new-7c9d-x2
--request-timeout=10s describe pod -n $platform oauth0-r-9k" ] &&
  ok "only the pod not Ready and the Ready one restarted within the hour are described (not the Ready one, not the one restarted days ago, not the Succeeded one)" ||
  fail "describe calls: $(grep describe "$work/log")"
grep -q -- "--- Ready, but restarted within the last 60 min (33 restarts in all): kubectl describe pod oauth0-r-9k (environment values redacted)" "$work/out" &&
  grep -q -- '--- not Ready: kubectl describe pod web-new-7c9d-x2' "$work/out" && ! grep -q 'old-ok-2b' "$work/out" &&
  ok "a restarted pod's heading says so, with its restart count; the pod not Ready keeps its heading" ||
  fail "headings: $(grep -- '--- .*describe pod' "$work/out")"
grep -q '^ *FOO: <redacted>$' "$work/out" && grep -q '^ *PEM: <redacted>$' "$work/out" && grep -q '^ *BAR: <redacted>$' "$work/out" &&
  grep -q '^ *EMPTY: <redacted>$' "$work/out" && grep -q '^ *POD_IP: <redacted>$' "$work/out" &&
  ok "describe's Environment names are kept, their values <redacted>" || fail "environment: $(grep -A8 'Environment:$' "$work/out")"
grep -q '^ *app-config: <redacted>$' "$work/out" && ! grep -q 'ConfigMap  Optional' "$work/out" &&
  ok "Environment Variables from: names kept, the rest <redacted>" || fail "env from: $(grep -A2 'Variables from' "$work/out")"
leaked=$(grep -E 'supersecretvalue|secondlinesecret|BEGIN KEY|web-db|annotatedsecretvalue|jsonsecretvalue|restartedsecretvalue' "$work/out")
[ -z "$leaked" ] && ok "no environment value is printed: describe's, a multi-line one's, the last applied configuration's, the pods' JSON" ||
  fail "printed: $leaked"
grep -q '^ *Environment: *<none>$' "$work/out" && grep -q '^ *Mounts:$' "$work/out" && grep -q '/tls from tls (ro)' "$work/out" &&
  grep -q 'Back-off restarting failed container migrate' "$work/out" &&
  ok "the rest of describe is printed as it is" || fail "describe: $(section "$platform")"

want=$(for c in migrate app; do
  echo "--request-timeout=10s logs -n $platform web-new-7c9d-x2 -c $c --tail=80"
  echo "--request-timeout=10s logs -n $platform web-new-7c9d-x2 -c $c --previous --tail=80"; done
  echo "--request-timeout=10s logs -n $platform oauth0-r-9k -c app --tail=80"
  echo "--request-timeout=10s logs -n $platform oauth0-r-9k -c app --previous --tail=80"
  echo "--request-timeout=10s logs -n $platform kernel-0 --tail=5000"
  echo "--request-timeout=10s logs -n $tenant stratum-alpha-0 --tail=5000"
  echo "--request-timeout=10s logs -n $platform deployment/oauth0 --tail=5000")
[ "$(grep ' logs ' "$work/log")" = "$want" ] &&
  ok "only the expected logs are read: current and previous --tail=80 for each diagnosed container, --tail=5000 for kernel, Stratum and oauth0" ||
  fail "logs calls: $(grep ' logs ' "$work/log")"
grep -q '| launcher: health: 127.0.0.1:8444 not serving for 5m0s' "$work/out" &&
  ok "the restarted pod's previous run's log is printed (why the launcher killed it)" || fail "restarted logs: $(grep -A1 'oauth0-r-9k/app (previous' "$work/out")"
grep -q 'logs web-new-7c9d-x2/app (previous run, last 80 lines)' "$work/out" && grep -q '| app: the run that ended: no certificate' "$work/out" &&
  grep -q '| app: the run that is: waiting for kernel' "$work/out" && grep -q 'logs web-new-7c9d-x2/migrate (current run' "$work/out" &&
  ok "the logs are printed, each container and run named" || fail "logs: $(section "$platform")"
grep -q '(none: .*previous terminated container "migrate"' <<<"$(grep -A1 'logs web-new-7c9d-x2/migrate (previous run' "$work/out")" &&
  ! grep -q 'may not read the logs' "$work/out" &&
  ok "a container with no previous run says so, harmlessly" || fail "no previous: $(grep -A2 'migrate (previous' "$work/out")"

signin=$(signin_section)
[ "$(grep -Fxc '===== sign-in and settings push' "$work/out")" = 1 ] &&
  [ "$(grep '^===== ' "$work/out" | tail -n2)" = "===== namespace ${namespaces[-1]}
===== sign-in and settings push" ] && grep -q '^=== deploy/diagnose.sh: done in ' <<<"$signin" &&
  ok "one sign-in section follows the last namespace and precedes the done line" || fail "sign-in section order"
kernel=$(awk '/^  --- / { k = /^  --- kernel-0 /; next } k' <<<"$signin")
expected=$(grep -E '^(1[1-9]|2[0-9]|30) ' "$work/kernel" | sed 's/^25 .*/25 refused the session: <redacted> <redacted>/; s/^/    | /')
grep -Fxq "  --- kernel-0 ($platform): configpush, refused sign-ins (last 20 matching lines of the last 5000)" <<<"$signin" &&
  [ "$kernel" = "$expected" ] && ! grep -Fq -e "$jwt" -e "$opaque" "$work/out" &&
  ok "kernel prints matches 11 through 30 in order, with the JWT and long opaque value redacted" || fail "kernel matches: $kernel"
grep -Fxq '    | configpush: the owner admitted the stream' <<<"$(grep -A1 -F -- "--- stratum-alpha-0 ($tenant):" <<<"$signin")" &&
  grep -Fxq '    | callback: kernel refused the session' <<<"$(grep -A1 -F -- "--- deployment/oauth0 ($platform):" <<<"$signin")" &&
  ! grep -Fq 'noise:' <<<"$signin" &&
  ok "Stratum and oauth0 show their matching lines and omit noise" || fail "Stratum and oauth0 matches: $signin"
! grep -Fq " logs -n $forbidden " "$work/log" && ok "no Stratum read after pod discovery was refused" || fail "logs in $forbidden"

asked=$(grep -iE 'secret|configmap|yaml|-o json .*-l|get all' "$work/log")
unexpected=$(grep -Fvx -f <(echo "$want") "$work/log" | grep -vE '^--request-timeout=10s (get (rs,pods|events|pods) -n|describe pod -n) ')
[ -z "$asked" ] && [ -s "$work/log" ] && [ -z "$unexpected" ] &&
  ok "kubectl is asked for no Secret, no ConfigMap, no YAML: only rs,pods, events, pods' JSON, describe pod and logs" ||
  fail "kubectl asked: $asked $unexpected"
! grep -iq secret "$work/log" && ! grep -qw exec "$work/log" &&
  ok "no kubectl call contains secret or invokes exec" || fail "unexpected secret or exec call"

run "$tenant" "$forbidden"
signin=$(signin_section)
[ "$(grep -A1 -F -- "  --- deployment/oauth0 ($tenant):" <<<"$signin")" = "  --- deployment/oauth0 ($tenant): kernel refused the session (last 20 matching lines of the last 5000)
    (no matching line)" ] && [ "$(grep -Fxc '    (no matching line)' <<<"$signin")" = 2 ] &&
  ! grep -q 'stratum-alpha-0' <<<"$signin" &&
  ok "the first namespace argument is the platform, and successful reads without matches say so" || fail "explicit namespaces: $signin"

STUB_FAIL_ALL=1 run
[ "$rc" = 0 ] && grep -q "${namespaces[-1]}: its ReplicaSets or pods cannot be read" "$work/out" &&
  grep -qE '^=== deploy/diagnose.sh: done in [0-9]+s$' "$work/out" &&
  ok "it exits 0, every namespace said, when kubectl fails on every call" || fail "every call failing: exit $rc: $(tail -n5 "$work/out")"
signin=$(signin_section)
grep -Fxq "  $platform: the logs of kernel-0 cannot be read:" <<<"$signin" &&
  grep -Fxq "  $platform: the logs of deployment/oauth0 cannot be read:" <<<"$signin" &&
  [ "$(grep -Fc 'The connection to the server localhost:8080 was refused' <<<"$signin")" = 2 ] &&
  ok "the sign-in section names both failed log reads when pod discovery also failed" || fail "failed sign-in reads: $signin"

[ "$failed" = 0 ] && echo "all passed" || { echo "diagnose tests failed"; exit 1; }
