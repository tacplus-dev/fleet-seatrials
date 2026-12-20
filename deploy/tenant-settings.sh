#!/usr/bin/env bash
# Copyright (c) 2026 Jody Scott
# SPDX-License-Identifier: Apache-2.0
#
# The e2e test job's tenant test client (#139). Kernel refuses a sign-in into a tenant it holds no settings
# for (kernel#70); only that tenant's Stratum pushes them to kernel. They come through the authorized tenant
# API (https://github.com/tacplus-dev/roadmap/blob/main/decisions/tenant-settings-writer-2026-12-08.md,
# Jody's December 9 clarification), never from generate, apply or client-steps.
#
# Root bootstraps the tenant's first admin-T pair once with TenantAdmin.UpdateTenantGrants (#142).
# Each job reads the same key from Secret Manager. As admin-T the client installs a fresh settings-T
# pair within the admin's own grants (kernel#35). The writer holds just the exact CREATE, GET and UPDATE
# tenant slice record grants. Every other pair is sent as read.
# As that writer the client calls stratum.SliceWriter.CreateTenantSliceRecord, then GetTenantSliceRecord and UpdateTenantSliceRecord
# on ALREADY_EXISTS. Any number of runs leaves one writer pair and one kernel settings record per tenant.
#
# The test job does this once before the suite: the two tenant sign-ins and trace/two-terminal's sign-in
# of ada need it. Writing in a ready check would leave a refused write WAITING and the job green.
#
#   deploy/tenant-settings.sh          # needs bin/seatrials, jq, yq and the credentials from ci_crypto root and admins
#   deploy/tenant-settings.sh ran      # this job tried the write; the sign-in items may run
#   deploy/tenant-settings.sh written  # both tenants' writes passed, else the reason they did not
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
# needs the write reports that error, including the grant for the RPC the client actually reached.
step() {
  local error grant
  out=$(seatrials "$@" 2>&1) || {
    error=$(jq -r '.error // empty' <<<"$out" 2>/dev/null || head -c 300 <<<"$out")
    if [[ "$error" == *PermissionDenied* ]]; then
      if [[ "$1 ${2:-}" == "tenant admin" ]]; then
        [[ "$error" == *"first admin pair once"* ]] ||
          error+="; kernel bootstraps the first admin pair once; if another key was installed, Jody must decide how to proceed"
      elif [[ "$1 ${2:-}" == "tenant settings-writer" ]]; then
        error+="; kernel TenantAdmin.UpdateTenantGrants needs KERNEL_TENANT_ADMIN_UPDATE_TENANT_GRANTS"
        error+="; the tenant admin's token must cover the old and new entitlements of each changed pair, including STRATUM_SLICE_WRITER_CREATE_TENANT_SLICE_RECORD, STRATUM_SLICE_WRITER_GET_TENANT_SLICE_RECORD and STRATUM_SLICE_WRITER_UPDATE_TENANT_SLICE_RECORD (kernel#35)"
      else
        case "$error" in
          *CreateTenantSliceRecord*) grant=STRATUM_SLICE_WRITER_CREATE_TENANT_SLICE_RECORD ;;
          *GetTenantSliceRecord*) grant=STRATUM_SLICE_WRITER_GET_TENANT_SLICE_RECORD ;;
          *UpdateTenantSliceRecord*) grant=STRATUM_SLICE_WRITER_UPDATE_TENANT_SLICE_RECORD ;;
          *) grant= ;;
        esac
        [ -z "$grant" ] || error+="; this call needs $grant"
        error+="; kernel's aud=stratum exchange keeps only grants its compiled catalog knows (kernel built on stratum 31349dc or later), and the gateway's stratum contract must carry SliceWriter"
      fi
    fi
    die "seatrials $* failed: $error"
  }
}

step login --as root
tenants=$(yq -er '.tenants[]' "$op") || die "cannot read tenants from $op"
while IFS= read -r tenant; do
  name=settings-$tenant
  tid=$(tenant="$tenant" yq -er '.tenant_ids[strenv(tenant)]' "$op") && [ -n "$tid" ] || die "$tenant: no tid in $op"
  admin=admin-$tenant
  [ -s "$home/$admin.cred.json" ] ||
    die "no credential in $home/$admin.cred.json: ci_crypto admins reads the secret ${FLEET_ADMIN_CRED_SECRET_PREFIX:-fleet-admin-cred}-$tenant-seatrials"
  step tenant admin "/tenants/$tenant" "$admin"
  step login --as "$admin"
  step tenant settings-writer --as "$admin" "/tenants/$tenant" "$name"
  step login --as "$name"
  got=$(jq -r '.tid // empty' <<<"$out")
  [ "$got" = "$tid" ] || die "$tenant: login --as $name returned tid ${got:-none}, operator.yaml names $tid"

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

  file=$home/$name.json
  jq -n --argjson signin "$signin" --argjson providers "$providers" '{signin:($signin + {providers:$providers})}' > "$file"
  step tenant settings --as "$name" --tenant "$tid" "$file"
  revision=$(jq -r '.revision // empty' <<<"$out")
  [[ "$revision" =~ ^[1-9][0-9]*$ ]] || die "$tenant ($tid): seatrials tenant settings returned revision ${revision:-none}, want a positive revision"
  written=$(jq -r .written <<<"$out"); durability=$(jq -r .durability <<<"$out")
  echo "tenant-settings: $tenant ($tid): providers $(jq -r 'join(", ")' <<<"$providers"), $written at revision $revision ($durability)"
done <<<"$tenants"
: > "$marker.ok"
