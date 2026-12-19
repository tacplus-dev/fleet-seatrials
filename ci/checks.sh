#!/usr/bin/env bash
# Copyright (c) 2026 Jody Scott
# SPDX-License-Identifier: Apache-2.0
#
# The repository's script tests, every *_test.sh, the public roots file's check
# (deploy/public-roots.sh --check, tacplus-dev/tacplus#1300) and the secrets scan
# (ci/secrets.sh): the deploy pipeline's checks stage and the local gate. Need
# bash, git, jq, yq, opa, gitleaks, tacplus and govulncheck (ci/tools.sh builds
# these into bin/), go, python3 and openssl.
#
#   ci/checks.sh
set -uo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
failed=0
for t in "$here"/ci/*_test.sh "$here"/deploy/*_test.sh "$here"/images/*_test.sh "$here"/test-idp/*_test.sh; do
  echo "== ${t#"$here"/}"
  "$t" || failed=1
done
echo "== deploy/public-roots.sh --check"
"$here/deploy/public-roots.sh" --check || failed=1
echo "== ci/secrets.sh"
"$here/ci/secrets.sh" || failed=1
[ "$failed" = 0 ] && echo "all checks passed" || { echo "checks failed"; exit 1; }
