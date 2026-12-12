#!/usr/bin/env bash
# Copyright (c) 2026 Jody Scott
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
report=$(mktemp)
trap 'rm -f "$report"' EXIT
yq -o=json 'explode(.) | .tests' deploy/e2e.yaml | jq 'map({name,status:"passed"})' >"$report"
deploy/release.sh "$report"
for item in redo/durability-levels doppelganger/personal-context release/trace-denied signin/google-session; do
  jq --arg item "$item" 'map(if .name==$item then .status="waiting" else . end)' "$report" |
    if deploy/release.sh -; then echo "accepted waiting $item"; exit 1; fi
done
jq 'map(select(.name!="doppelganger/personal-context"))' "$report" |
  if deploy/release.sh -; then echo "accepted missing case"; exit 1; fi
jq 'map(if .name | startswith("trace/") then .status="waiting" else . end)' "$report" | deploy/release.sh -
jq 'map(if .name=="trace/two-terminal" then .status="failed" else . end)' "$report" |
  if deploy/release.sh -; then echo "accepted trace failure"; exit 1; fi
