#!/usr/bin/env bash
# Copyright (c) 2026 Jody Scott
# SPDX-License-Identifier: Apache-2.0
#
# Tests the test job's settings step (#139) with the fleet's own matchers and tids. The stub keeps each
# tenant's pairs and settings so a second run sees what the first wrote. A refused write must reach
# the sign-in items through written, while ran lets them run. No private key or token reaches either output.
#
#   deploy/tenant-settings_test.sh    # needs bash, jq and yq
set -uo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
failed=0
fail() { echo "FAIL $*"; failed=1; }
ok() { echo "ok   $*"; }

src=$work/src
home=$work/home
state=$work/state
mkdir -p "$src/bin" "$src/deploy/bootstrap" "$home" "$state/settings"
[ -x "$here/deploy/tenant-settings.sh" ] || { fail "deploy/tenant-settings.sh is missing or not executable"; exit 1; }
cp "$here/deploy/tenant-settings.sh" "$src/deploy/"
cp "$here/deploy/bootstrap/operator.yaml" "$src/deploy/bootstrap/"
for t in alpha beta; do
  mkdir -p "$src/deploy/bootstrap/tenants/$t" "$state/pairs/$t"
  cp "$here/deploy/bootstrap/tenants/$t/oauth.yaml" "$src/deploy/bootstrap/tenants/$t/"
  jq -nc --arg t "$t" '{tenant:("/tenants/"+$t),pair_id:("admin-"+$t+"-1"),key:{d:"ADMIN-PRIVATE-KEY"}}' > "$home/admin-$t.cred.json"
done
echo '{"tenant":"/","key":{"d":"ROOT-PRIVATE-KEY"}}' > "$home/root.cred.json"

# The client. Root does everything. Like kernel, settings refuses a tenant with no admin pair.
cat > "$src/bin/seatrials" <<'EOF'
#!/usr/bin/env bash
set -eu
echo "seatrials $*" >> "$STUB_CALLS"
err() { jq -nc --arg error "$*" '{error:$error}'; exit 1; }
home=${SEATRIALS_HOME:?} state=${STUB_STATE:?}
cmd=$1
[ "$1" != tenant ] || cmd="$1 $2"
[ "${STUB_FAIL:-}" != "$cmd" ] || err "rpc error: code = PermissionDenied desc = refused"
case "$cmd" in
  login)
    [ "$*" = "login --as root" ] && [ -s "$home/root.cred.json" ] || err "want login --as root"
    echo TOKEN-OF-root > "$home/root.token"
    echo '{"credential":"root","token_received":true,"namespace":"/"}' ;;
  "tenant list")
    [ "$*" = "tenant list /tenants" ] && [ -s "$home/root.token" ] || err "want tenant list as root"
    jq -nc --arg alpha "${STUB_ALPHA_TID-741kqltx}" '{tenants:([{name:"alpha",tid:$alpha},{name:"beta",tid:"ewqybj38"}] | map(select(.tid != "")))}' ;;
  "tenant admin")
    [ "$#" = 4 ] && [ -s "$home/root.token" ] && [ "$4" = "admin-${3#/tenants/}" ] || err "want tenant admin /tenants/T admin-T as root"
    pair=$state/pairs/${3#/tenants/}/$(jq -er .pair_id "$home/$4.cred.json")
    if [ -f "$pair" ]; then echo '{"exists":true}'; else : > "$pair"; echo '{"bootstrapped":true}'; fi ;;
  "tenant settings")
    [ "$#" = 4 ] && [ -s "$home/root.token" ] || err "want tenant settings /tenants/T FILE as root"
    t=${3#/tenants/} stored=$state/settings/${3#/tenants/}
    [ -n "$(ls "$state/pairs/$t")" ] || err "UpdateTenantConfig: rpc error: code = InvalidArgument desc = config must contain at least one cred_pair entitled to administer the tenant"
    written=unchanged
    cmp -s "$4" "$stored" || { cp "$4" "$stored"; written=updated; echo "wrote $t" >> "$STUB_CALLS"; }
    printf '{"tenant":"%s","written":"%s"}\n' "$3" "${STUB_WRITTEN-$written}" ;;
  *) err "unexpected seatrials $*" ;;
esac
EOF
chmod +x "$src/bin/seatrials"

# run [ARG...]: the step or one of its marker checks. Keep every call's output for the secret check,
# including failed calls and written's replay of a failure.
run() {
  local rc=0
  : > "$work/calls"
  PATH="$src/bin:$PATH" SEATRIALS_HOME=$home STUB_STATE=$state STUB_CALLS=$work/calls \
    "$src/deploy/tenant-settings.sh" "$@" > "$work/out" 2>&1 || rc=$?
  cat "$work/out" >> "$work/all"
  return "$rc"
}
stored() { # TENANT PROVIDER
  jq -e --arg p "$2" '. == {signin:{
    providers:[$p], join_mode:"JOIN_MODE_AUTOMATIC", merge_redirect_seconds:"2592000",
    registration_grace_seconds:"2592000", max_proof_age_seconds:"86400", dns_lapse_grace_seconds:"604800"}}' \
    "$state/settings/$1" >/dev/null
}

missing="the tenant-settings step did not run in this job (deploy/tenant-settings.sh, the test job writes each tenant's sign-in settings before the suite)"
for check in ran written; do
  run "$check"
  [ "$?" = 1 ] && grep -Fq "$missing" "$work/out" && ok "$check: no marker reports the step did not run" ||
    fail "$check: no marker"
