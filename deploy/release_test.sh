#!/usr/bin/env bash
# Copyright (c) 2026 Jody Scott
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail
cd "$(dirname "$0")/.."
for policy in '{}' '{"requester_may_watch":false,"platform_services":[],"tenant_services":[]}'; do
  jq -n --argjson roles "$policy" '{trace_roles:$roles}' | jq -ef deploy/trace-roles.jq >/dev/null
done
for policy in 'null' '{"requesterMayWatch":true}' '{"tenantServices":["skipper"]}' \
    '{"platformServices":["admiral"]}' '{"requester_may_watch":false,"requesterMayWatch":true}' \
    '{"requester_may_watch":true}' '{"tenant_services":["skipper"]}' '{"platform_services":null}'; do
  if jq -n --argjson roles "$policy" '{trace_roles:$roles}' | jq -ef deploy/trace-roles.jq >/dev/null; then
    echo "accepted nonempty or malformed trace policy $policy"; exit 1
  fi
done
if echo '{"trace_roles":{},"traceRoles":{"requesterMayWatch":true}}' | jq -ef deploy/trace-roles.jq >/dev/null; then
  echo "accepted conflicting trace role spellings"; exit 1
fi
report=$(mktemp)
trap 'rm -f "$report"' EXIT
yq -o=json 'explode(.) | .tests' deploy/e2e.yaml | jq 'map({name,status:"passed"})' >"$report"
deploy/release.sh "$report"
# A later success must never hide an earlier failed sign-in.
if jq 'map(if .name=="signin/microsoft-session" then .status="failed" else . end), .' "$report" | deploy/release.sh -; then
  echo "accepted a failed report followed by a passing one"; exit 1
fi
if jq 'INDEX(.name)' "$report" | deploy/release.sh -; then
  echo "accepted an object instead of a report array"; exit 1
fi
jq 'map(if .name=="release/trace-disabled" then .name="release/trace-denied" else . end)' "$report" |
  if deploy/release.sh -; then echo "accepted a watch-only report"; exit 1; fi
if jq 'map(select(.name!="release/trace-disabled"))' "$report" | deploy/release.sh -; then
  echo "accepted missing release/trace-disabled"; exit 1
fi
for status in failed skipped; do
  if jq --arg status "$status" 'map(if .name=="release/trace-disabled" then .status=$status else . end)' "$report" | deploy/release.sh -; then
    echo "accepted $status release/trace-disabled"; exit 1
  fi
done
for item in stratum/durability-levels doppelganger/personal-context release/trace-disabled signin/google-session signin/microsoft-session kernel/signin-without-stratum; do
  jq --arg item "$item" 'map(if .name==$item then .status="waiting" else . end)' "$report" |
    if deploy/release.sh -; then echo "accepted waiting $item"; exit 1; fi
done
jq 'map(select(.name!="doppelganger/personal-context"))' "$report" |
  if deploy/release.sh -; then echo "accepted missing case"; exit 1; fi
jq 'map(if .name | startswith("trace/") then .status="waiting" else . end)' "$report" | deploy/release.sh -
jq 'map(if .name=="trace/two-terminal" then .status="failed" else . end)' "$report" |
  if deploy/release.sh -; then echo "accepted trace failure"; exit 1; fi
