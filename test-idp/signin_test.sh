#!/usr/bin/env bash
# Copyright (c) 2026 Jody Scott
# SPDX-License-Identifier: Apache-2.0
#
# Tests test-idp/signin.sh's sign-ins at tacplus.dev (#87), against a stub
# testidp.py and curl, in local mode (ADMIN_URL: no admin Job). The stub
# testidp.py answers as tacplus.dev does: a kernel session only for a user a
# tenant claims (alpha.test, beta.test), MintCallbackTokens refusing a
# personal.test user (oauth#38). signin.sh must then pass, with the Google
# (ada@alpha.test) and Microsoft (bo@beta.test) sessions checked, cy (Apple)
# and gone checked as refused at tacplus.dev, and gone refused at the IdP once
# removed; and fail when a session check fails. Needs bash, python3 and yq.
#
#   test-idp/signin_test.sh
set -uo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
failed=0
fail() { echo "FAIL $*"; failed=1; }
ok() { echo "ok   $*"; }

mkdir -p "$work/tree/test-idp" "$work/bin"
cp -r "$here/test-idp/signin.sh" "$here/test-idp/realms" "$work/tree/test-idp/"
# The stub testidp.py: each call logged as CMD REALM USER; tacplus fails for a
# user no tenant claims, tacplus-refused for one a tenant claims, and $FAIL_USER's
# session check fails.
cat > "$work/tree/test-idp/testidp.py" <<EOF
import os, sys
cmd, args = sys.argv[1], sys.argv[2:]
user = args[-1]
realm = os.path.basename(args[-2])[:-len(".json")]
with open("$work/log", "a") as f:
    f.write(f"{cmd} {realm} {user}\n")
claimed = user.endswith(("@alpha.test", "@beta.test"))
if (cmd == "tacplus" and (not claimed or user == os.environ.get("FAIL_USER"))) or (cmd == "tacplus-refused" and claimed):
    print(f"FAIL {cmd} {realm}/{user}")
    sys.exit(1)
print(f"ok   {cmd} {realm}/{user}")
EOF
# A stub curl: discovery names the realm as issuer.
cat > "$work/bin/curl" <<'EOF'
#!/usr/bin/env bash
url=${*: -1}
printf '{"issuer": "%s"}\n' "${url%/.well-known/openid-configuration}"
EOF
chmod +x "$work/bin/curl"

# signin [VAR=VALUE...]: signin.sh in local mode, its output in out, its calls in log.
signin() {
  rm -f "$work/log"
  env PATH="$work/bin:$PATH" TEST_IDP_SEED=s TEST_IDP_CLIENT_SEED=c TEST_IDP_URL=https://idp.example \
    ADMIN_URL=https://admin.example TACPLUS_HOST=tacplus.example "$@" "$work/tree/test-idp/signin.sh" > "$work/out" 2>&1
}
has() { grep -qxF "$1" "$work/log"; }

if signin; then ok "signin.sh passes when tacplus.dev refuses the users no tenant claims"
else fail "signin.sh fails when tacplus.dev refuses the users no tenant claims: $(grep FAIL "$work/out" | tr '\n' ' ')"; fi
for want in "tacplus google ada@alpha.test" "tacplus microsoft bo@beta.test" \
  "tacplus-refused apple cy@personal.test" "tacplus-refused google gone@personal.test" \
  "remove google gone@personal.test" "refused google gone@personal.test"; do
  has "$want" && ok "checks $want" || fail "does not check $want"
done
grep -E '^tacplus [a-z]+ [^ ]+@personal\.test$' "$work/log" > /dev/null &&
  fail "expects a kernel session for a personal.test user" || ok "expects no kernel session for a personal.test user"
grep ' gone@personal.test$' "$work/log" | grep -v '^claims ' | cut -d' ' -f1 | tr '\n' ' ' | grep -qx 'tacplus-refused remove refused ' &&
  ok "gone signs in at tacplus.dev, is removed, then refused at the IdP" ||
  fail "gone's steps: $(grep gone "$work/log" | tr '\n' ';')"

for u in ada@alpha.test bo@beta.test; do
  signin FAIL_USER="$u" && fail "signin.sh passes when $u's check fails" || ok "signin.sh fails when $u's check fails"
done

[ "$failed" = 0 ] && echo "all signin.sh tests passed" || { echo "signin.sh tests failed"; exit 1; }
