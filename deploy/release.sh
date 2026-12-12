#!/usr/bin/env bash
# Copyright (c) 2026 Jody Scott
# SPDX-License-Identifier: Apache-2.0
# 3.0 requires every case except the two 3.1 trace scenarios. Never excuse a failure.
set -euo pipefail
yq -e '.trace_roles.requester_may_watch == false and (.trace_roles.tenant_services | length) == 0 and (.trace_roles.platform_services | length) == 0' deploy/bootstrap/services/kernel.yaml >/dev/null
expected=$(yq -o=json 'explode(.) | .tests[].name' deploy/e2e.yaml | jq -sc 'sort')
jq -e --argjson expected "$expected" '
  (map(.name) | sort) == $expected and
  all(.[]; .status == "passed" or
    (.status == "waiting" and (.name == "trace/two-terminal" or .name == "trace/nothing-retained")))
' "$1" >/dev/null || { echo "3.0 requires a complete passing report including recovery and personal context" >&2; exit 1; }
