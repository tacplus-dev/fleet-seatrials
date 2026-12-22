#!/usr/bin/env bash
# Copyright (c) 2026 Jody Scott
# SPDX-License-Identifier: Apache-2.0
#
# Tests deploy/e2e.sh, the functional end-to-end suite's runner, on manifests
# of stub tests: every item is reported by name as passed, failed or waiting
# (with the issues it waits on), never left out; one failure fails the suite
# and the rest still run; an item that neither runs nor waits, a malformed
# issue reference, a name used twice or no owner/repo owner is a manifest
# error; E2E_RESULTS has every item's result with its owner (#112); an item that waits
# runs once its `ready` check passes; the JUnit report holds one testcase per
# item. Then the repository's own manifest, deploy/e2e.yaml: well formed, and
# naming every capability the SeaBeam gate needs (#17).
#
#   deploy/e2e_test.sh
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

failures=0
# run NAME WANT(pass|fail|error) MANIFEST EXPECT... : each EXPECT must be in the output.
run() {
  local name=$1 want=$2 manifest=$3 out status e; shift 3
  out=$(E2E_MANIFEST=$manifest E2E_JUNIT=$work/junit.xml "$here/e2e.sh" 2>&1)
  status=$?
  case $want in
    pass) [ "$status" = 0 ] ;; fail) [ "$status" = 1 ] ;; error) [ "$status" = 2 ] ;;
  esac || { echo "FAIL $name: status=$status, want $want; out=[$out]"; failures=$((failures + 1)); return; }
  for e in "$@"; do
    [[ "$out" == *"$e"* ]] || { echo "FAIL $name: no [$e] in out=[$out]"; failures=$((failures + 1)); return; }
  done
  echo "ok   $name"
}
# junit NAME JQ-FILTER: the JUnit report of the last run, as JSON (yq), passes the filter.
junit() {
  if [ "$(yq -p=xml -o=json '.' "$work/junit.xml" | jq "$2")" = true ]; then echo "ok   $1"
  else echo "FAIL $1: $(cat "$work/junit.xml")"; failures=$((failures + 1)); fi
}

