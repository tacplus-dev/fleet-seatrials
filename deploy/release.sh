#!/usr/bin/env bash
# Copyright (c) 2026 Jody Scott
# SPDX-License-Identifier: Apache-2.0
# 3.0 requires every case except the two 3.1 trace scenarios. Never excuse a failure.
set -euo pipefail
yq -o=json "." deploy/bootstrap/services/kernel.yaml | jq -ef deploy/trace-roles.jq >/dev/null
yq -e '.disable_trace_propagation == true' deploy/bootstrap/services/gateway.yaml >/dev/null
expected=$(yq -o=json 'explode(.) | .tests[].name' deploy/e2e.yaml | jq -sc 'sort')
jq -se --argjson expected "$expected" '
  select(length == 1) | .[0] |
  type == "array" and
  (map(.name) | sort) == $expected and
  all(.[]; .status == "passed" or
    (.status == "waiting" and (.name == "trace/two-terminal" or .name == "trace/nothing-retained")))
' "$1" >/dev/null || { echo "3.0 requires a complete passing report including recovery and personal context" >&2; exit 1; }
