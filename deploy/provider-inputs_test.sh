#!/usr/bin/env bash
# Copyright (c) 2026 Jody Scott
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
if grep -qE 'signin-secrets|deploy/secrets.sh' "$here/ci/deploy.gitlab-ci.yml"; then
  echo "FAIL secondary sign-in writer remains"
  exit 1
fi
cp -R "$here/deploy/bootstrap" "$work/bootstrap"
mkdir "$work/deploy"
cp "$here/deploy/provider-inputs.sh" "$work/deploy"
cp -R "$here/test-idp" "$work/"
mv "$work/bootstrap" "$work/deploy/"
printf '#!/bin/bash\nexit "${GOOGLE_CHECK:-0}"\n' >"$work/deploy/google-client.sh"
chmod +x "$work/deploy/google-client.sh"
cd "$work"
cat >curl <<'STUB'
#!/usr/bin/env bash
[ -z "${REALM_DOWN:-}" ] || exit 1
url=${!#}
printf '{"issuer":"%s"}\n' "${url%/.well-known/openid-configuration}"
STUB
chmod +x curl
export PATH="$work:$PATH"
export FLEET_MICROSOFT_CLIENT_SECRET=synthetic-credential-for-microsoft-123456
export TEST_IDP_CLIENT_SEED=synthetic-credential-for-test-idp-123456
export GOOGLE_SIGNIN_FILE=$work/google
echo synthetic-credential-for-google-123456 >google
run() {
  env "$@" bash -ec 'source deploy/provider-inputs.sh; provider_inputs' >result.json 2>errors
}
reject() {
  if run "$@" || [ -s result.json ] || grep -q 'synthetic-credential' errors; then
    echo 'FAIL provider input was accepted or disclosed'
    exit 1
  fi
}
run
jq -e 'length == 5 and has("Apple") == false and .Microsoft == env.FLEET_MICROSOFT_CLIENT_SECRET and
  .Google == "synthetic-credential-for-google-123456" and (.["Test Apple"] | length > 0)' result.json >/dev/null
cp result.json first.json
run
cmp -s result.json first.json
reject TEST_IDP_CLIENT_SEED=
reject GOOGLE_SIGNIN_FILE=
reject FLEET_MICROSOFT_CLIENT_SECRET=
reject FLEET_MICROSOFT_CLIENT_SECRET=00000000-0000-0000-0000-000000000000
reject GOOGLE_CHECK=1
reject REALM_DOWN=1
echo '{"web":{"client_id":"wrong","client_secret":"synthetic-credential"}}' >google
reject
yq -i '(.providers[] | select(.name=="Microsoft")).client_auth="CLIENT_AUTH_FEDERATED" |
 (.providers[] | select(.name=="Google")).enable=false' deploy/bootstrap/services/oauth.yaml
run FLEET_MICROSOFT_CLIENT_SECRET= GOOGLE_SIGNIN_FILE=
jq -e 'length==3 and has("Microsoft")==false and has("Google")==false' result.json >/dev/null
echo 'all passed'