cat > "$work/good.yaml" <<'EOF'
tests:
  - name: platform/up
    what: the stub passes
    owner: tacplus-dev/fleet-seatrials
    run: echo all fine
  - name: records/get
    what: waits on the client
    owner: tacplus-dev/fleet-seatrials
    waits_on: ["#14"]
  - name: tenants/cross-tenant-s2s
    what: waits on two issues, one elsewhere
    owner: tacplus-dev/fleet-seatrials
    waits_on: ["#14", tacplus-dev/tacplus#258]
EOF
run "passed and waiting items, each by name" pass "$work/good.yaml" \
  "PASS     platform/up" "WAITING  records/get: waits on #14" \
  "WAITING  tenants/cross-tenant-s2s: waits on #14, tacplus-dev/tacplus#258" \
  "1 passed, 0 failed, 2 waiting"
run "a passing item's output is in the report" pass "$work/good.yaml" "         all fine"
junit "the JUnit report: one testcase per item, the waiting ones skipped" \
  '.testsuites.testsuite["+@tests"] == "3" and .testsuites.testsuite["+@skipped"] == "2"
   and ([.testsuites.testsuite.testcase[] | .["+@name"]] == ["platform/up", "records/get", "tenants/cross-tenant-s2s"])
   and (.testsuites.testsuite.testcase[1].skipped["+@message"] == "waits on #14")'

# A green suite cannot excuse a missing report. Directories refuse file writes even as root.
mkdir "$work/blocked" "$work/partial.lines"
E2E_RESULTS=$work/blocked run "cannot write the results" fail "$work/good.yaml"
E2E_RESULTS=$work/partial run "cannot stage the results" fail "$work/good.yaml"
if E2E_MANIFEST=$work/good.yaml E2E_JUNIT=$work/blocked "$here/e2e.sh" >/dev/null 2>&1; then
  echo "FAIL missing JUnit report accepted"; failures=$((failures + 1))
else echo "ok   cannot write the JUnit report"; fi

cat > "$work/fail.yaml" <<'EOF'
tests:
  - name: platform/broken
    what: fails, saying why
    owner: tacplus-dev/fleet-seatrials
    run: echo "FAIL the gateway is down"; exit 1
  - name: platform/after
    what: still runs
    owner: tacplus-dev/fleet-seatrials
    run: "true"
EOF
run "one failure fails the suite, and the next item still runs" fail "$work/fail.yaml" \
  "FAIL     platform/broken" "         FAIL the gateway is down" "PASS     platform/after" "1 passed, 1 failed, 0 waiting"
junit "the JUnit report: the failure with its output" \
  '.testsuites.testsuite["+@failures"] == "1" and (.testsuites.testsuite.testcase[0].failure["+content"] | test("the gateway is down"))'

cat > "$work/ready.yaml" <<'EOF'
tests:
  - name: signin/ready
    what: its issue is done here
    owner: tacplus-dev/fleet-seatrials
    waits_on: ["#27"]
    ready: "true"
    run: echo signed in
  - name: signin/not-ready
    what: not yet
    owner: tacplus-dev/fleet-seatrials
    waits_on: ["#27"]
    ready: echo "no TEST_IDP_SEED here"; false
    run: echo never; exit 1
EOF
run "an item whose ready check passes runs; one whose check fails waits, saying why" pass "$work/ready.yaml" \
  "PASS     signin/ready" "WAITING  signin/not-ready: waits on #27 (no TEST_IDP_SEED here)" "1 passed, 0 failed, 1 waiting"

cat > "$work/neither.yaml" <<'EOF'
tests:
  - name: records/get
    what: neither runs nor waits
    owner: tacplus-dev/fleet-seatrials
EOF
run "an item that neither runs nor waits is a manifest error" error "$work/neither.yaml" "records/get: neither run nor waits_on"

cat > "$work/badref.yaml" <<'EOF'
tests:
  - name: records/get
    what: a bad reference
    owner: tacplus-dev/fleet-seatrials
    waits_on: [the client]
EOF
run "a waits_on that is not an issue reference is a manifest error" error "$work/badref.yaml" \
  "records/get: waits_on [the client] is not #N or owner/repo#N"

cat > "$work/twice.yaml" <<'EOF'
tests:
  - name: platform/up
    what: one
    owner: tacplus-dev/fleet-seatrials
    run: "true"
  - name: platform/up
    what: two
    owner: tacplus-dev/fleet-seatrials
    run: "true"
EOF
run "a name used twice is a manifest error" error "$work/twice.yaml" "platform/up: named twice"

cat > "$work/nowhat.yaml" <<'EOF'
tests:
  - name: platform/up
    owner: tacplus-dev/fleet-seatrials
    run: "true"
EOF
run "an item that does not say what it proves is a manifest error" error "$work/nowhat.yaml" "platform/up: no what"

# Each item names the component that owns it (#112): the heads run files its failure there.
cat > "$work/noowner.yaml" <<'EOF'
tests:
  - name: platform/up
    what: nobody's
    run: "true"
EOF
run "an item with no owner is a manifest error" error "$work/noowner.yaml" "platform/up: no owner (owner/repo"
cat > "$work/badowner.yaml" <<'EOF'
tests:
  - name: platform/up
    what: an owner that is no repository
    owner: the gateway
    run: "true"
EOF
run "an owner that is not owner/repo is a manifest error" error "$work/badowner.yaml" "platform/up: owner [the gateway] is not owner/repo"

# E2E_RESULTS: every item's result, its owner and its output, as JSON, for the heads run's report (#112).
cat > "$work/results.yaml" <<'EOF'
tests:
  - name: platform/up
    what: the stub passes
    owner: tacplus-dev/kernel
    run: echo all fine
  - name: platform/broken
    what: fails, saying why
    owner: tacplus-dev/gateway
    run: echo "backend unavailable"; exit 1
  - name: records/get
    what: waits on the client
    owner: tacplus-dev/stratum
    waits_on: ["#14"]
EOF
E2E_MANIFEST=$work/results.yaml E2E_RESULTS=$work/results.json "$here/e2e.sh" >/dev/null 2>&1
if [ "$(jq -c 'map([.name, .owner, .status, .output, .reason])' "$work/results.json" 2>&1)" = \
  '[["platform/up","tacplus-dev/kernel","passed","all fine",""],["platform/broken","tacplus-dev/gateway","failed","backend unavailable",""],["records/get","tacplus-dev/stratum","waiting","","waits on #14"]]' ] &&
  [ "$(jq -r '.[1].what' "$work/results.json")" = "fails, saying why" ]; then
  echo "ok   E2E_RESULTS: each item's name, what, owner, status, output and reason"
else
  echo "FAIL E2E_RESULTS: $(cat "$work/results.json" 2>&1)"; failures=$((failures + 1))
fi

# The repository's manifest: well formed (--list checks it and runs nothing),
# and every capability the SeaBeam gate names is an item (#17, Jody 2026-10-31
# and 2026-11-01).
out=$("$here/e2e.sh" --list 2>&1); status=$?
if [ "$status" != 0 ]; then echo "FAIL deploy/e2e.yaml is not well formed: $out"; failures=$((failures + 1))
else
  echo "ok   deploy/e2e.yaml is well formed"
  for want in platform/runtime-env platform/pods-ready tenants/pods-ready platform/gateway-cert platform/kernel-jwks platform/routing-policy \
    signin/providers-listed signin/google-session signin/microsoft-session signin/oidc-session \
    tenants/list tenants/routing-by-route-field tenants/cross-tenant-user-refused tenants/cross-tenant-service-refused \
    rpcs/through-gateway rpcs/s2s \
    records/get records/insert-if-absent records/replace-if-unchanged records/apply-across-maps records/watch-resume \
    members/two-tenants streams/end-at-token-expiry stratum/durability-levels doppelganger/personal-context release/trace-disabled kernel/restart-keeps-data kernel/signin-without-stratum trace/two-terminal trace/nothing-retained; do
    grep -qx "$want" <<<"$out" || { echo "FAIL deploy/e2e.yaml has no item $want"; failures=$((failures + 1)); }
  done
fi
# The RPC items (#88): none waits on #14, which closed, or on #88, which gave them their runs, or on
# tacplus-dev/tenantecho#19, whose test surface gave the record, member, stream, stratum and cross-tenant-service
# items theirs; each run of
# deploy/e2e-rpc.sh names one of its items; and the items that delete kernel's pods run last.
items=$(yq -o=json 'explode(.) | .tests' "$here/e2e.yaml")
stale=$(jq -r '.[] | select((.waits_on // []) | any(. == "#14" or . == "#88" or . == "tacplus-dev/tenantecho#19")) | .name' <<<"$items")
[ -z "$stale" ] && echo "ok   no item waits on #14, #88 or tacplus-dev/tenantecho#19" ||
  { echo "FAIL items wait on #14, #88 or tacplus-dev/tenantecho#19: $stale"; failures=$((failures + 1)); }
norun=$(jq -r '.[] | select(.name | test("^(records|members|streams|stratum)/|^tenants/cross-tenant-service-refused$")) | select((.run // "") == "") | .name' <<<"$items")
[ -z "$norun" ] && echo "ok   the record, member, stream, stratum and cross-tenant-service items each have a run" ||
  { echo "FAIL items with no run: $norun"; failures=$((failures + 1)); }
takes=$(grep -o '^items="[^"]*"' "$here/e2e-rpc.sh" | cut -d'"' -f2)
bad=$(jq -r '.[] | (.run // ""), (.ready // "") | scan("deploy/e2e-rpc\\.sh ([a-z0-9-]+)")[0]' <<<"$items" |
  grep -vxE "$takes")
[ -n "$takes" ] && [ -z "$bad" ] && echo "ok   every deploy/e2e-rpc.sh run names one of its items" ||
  { echo "FAIL deploy/e2e-rpc.sh items [$takes], the manifest asks for [$bad]"; failures=$((failures + 1)); }
# The event trace's items (#132) run, each behind its ready check, and wait on the halves and on #132.
trace=$(jq -r '.[] | select(.name | startswith("trace/")) | select((.run // "") == "" or (.ready // "") == ""
  or ((.waits_on // []) | (index("tacplus-dev/tacplus#265") and index("#132")) | not)) | .name' <<<"$items")
[ -z "$trace" ] && echo "ok   the trace items each have a run and a ready check, and wait on tacplus#265 and #132" ||
  { echo "FAIL trace items without a run, a ready check or tacplus#265 and #132: $trace"; failures=$((failures + 1)); }
# The tenant sessions wait for the seeds and for this job to have tried the write. A refusal fails their run.
signin=$(jq -r '.[] | select(.name == ("signin/google-session", "signin/microsoft-session", "kernel/signin-without-stratum"))
  | select(.waits_on != (["#27"] + if .name == "kernel/signin-without-stratum" then ["tacplus-dev/deploymentproxy#10"] else [] end) or ((.ready // "") | contains("deploy/tenant-settings.sh ran") | not)
    or ((.run // "") | startswith("deploy/tenant-settings.sh written &&") | not)) | .name' <<<"$items")
[ -z "$signin" ] && echo "ok   the tenant sign-in sessions wait on #27 and fail on a refused settings write" ||
  { echo "FAIL tenant sign-in sessions with the wrong waits, ready check or write check: $signin"; failures=$((failures + 1)); }
# #99's four cases fail in the gateway's route to a tenant's instance: they are the gateway's (#112).
gw=$(jq -r '[.[] | select(.name == ("tenants/routing-by-route-field", "tenants/cross-tenant-user-refused",
  "rpcs/through-gateway", "rpcs/s2s")) | .owner] | unique | join(" ")' <<<"$items")
[ "$gw" = tacplus-dev/gateway ] && echo "ok   #99's four gateway cases are owned by tacplus-dev/gateway" ||
  { echo "FAIL #99's four gateway cases are owned by [$gw]"; failures=$((failures + 1)); }
[ "$(jq -r '[.[] | select(.run) | .name][-2:] | join(" ")' <<<"$items")" = "kernel/restart-keeps-data kernel/signin-without-stratum" ] &&
  echo "ok   the two items that restart kernel run last" || { echo "FAIL the last two items that run are not the ones that restart kernel"; failures=$((failures + 1)); }

if [ "$failures" -gt 0 ]; then
  echo "$failures failed"; exit 1
fi
echo "all passed"
