#!/usr/bin/env bash
# Copyright (c) 2026 Jody Scott
# SPDX-License-Identifier: Apache-2.0
#
# The deploy pipeline's client-steps job (#77): the README's first-time client
# steps after an apply, from the pipeline, never a laptop, as the fleet's root
# credential, whose key only the pipeline holds (init-secrets made it into the
# Secret Manager secret fleet-root-cred-seatrials; ci_crypto root places it in
# SEATRIALS_HOME as seatrials-deploy). For each tenant operator.yaml names:
#
#   seatrials tenant list /tenants                       verify all configured IDs before any writes
#   seatrials keygen --tenant /tenants/T ci-T            a fresh pair of the pipeline's, each run
#   seatrials tenant cred --replace /tenants/T ci-T      installed in place of its earlier ci-T pairs
#   seatrials login --as ci-T; seatrials ping --as ci-T  served by /tenants/T's instance
#
# The ping's route field is ci-T's own tenant's tid, the tid claim kernel
# stamps on its token (kernel#32): the client sets it (#95), and a token with
# none fails the job here, saying so, before the ping is refused for it. The
# answer's served_by names the instance by its tenant's name or, as its SPIFFE
# id does since the fleet gateway (#73), by its tid
# (spiffe://tacplus.dev/tenants/<tid>/services/tenantecho): either is T's, and
# any other tenant's is not (#124).
#
# so any number of runs leaves one ci-T pair in each existing tenant, and
# keeps every other pair a tenant holds. The root credential must be the one
# operator.yaml's root_cred_pairs registers (the entry init-secrets printed,
# committed, then applied): otherwise it is refused before anything is asked.
# The client prints no private key or token, and neither does this.
#
#   deploy/client-steps.sh    # needs bin/seatrials, jq, yq and SEATRIALS_HOME/root.cred.json (ci_crypto root)
set -euo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
op=$here/deploy/bootstrap/operator.yaml
die() { echo "client-steps: $*" >&2; exit 1; }
say() { echo "client-steps: $*"; }

# An explicitly empty fixture has no CI pairs to install.
if yq -o=json '.tenants' "$op" | jq -e '. == []' >/dev/null; then
  say "no configured tenant fixtures"
  exit 0
fi
home=${SEATRIALS_HOME:?no SEATRIALS_HOME: ci_crypto root places the root credential there}
cred=$home/root.cred.json
[ -s "$cred" ] || die "no root credential in $cred: ci_crypto root places it (the secret fleet-root-cred-seatrials)"
id=$(jq -r '.pair_id // empty' "$cred") && [ -n "$id" ] || die "$cred holds no pair_id"
registered=$(yq -o=json '.root_cred_pairs // []' "$op" | jq -c --arg id "$id" '.[] | select(.id == $id) | .public_key')
[ -n "$registered" ] ||
  die "the root credential $id is not in deploy/bootstrap/operator.yaml's root_cred_pairs: commit the entry init-secrets printed in place of the one there; the next apply registers it"
jq -e --argjson reg "$registered" '.pair.public_key | .x == $reg.x and .y == $reg.y' "$cred" >/dev/null ||
  die "the root credential $id's public key is not the one deploy/bootstrap/operator.yaml registers for it"

# step ARG...: seatrials ARG..., its JSON answer in $out; a failure ends the job
# with the client's error.
step() {
  out=$(seatrials "$@" 2>&1) ||
    die "seatrials $* failed: $(jq -r '.error // empty' <<<"$out" 2>/dev/null || head -c 300 <<<"$out")"
}

step login --as root
say "signed in as the root credential $id"
# Only the provisioning service creates tenants. Check every configured
# name and immutable ID before replacing even the first test pair.
step tenant list /tenants
tenants=()
while IFS= read -r name; do tenants+=("$name"); done < <(yq '.tenants[]' "$op")
[ "${#tenants[@]}" -gt 0 ] || die "$op names no tenants"
for tenant in "${tenants[@]}"; do
  expected=$(yq ".tenant_ids.\"$tenant\" // \"\"" "$op")
  jq -e --arg name "$tenant" --arg tid "$expected" '
    [.tenants[]? | select(.name == $name)] | length == 1 and $tid != "" and .[0].tid == $tid
  ' <<<"$out" >/dev/null || die "/tenants/$tenant: missing or wrong tenant ID"
done
for tenant in "${tenants[@]}"; do
  ns=/tenants/$tenant name=ci-$tenant
  say "$ns: exists"
  step keygen --tenant "$ns" "$name"
  step tenant cred --replace "$ns" "$name"
  say "$ns: the pair $(jq -r '.cred_pair' <<<"$out") installed in place of its earlier $name pairs"
  step login --as "$name"
  tid=$(jq -r '.tid // empty' <<<"$out")
  [ -n "$tid" ] || die "$ns: the token of $name carries no tid claim: kernel stamps one on every tenant token (kernel#32), and the ping's route field is it"
  say "$ns: signed in as $name, tid $tid"
  step ping --as "$name" "client-steps $tenant"
  served=$(jq -r '.served_by // empty' <<<"$out")
  [[ "$served" =~ (^|[^a-z0-9-])tenants/($tenant|$tid)($|[^a-z0-9-]) ]] || die "$ns: ping served by ${served:-nobody}, not $tenant's"
  say "$ns: ping served by $served"
done
