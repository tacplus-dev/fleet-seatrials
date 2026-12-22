#!/usr/bin/env bash
# Copyright (c) 2026 Jody Scott
# SPDX-License-Identifier: Apache-2.0
#
# The test job sets each tenant's sign-in settings (#139). Kernel refuses a sign-in into a tenant it holds none
# for. It keeps them in the tenant's config on its own disk (kernel#134), so a restarted kernel signs people in
# without the tenant's Stratum. They come from here, never from generate, apply or client-steps.
#
# As the fleet's root credential, which the job already holds (ci_crypto root), for each tenant of operator.yaml:
#
#   seatrials tenant admin /tenants/T admin-T      the tenant's admin pair, once: kernel takes no config without
#                                                  one. Its key is a secret (ci_crypto admins). Nothing signs in with it here.
#   seatrials tenant settings /tenants/T FILE      TenantAdmin.UpdateTenantConfig, with the rest of the config as read
#
# A run that finds both stored writes nothing. On a fresh install this is what opens sign-in, so a failed write
# fails the job, after the suite. The sign-in items and trace/two-terminal's sign-in of ada need it: writing in a
# ready check would leave a refused write WAITING and the job green.
#
#   deploy/tenant-settings.sh          # needs bin/seatrials, jq, yq and the credentials from ci_crypto root and admins
#   deploy/tenant-settings.sh ran      # this job tried the write; the sign-in items may run
#   deploy/tenant-settings.sh written  # both tenants' settings are stored, else the reason they are not
set -euo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
op=$here/deploy/bootstrap/operator.yaml

# Kernel's own test tenants' values (server/src/test/.../TestTenants.java, signInSettings). The claim
# matchers admit any verified alpha.test or beta.test person, hence AUTOMATIC. The merge redirect and
# registration grace each last 30 days, a proof a day and the DNS lapse grace a week. Kernel does not yet
# enforce these durations (kernel PROPOSALS, #26), but validation requires positive proof age and DNS grace.
# No domains: once kernel enforces registration, registering Jody's real seabeam.net for alpha would suspend
# personal links from it, and nobody would verify the .test domains (a question for Jody). No idp: the test
# IdP's realms stand in for public providers, not a company IdP. Token lifetimes are the deployment's.
signin='{"join_mode":"JOIN_MODE_AUTOMATIC","merge_redirect_seconds":"2592000","registration_grace_seconds":"2592000",
  "max_proof_age_seconds":"86400","dns_lapse_grace_seconds":"604800"}'

home=${SEATRIALS_HOME:-}
marker=$home/tenant-settings
missing="the tenant-settings step did not run in this job (deploy/tenant-settings.sh, the test job writes each tenant's sign-in settings before the suite)"
case "$#:${1:-}" in
  0:) ;;
  1:ran|1:written)
    if [ -n "$home" ]; then
      [ ! -f "$marker.ok" ] || exit 0
      if [ -f "$marker.failed" ]; then
        [ "$1" != ran ] || exit 0
        cat "$marker.failed" >&2; exit 1
      fi
    fi
    echo "$missing" >&2; exit 1 ;;
  *) echo "usage: $0 [ran|written]" >&2; exit 2 ;;
esac

: "${SEATRIALS_HOME:?no SEATRIALS_HOME: ci_crypto root places the root credential there}"
mkdir -p "$home"
rm -f "$marker.ok" "$marker.failed"
die() { echo "tenant-settings: $*" > "$marker.failed"; cat "$marker.failed" >&2; exit 1; }
trap 'die "write failed at line $LINENO"' ERR
[ -s "$home/root.cred.json" ] || die "no root credential in $home/root.cred.json: ci_crypto root places it (the secret fleet-root-cred-seatrials)"

# step ARG...: the client's answer in out. Keep the refusal in this job's marker: a sign-in item that
# needs the write reports that error.
step() {
  out=$(seatrials "$@" 2>&1) ||
    die "seatrials $* failed: $(jq -r '.error // empty' <<<"$out" 2>/dev/null || head -c 300 <<<"$out")"
}

step login --as root
step tenant list /tenants
listed=$out
tenants=$(yq -er '.tenants[]' "$op") || die "cannot read tenants from $op"
while IFS= read -r tenant; do
  tid=$(tenant="$tenant" yq -er '.tenant_ids[strenv(tenant)]' "$op") && [ -n "$tid" ] || die "$tenant: no tid in $op"
  got=$(jq -r --arg name "$tenant" '[.tenants[]? | select(.name == $name) | .tid] | join(" ")' <<<"$listed")
  [ "$got" = "$tid" ] || die "$tenant: kernel lists tid ${got:-none}, operator.yaml names $tid"
  admin=admin-$tenant
  [ -s "$home/$admin.cred.json" ] ||
    die "no credential in $home/$admin.cred.json: ci_crypto admins reads the secret ${FLEET_ADMIN_CRED_SECRET_PREFIX:-fleet-admin-cred}-$tenant-seatrials"
  step tenant admin "/tenants/$tenant" "$admin"

  oauth=$here/deploy/bootstrap/tenants/$tenant/oauth.yaml
  providers=$({ yq -o=json '.claim_matchers // []' "$oauth" | jq -ce '
    "https://idp.test.tacplus.dev:8443/realms/" as $realm
    | map(.provider_issuer_url // "" |
        if . == "https://accounts.google.com" or . == ($realm + "google") then "PROVIDER_GOOGLE"
        elif startswith("https://login.microsoftonline.com/") or . == ($realm + "microsoft") then "PROVIDER_MICROSOFT"
        elif . == "https://appleid.apple.com" or . == ($realm + "apple") then "PROVIDER_APPLE"
        else error("unknown provider issuer [\(.)]") end)
    | unique | if length == 0 then error("no providers") else . end'; } 2>&1) ||
    die "$tenant: $oauth: $providers"

  file=$home/settings-$tenant.json
  jq -n --argjson signin "$signin" --argjson providers "$providers" '{signin:($signin + {providers:$providers})}' > "$file"
  step tenant settings "/tenants/$tenant" "$file"
  written=$(jq -r '.written // empty' <<<"$out")
  [[ "$written" =~ ^(updated|unchanged)$ ]] || die "$tenant ($tid): seatrials tenant settings answered written ${written:-none}, not updated or unchanged"
  echo "tenant-settings: $tenant ($tid): providers $(jq -r 'join(", ")' <<<"$providers"), $written"
done <<<"$tenants"
: > "$marker.ok"
