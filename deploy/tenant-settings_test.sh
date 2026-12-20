#!/usr/bin/env bash
# Copyright (c) 2026 Jody Scott
# SPDX-License-Identifier: Apache-2.0
#
# Tests the test job's tenant client (#139) with the fleet's own matchers and tids. The stub keeps each
# tenant's pairs and Stratum's record so a second run sees what the first wrote. A refused write must reach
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
mkdir -p "$src/bin" "$src/deploy/bootstrap" "$home" "$state/records"
[ -x "$here/deploy/tenant-settings.sh" ] || { fail "deploy/tenant-settings.sh is missing or not executable"; exit 1; }
cp "$here/deploy/tenant-settings.sh" "$src/deploy/"
cp "$here/deploy/bootstrap/operator.yaml" "$src/deploy/bootstrap/"
for t in alpha beta; do
  mkdir -p "$src/deploy/bootstrap/tenants/$t" "$state/pairs/$t"
  cp "$here/deploy/bootstrap/tenants/$t/oauth.yaml" "$src/deploy/bootstrap/tenants/$t/"
  jq -nc --arg t "$t" '{tenant:("/tenants/"+$t),pair_id:("admin-"+$t+"-1"),key:{d:"ADMIN-PRIVATE-KEY"}}' > "$home/admin-$t.cred.json"
  echo '["KERNEL_ANY"]' > "$state/pairs/$t/admin-1"
  echo '[]' > "$state/pairs/$t/ci-$t-1"
  echo '[]' > "$state/pairs/$t/e2e-$t-1"
done
echo 1 > "$state/serial"
echo '{"tenant":"/","key":{"d":"ROOT-PRIVATE-KEY"}}' > "$home/root.cred.json"