done
if run; then
  stored alpha PROVIDER_GOOGLE && stored beta PROVIDER_MICROSOFT &&
    grep -Fqx 'tenant-settings: alpha (741kqltx): providers PROVIDER_GOOGLE, updated' "$work/out" &&
    grep -Fqx 'tenant-settings: beta (ewqybj38): providers PROVIDER_MICROSOFT, updated' "$work/out" &&
    [ -f "$state/pairs/alpha/admin-alpha-1" ] && [ -f "$state/pairs/beta/admin-beta-1" ] &&
    [ -f "$home/tenant-settings.ok" ] && run ran && run written &&
    ok "a fresh install: each tenant gets its admin pair, then its settings, ran and written pass" ||
    fail "first run: settings, output, pairs or markers"
else
  fail "first run failed: $(cat "$work/out")"
fi
# The next job has a home of its own, with only the secrets' credentials in it.
mkdir "$work/next" && cp "$home"/{root,admin-alpha,admin-beta}.cred.json "$work/next/"
home=$work/next
if run; then
  [ "$(grep -c ', unchanged$' "$work/out")" = 2 ] && ! grep -q '^wrote ' "$work/calls" && [ -f "$home/tenant-settings.ok" ] &&
    [ "$(ls "$state"/pairs/* | grep -c admin-)" = 2 ] &&
    ok "a second run writes nothing" || fail "second run: $(cat "$work/out" "$work/calls")"
else
  fail "second run failed: $(cat "$work/out")"
fi

mv "$home/admin-alpha.cred.json" "$work/saved-admin"
if FLEET_ADMIN_CRED_SECRET_PREFIX=custom run; then fail "missing admin passed"; else
  run written
  [ "$?" = 1 ] && grep -Fq 'custom-alpha-seatrials' "$work/out" && grep -Fq 'ci_crypto admins' "$work/out" &&
    ok "written names the missing admin secret and ci_crypto admins" || fail "missing admin: marker"
fi
mv "$work/saved-admin" "$home/admin-alpha.cred.json"

# A failed marker replaces a previous success; written must carry the client's refusal into the item verbatim.
for call in login "tenant list" "tenant admin" "tenant settings"; do
  : > "$home/tenant-settings.ok"
  if STUB_FAIL=$call run; then fail "refused $call passed"; continue; fi
  grep -q "seatrials $call .*failed: rpc error: code = PermissionDenied desc = refused" "$home/tenant-settings.failed" &&
    [ ! -e "$home/tenant-settings.ok" ] && ! run written && cmp -s "$home/tenant-settings.failed" "$work/out" && run ran &&
    ok "a refused $call fails the step: ran passes, written reports the refusal" || fail "refused $call: $(cat "$work/out")"
done
for tid in ewqybj38 ""; do
  if STUB_ALPHA_TID=$tid run; then fail "alpha listed with tid '$tid' passed"; else
    grep -Fq "alpha: kernel lists tid ${tid:-none}, operator.yaml names 741kqltx" "$work/out" &&
      ! grep -q '^seatrials tenant \(admin\|settings\) ' "$work/calls" &&
      ok "alpha listed with tid '${tid:-none}' fails before any write, naming both" || fail "wrong tid: $(cat "$work/out")"
  fi
done
if STUB_WRITTEN= run; then fail "an answer without written passed"; else
  grep -Fq 'answered written none' "$home/tenant-settings.failed" && ok "an answer that says no write state fails the step" || fail "no write state: reason"
fi
oauth=$src/deploy/bootstrap/tenants/alpha/oauth.yaml
yq -i '.claim_matchers[0].provider_issuer_url = "https://other.invalid"' "$oauth"
if run; then fail "unknown issuer passed"; else
  grep -Fq 'https://other.invalid' "$home/tenant-settings.failed" && ok "an unknown issuer fails, naming it" || fail "unknown issuer: reason"
fi
echo 'claim_matchers: []' > "$oauth"
if run; then fail "no providers passed"; else
  grep -qi 'no providers' "$home/tenant-settings.failed" && ok "no providers fails, saying so" || fail "no providers: reason"
fi
cat > "$oauth" <<'EOF'
claim_matchers:
  - provider_issuer_url: https://idp.test.tacplus.dev:8443/realms/apple
  - provider_issuer_url: https://accounts.google.com
  - provider_issuer_url: https://appleid.apple.com
EOF
if run; then
  [ "$(jq -c '.signin.providers' "$state/settings/alpha")" = '["PROVIDER_APPLE","PROVIDER_GOOGLE"]' ] &&
    [ "$(grep '^wrote ' "$work/calls")" = "wrote alpha" ] &&
    [ -f "$home/tenant-settings.ok" ] && [ ! -e "$home/tenant-settings.failed" ] &&
    ok "both Apple issuers give one provider in stable order, only the changed tenant is written, a successful retry clears the failure" || fail "retry: providers or markers"
else
  fail "retry with Apple and Google failed"
fi
rm "$home/root.cred.json"
if run; then fail "no root credential passed"; else
  grep -q 'no root credential in .*root.cred.json: ci_crypto root places it' "$work/out" && [ ! -s "$work/calls" ] &&
    ok "no root credential: fails before the client runs, naming ci_crypto root" || fail "no root credential: reason or calls"
fi
! grep -q 'PRIVATE-KEY\|TOKEN-OF' "$work/all" && ok "no case printed a private key or token" || fail "a case printed a private key or token"
[ "$failed" = 0 ] && echo "all passed" || { echo "tenant-settings tests failed"; exit 1; }
