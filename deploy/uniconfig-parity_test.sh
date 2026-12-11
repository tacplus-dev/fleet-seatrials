#!/usr/bin/env bash
# Copyright (c) 2026 Jody Scott
# SPDX-License-Identifier: Apache-2.0
#
# Run both offline renders with the real operator. A uni-only gateway setting
# changes the same kernel Secret as the public routes, which must still fail.
#
#   deploy/uniconfig-parity_test.sh
set -euo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
fail() { echo "FAIL  $*" >&2; exit 1; }
for tool in "${OPERATOR:-$here/bin/schematic-operator}" opa yq jq openssl; do
  command -v "$tool" >/dev/null || fail "missing required tool $tool"
done
umask 077
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
script=$here/deploy/uniconfig-parity.sh
run() {
  local edit=$1 want=$2 log=$3 status=0
  PARITY_EXTRA_SERVICE_EDIT=$edit "$script" > "$log" 2>&1 || status=$?
  if grep -Eq 'PRIVATE KEY|BEGIN' "$log"; then fail 'private key marker in output'; fi
  [[ $status = "$want" ]] || fail "parity with PARITY_EXTRA_SERVICE_EDIT=$edit returned $status (expected $want)"
}
run 0 0 "$tmp/log"
sed -n '/^Result  Check  Owner$/,$p' "$tmp/log" > "$tmp/summary"
while IFS= read -r finding; do
  grep -Fq -- "$finding" "$tmp/summary" || fail "missing summary finding: $finding"
done <<'FINDINGS'
REFUSED  assemble with tenants/alpha  kernel
REFUSED  validate services.kernel.trace_roles  operator (KernelSourceConfig)
OK  today drops trace_roles from kernel-0-config  operator (KernelSourceConfig)
REFUSED  validate without secret_versions.crypto  operator (Jody's Q4
DIFFERS  Secret/tac-seatrials/kernel-0-config namespace.rego loses four tenant rules  kernel
DIFFERS  StatefulSet/tac-seatrials/kernel pod template checksum/config-0 follows config.yaml  operator
SAME  all other manifest fields  fleet
OK  Apple key unrendered and both oauth pods reference oauth-pipeline-secrets  operator + fleet (signin-secrets.sh)
DIFFERS  tenant-routing lists four rules today and zero from uni-config  kernel
DIFFERS  four routed sign-ins lose their tenant and negative probes have no tenant  kernel
SAME  Entra re-auth with origin_tid still has no tenant  kernel
DIFFERS  gateway image edit changes both digests and only gateway objects  fleet
FINDINGS

# Read the removed rules in the unified diff, independent of the CLI and probes.
awk -F'"' '
  /^--- today\/namespace.rego$/ { policy = 1 }
  policy && /^-namespace :=/ { tenant = $2 }
  policy && /^-\tinput.claims.provider_iss/ { issuer = $2 }
  policy && /^-\tinput.claims\[/ { print tenant, issuer, $2, $4 }
  /^tenant-routing today/ { policy = 0 }
' "$tmp/log" > "$tmp/rules"
cat > "$tmp/expected" <<'RULES'
/tenants/alpha https://accounts.google.com email_domain seabeam.net
/tenants/alpha https://idp.test.tacplus.dev:8443/realms/google email_domain alpha.test
/tenants/beta https://idp.test.tacplus.dev:8443/realms/microsoft email_domain beta.test
/tenants/beta https://login.microsoftonline.com/common/v2.0 tid ec3604c3-01c7-4537-aa2b-c39874000664
RULES
cmp -s "$tmp/expected" "$tmp/rules" || fail 'namespace.rego diff must show the four removed rules'

run 1 1 "$tmp/edited"
grep -Fxq 'UNEXPECTED  Secret/tac-seatrials/kernel-0-config stringData config.yaml ["configs","gateway_config","health_poll_interval_seconds"]' \
  "$tmp/edited" || fail 'extra service edit must name the unexpected kernel Secret and field path'
grep -Fxq 'FAIL  all other manifest fields  fleet' "$tmp/edited" || fail 'unexpected difference missing from summary'
echo 'uniconfig parity tests passed (baseline and unexpected service edit)'