# The client, flags first as Go's flag package takes them. The install replaces the named writer, leaving
# the other pairs alone. A slice write first asks to create even when there is a record already; only then
# can it read the revision and ask to update. Each RPC can be refused independently, as can the admin's install.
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
    [ "$#" = 3 ] && [ "$2" = --as ] || err "want login --as NAME"
    name=$3
    [ -s "$home/$name.cred.json" ] || err "no credential $name"
    ns=$(jq -r .tenant "$home/$name.cred.json")
    case $ns in /tenants/alpha) tid=${STUB_ALPHA_TID:-741kqltx} ;; /tenants/beta) tid=ewqybj38 ;; /) tid= ;; *) err "unknown tenant $ns" ;; esac
    if [[ $name == admin-* ]]; then
      id=$(jq -er .pair_id "$home/$name.cred.json")
      [ -f "$state/pairs/${ns#/tenants/}/$id" ] || err "admin pair not installed"
    fi
    echo "TOKEN-OF-$name" > "$home/$name.token"
    printf '{"credential":"%s","token_received":true,"namespace":"%s","tid":"%s"}\n' "$name" "$ns" "$tid" ;;
  "tenant admin")
    shift 2
    if [ "$1" = --as ] && [ "$2" = root ]; then shift 2; fi
    [ "$#" = 2 ] && [ -s "$home/root.token" ] || err "want tenant admin as root"
    t=${1#/tenants/} name=$2
    [ "$name" = "admin-$t" ] || err "wrong admin for $1"
    id=$(jq -er .pair_id "$home/$name.cred.json")
    if [ -f "$state/pairs/$t/$id" ]; then
      echo "exists $t" >> "$STUB_CALLS"
      echo '{"exists":true}'
    else
      [ ! -f "$state/bootstrap-$t" ] || err "UpdateTenantGrants: rpc error: code = PermissionDenied desc = refused; the tenant's first admin pair was already bootstrapped"
      echo "$id" > "$state/bootstrap-$t"
      echo "bootstrap $t" >> "$STUB_CALLS"
      echo '["KERNEL_TENANT_ADMIN_GET_TENANT_CONFIG","KERNEL_TENANT_ADMIN_UPDATE_TENANT_GRANTS","STRATUM_SLICE_WRITER_CREATE_TENANT_SLICE_RECORD","STRATUM_SLICE_WRITER_GET_TENANT_SLICE_RECORD","STRATUM_SLICE_WRITER_UPDATE_TENANT_SLICE_RECORD"]' > "$state/pairs/$t/$id"
      echo '{"bootstrapped":true}'
    fi ;;
  "tenant settings-writer")
    shift 2
    [ "$#" = 4 ] && [ "$1" = --as ] && [ "$2" = "admin-${3#/tenants/}" ] && [ -s "$home/$2.token" ] ||
      err "want settings-writer as the logged-in tenant admin"
    [ "$(jq -er .pair_id "$home/$2.cred.json")" = "$(cat "$state/bootstrap-${3#/tenants/}")" ] || err "wrong admin pair"
    shift 2
    ns=$1 name=$2 d=$state/pairs/${1#/tenants/}
    [ -d "$d" ] || err "unknown tenant $ns"
    serial=$(cat "$state/serial")
    echo "$((serial + 1))" > "$state/serial"
    id=$(printf '%s-%08x' "$name" "$serial")
    for pair in "$d/$name"-*; do
      [[ ${pair##*-} =~ ^[[:xdigit:]]+$ ]] && rm "$pair"
    done
    grants='["STRATUM_SLICE_WRITER_CREATE_TENANT_SLICE_RECORD","STRATUM_SLICE_WRITER_GET_TENANT_SLICE_RECORD","STRATUM_SLICE_WRITER_UPDATE_TENANT_SLICE_RECORD"]'
    echo "$grants" > "$d/$id"
    printf '{"key":{"d":"WRITER-PRIVATE-KEY"},"tenant":"%s","pair_id":"%s"}\n' "$ns" "$id" > "$home/$name.cred.json"
    pairs=("$d"/*)
    printf '{"tenant":"%s","cred_pair":"%s","grants":%s,"cred_pairs":%d}\n' "$ns" "$id" "$grants" "${#pairs[@]}" ;;
  "tenant settings")
    [ "$#" = 7 ] && [ "$3" = --as ] && [ "$5" = --tenant ] || err "want settings --as NAME --tenant TID FILE"
    name=$4 tid=$6 file=$7
    [ "$file" = "$home/$name.json" ] || err "want the settings file in SEATRIALS_HOME"
    [ -s "$home/$name.token" ] || err "not logged in as $name"
    case "$tid/$name" in 741kqltx/settings-alpha|ewqybj38/settings-beta) ;; *) err "wrong writer $name for $tid" ;; esac
    record=$state/records/$tid
    [ "${STUB_DENY:-}" != create ] || err "CreateTenantSliceRecord: rpc error: code = PermissionDenied desc = refused"
    written=created revision=1
    if [ -f "$record" ]; then
      [ "${STUB_DENY:-}" != get ] || err "GetTenantSliceRecord: rpc error: code = PermissionDenied desc = refused"
      [ -z "${STUB_STALE:-}" ] || err "UpdateTenantSliceRecord: rpc error: code = Aborted desc = stale revision"
      [ "${STUB_DENY:-}" != update ] || err "UpdateTenantSliceRecord: rpc error: code = PermissionDenied desc = refused"
      written=updated revision=$(jq '.revision + 1' "$record")
    fi
    jq --argjson rev "$revision" '{settings:., revision:$rev}' "$file" > "$record"
    printf '{"tenant":"%s","slice_field":1,"written":"%s","revision":"%s","durability":"DURABILITY_LOCAL"}\n' \
      "$tid" "$written" "${STUB_REVISION:-$revision}" ;;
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
record() { # TID PROVIDER REVISION
  jq -e --arg p "$2" --argjson rev "$3" '.revision == $rev and .settings == {signin:{
    providers:[$p], join_mode:"JOIN_MODE_AUTOMATIC", merge_redirect_seconds:"2592000",
    registration_grace_seconds:"2592000", max_proof_age_seconds:"86400", dns_lapse_grace_seconds:"604800"}}' \
    "$state/records/$1" >/dev/null
}
pairs() { # TENANT: its one writer holds the three grants, the earlier callers still hold their own.
  local t=$1 writers=("$state/pairs/$1/settings-$1"-*)
  [ "${#writers[@]}" = 1 ] && [ -f "${writers[0]}" ] &&
    jq -e 'sort == (["CREATE","GET","UPDATE"] | map("STRATUM_SLICE_WRITER_" + . + "_TENANT_SLICE_RECORD") | sort)' "${writers[0]}" >/dev/null &&
    [ "$(cat "$state/pairs/$t/admin-1")" = '["KERNEL_ANY"]' ] &&
    [ "$(cat "$state/pairs/$t/ci-$t-1")" = '[]' ] && [ "$(cat "$state/pairs/$t/e2e-$t-1")" = '[]' ]
}

missing="the tenant-settings step did not run in this job (deploy/tenant-settings.sh, the test job writes each tenant's sign-in settings before the suite)"
for check in ran written; do
  run "$check"
  [ "$?" = 1 ] && grep -Fq "$missing" "$work/out" && ok "$check: no marker reports the step did not run" ||
    fail "$check: no marker"
done
if run; then
  record 741kqltx PROVIDER_GOOGLE 1 && record ewqybj38 PROVIDER_MICROSOFT 1 &&
    grep -Fqx 'tenant-settings: alpha (741kqltx): providers PROVIDER_GOOGLE, created at revision 1 (DURABILITY_LOCAL)' "$work/out" &&
    grep -Fqx 'tenant-settings: beta (ewqybj38): providers PROVIDER_MICROSOFT, created at revision 1 (DURABILITY_LOCAL)' "$work/out" &&
    [ "$(head -1 "$work/calls")" = "seatrials login --as root" ] && [ "$(grep -cx 'seatrials login --as root' "$work/calls")" = 1 ] &&
    grep -qx 'bootstrap alpha' "$work/calls" && grep -qx 'bootstrap beta' "$work/calls" &&
    [ -f "$home/tenant-settings.ok" ] && run ran && run written &&
    ok "first run: each tid has its provider and sign-in settings at revision 1, ran and written pass" ||
    fail "first run: settings, output, root login or markers"
  pairs alpha && pairs beta && ok "each writer holds the three slice grants and each tenant keeps its other pairs" ||
    fail "first run: tenant pairs"
else
  fail "first run failed"
fi
first=$(jq -r .pair_id "$home/settings-alpha.cred.json")
first_beta=$(jq -r .pair_id "$home/settings-beta.cred.json")
# Only the root and admin secrets carry over to the next job's home.
rm -f "$home"/*.token "$home"/settings-*.cred.json
if run; then
  record 741kqltx PROVIDER_GOOGLE 2 && record ewqybj38 PROVIDER_MICROSOFT 2 &&
    [ "$(grep -c 'updated at revision 2' "$work/out")" = 2 ] && [ "$(ls "$state/records" | wc -l)" = 2 ] &&
    pairs alpha && pairs beta && [ "$(jq -r .pair_id "$home/settings-alpha.cred.json")" != "$first" ] &&
    [ "$(jq -r .pair_id "$home/settings-beta.cred.json")" != "$first_beta" ] &&
    grep -qx 'exists alpha' "$work/calls" && grep -qx 'exists beta' "$work/calls" && ! grep -q '^bootstrap ' "$work/calls" &&
    ok "second run: both records updated at revision 2, one writer per tenant" || fail "second run: records or pairs"
else
  fail "second run failed"
fi

mv "$home/admin-alpha.cred.json" "$work/saved-admin"
if FLEET_ADMIN_CRED_SECRET_PREFIX=custom run; then fail "missing admin passed"; else
  run written
  [ "$?" = 1 ] && grep -Fq 'custom-alpha-seatrials' "$work/out" && grep -Fq 'ci_crypto admins' "$work/out" &&
    ok "written names the missing admin secret and ci_crypto admins" || fail "missing admin: marker"
fi
jq '.pair_id = "admin-alpha-2"' "$work/saved-admin" > "$home/admin-alpha.cred.json"
if run; then fail "replacement admin passed"; else
  run written
  [ "$?" = 1 ] && grep -Fq 'UpdateTenantGrants' "$work/out" && grep -Fq 'already bootstrapped' "$work/out" &&
    grep -Fq 'once' "$work/out" && grep -Fq 'Jody' "$work/out" && run ran &&
    ok "a refused second bootstrap reaches written with the one-time bootstrap hint" || fail "replacement admin: marker"
fi
mv "$work/saved-admin" "$home/admin-alpha.cred.json"

# A failed marker replaces a previous success; written must carry the client's refusal into the item verbatim.
denied() {
  local grant=STRATUM_SLICE_WRITER_${1^^}_TENANT_SLICE_RECORD
  STUB_DENY=$1 run
  [ "$?" = 1 ] && grep -Fq "$grant" "$work/out" && grep -Fq 'PermissionDenied' "$work/out" &&
    [ ! -e "$home/tenant-settings.ok" ] && [ -s "$home/tenant-settings.failed" ] &&
    grep -Fq "$grant" "$home/tenant-settings.failed" && grep -Fq '31349dc' "$home/tenant-settings.failed" &&
    grep -Fq 'SliceWriter' "$home/tenant-settings.failed" || { fail "PermissionDenied on $1: reason or markers"; return; }
  run written
  [ "$?" = 1 ] && cmp -s "$home/tenant-settings.failed" "$work/out" && run ran &&
    ok "PermissionDenied on $1: ran passes, written reports the refusal and $grant" || fail "PermissionDenied on $1: marker checks"
}
STUB_STALE=1 run
[ "$?" = 1 ] && grep -Fq 'Aborted' "$home/tenant-settings.failed" &&
  ! grep -Fq 'needs the grant' "$work/out" && ! grep -Fq 'this call needs' "$work/out" &&
  [ "$(grep -c '^seatrials tenant settings --as' "$work/calls")" = 1 ] &&
  ok "a stale revision is surfaced once without a grant hint" || fail "stale revision handling"
denied get
denied update
rm -f "$state/records/741kqltx"
denied create
if STUB_FAIL="tenant settings-writer" run; then fail "refused install passed"; else
  grep -q 'seatrials tenant settings-writer .*failed: rpc error: code = PermissionDenied' "$work/out" &&
    grep -Fq 'kernel TenantAdmin.UpdateTenantGrants needs KERNEL_TENANT_ADMIN_UPDATE_TENANT_GRANTS' "$work/out" &&
    grep -Fq "admin's token must cover the old and new entitlements" "$work/out" &&
    grep -Fq 'STRATUM_SLICE_WRITER_CREATE_TENANT_SLICE_RECORD' "$work/out" &&
    grep -Fq 'STRATUM_SLICE_WRITER_GET_TENANT_SLICE_RECORD' "$work/out" &&
    grep -Fq 'STRATUM_SLICE_WRITER_UPDATE_TENANT_SLICE_RECORD' "$work/out" &&
    ok "a refused install names the call, the client's error and the grants the installing token needs" ||
    fail "refused install: reason"
fi
if STUB_ALPHA_TID=ewqybj38 run; then fail "wrong login tid passed"; else
  grep -q 'ewqybj38' "$work/out" && grep -q '741kqltx' "$work/out" && ! grep -q '^seatrials tenant settings ' "$work/calls" &&
    ok "a login for the wrong tid fails before the write, naming both tids" || fail "wrong login tid: reason or write"
fi
if STUB_REVISION=0 run; then fail "revision zero passed"; else
  grep -q 'revision' "$home/tenant-settings.failed" && ok "revision zero fails the step" || fail "revision zero: reason"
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
  [ "$(jq -c '.settings.signin.providers' "$state/records/741kqltx")" = '["PROVIDER_APPLE","PROVIDER_GOOGLE"]' ] &&
    [ -f "$home/tenant-settings.ok" ] && [ ! -e "$home/tenant-settings.failed" ] &&
    ok "both Apple issuers give one provider in stable order, a successful retry clears the failure" || fail "retry: providers or markers"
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
