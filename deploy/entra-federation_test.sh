#!/usr/bin/env bash
# Copyright (c) 2026 Jody Scott
# SPDX-License-Identifier: Apache-2.0
#
# Test Graph reconciliation and public discovery against a stateful stub curl.
# Each invocation records its argv. The stub uses a fixture app and never
# contacts Entra. Uses the real jq and yq to exercise the committed YAML shape.
#
#   PATH=$PWD/bin:$PATH bash deploy/entra-federation_test.sh
#
# Exit 0 when all cases pass, 1 on failure, 2 for a missing prerequisite.
set -eu -o pipefail
here=$(cd "$(dirname "$0")" && pwd)
for tool in yq jq; do
  command -v "$tool" >/dev/null || { echo "FAIL $tool is required on PATH (run with PATH=\$PWD/bin:\$PATH)"; exit 2; }
done
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export FLEET_ROOT=$work/fleet
deploy=$FLEET_ROOT/deploy
mkdir -p "$deploy/bootstrap/services" "$work/bin"
cat > "$deploy/entra-federation.yaml" <<'YAML'
tenant: fixture.example
pipeline_client_id: ""
credential_name: fixture-oauth
graph: https://graph.example/v1.0
login: https://login.example
YAML
operator=$deploy/bootstrap/operator.yaml
oauth=$deploy/bootstrap/services/oauth.yaml
cat > "$operator" <<'YAML'
fqdn: issuer.example
spiffe_prefix: fleet.example
YAML
cat > "$oauth" <<'YAML'
providers:
  - name: Google
    client_id: google-client
  - name: Microsoft
    client_id: ms-client
YAML

export STUB_BASE="https://graph.example/v1.0/applications(appId='ms-client')/federatedIdentityCredentials"
export STUB_STATE=$work/credentials STUB_LOG=$work/log STUB_KEYS=$work/keys
export STUB_ISSUER=https://issuer.example STUB_STATUS=200
export ENTRA_TOKEN_FILE=$work/header PATH="$work/bin:$PATH"
# Read back at most three times, without waiting.
export ENTRA_READBACK_TRIES=3 ENTRA_READBACK_SLEEP=0
sentinel=TOKEN-SENTINEL-xyz
printf 'Authorization: Bearer %s\n' "$sentinel" > "$ENTRA_TOKEN_FILE"
echo '[]' > "$STUB_STATE"
echo '[{"kty":"RSA","alg":"RS256"}]' > "$STUB_KEYS"

cat > "$work/bin/curl" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
argv=$(jq -cn --args '$ARGS.positional' -- "$@")
method=GET url= data= auth=0
while (($#)); do
  case "$1" in
    -X) method=$2; shift ;;
    --data|-d) data=$2; shift ;;
    -H) [[ $2 != "@${ENTRA_TOKEN_FILE:-}" ]] || auth=1; shift ;;
    https://*) url=$1 ;;
  esac
  shift
done
jq -cn --argjson argv "$argv" --arg method "$method" --arg url "$url" --arg data "$data" \
  '{$argv,$method,$url,body:($data | if length > 0 then fromjson else null end)}' >> "$STUB_LOG"
reply() { printf '%s\n%s' "$2" "$1"; exit 0; }
case "$STUB_STATUS" in
  down) exit 7 ;;
  401|403|404|500) reply "$STUB_STATUS" '{"error":{"code":"GraphFailure","message":"a fixture error"}}' ;;
  echo-token) reply 500 "$(jq -Rsc '{error:{code:"GraphFailure", message:("quoted " + .)}}' "$ENTRA_TOKEN_FILE")" ;;
esac
case "$url" in
  "$STUB_BASE"|"$STUB_BASE/"*) ((auth)) || exit 6 ;;
  *) ((auth == 0)) || exit 6 ;;
esac
case "$method $url" in
  "GET $STUB_BASE")
    # lagging-write: Graph replicates a write late; the first read after it misses it.
    if [[ -s $STUB_STATE.hide ]]; then rm -f "$STUB_STATE.hide"; reply 200 '{"value":[]}'; fi
    reply 200 "$(jq -c '{value:.}' "$STUB_STATE")" ;;
  "POST $STUB_BASE")
    [[ $STUB_STATUS != lost-write ]] || reply 201 "$data"
    [[ $STUB_STATUS != lagging-write ]] || echo 1 > "$STUB_STATE.hide"
    jq --argjson body "$data" '. + [$body + {id:"fic-id"}]' "$STUB_STATE" > "$STUB_STATE.next"
    mv "$STUB_STATE.next" "$STUB_STATE"
    reply 201 "$data" ;;
  "PATCH $STUB_BASE/fic-id")
    jq --argjson body "$data" 'map(if .id == "fic-id" then . + $body else . end)' "$STUB_STATE" > "$STUB_STATE.next"
    mv "$STUB_STATE.next" "$STUB_STATE"
    reply 204 '' ;;
  'GET https://issuer.example/.well-known/openid-configuration')
    reply 200 "$(jq -cn --arg issuer "$STUB_ISSUER" '{$issuer,jwks_uri:"https://keys.example/public"}')" ;;
  'GET https://keys.example/public') reply 200 "$(jq -c '{keys:.}' "$STUB_KEYS")" ;;
  *) exit 6 ;;
esac
STUB
chmod +x "$work/bin/curl"

issuer=https://issuer.example
subject=spiffe://fleet.example/system/services/oauth
audience=api://AzureADTokenExchange
summary="issuer $issuer, subject $subject, audience $audience"
matches="ok   entra: fixture-oauth on ms-client matches ($summary)"
desired=$(jq -cn --arg issuer "$issuer" --arg subject "$subject" --arg audience "$audience" \
  '{$issuer,$subject,audiences:[$audience]}')
description="oauth of the seatrials deployment signs in to Entra with kernel's client assertion (tacplus-dev/cloud#169)"
failures=0
check() {
  local name=$1
  shift
  if "$@"; then
    echo "ok   $name"
  else
    echo "FAIL $name"
    failures=$((failures + 1))
  fi
}

# call MODE [env options/assignments...] captures status, output and this
# invocation's requests. Keep the cumulative logs for the final hygiene check.
call() {
  local mode=$1
  shift
  : > "$STUB_LOG"
  status=0
  env "$@" "$here/entra-federation.sh" "$mode" > "$work/output" 2>&1 || status=$?
  cat "$work/output" >> "$work/all-output"
  cat "$STUB_LOG" >> "$work/all-requests"
}
result() {
  if [[ $status != "$1" ]]; then
    echo "     exit $status (expected $1)"
    return 1
  fi
  grep -Fq -- "$2" "$work/output"
}
methods() { jq -es --arg want "$1" 'map(.method) | join(" ") == $want' "$STUB_LOG" >/dev/null; }
requests() {
  jq -es --arg base "$STUB_BASE" --argjson want "$desired" --arg description "$description" "$1" "$STUB_LOG" >/dev/null
}

call plan
check "plan creates on paper" result 0 "plan: create fixture-oauth ($summary)"
check "plan only reads" methods GET
call apply STUB_STATUS=lost-write
check "a successful POST must also match on read-back" result 1 "does not match"
check "a read-back that never matches gives up after three reads" methods 'GET POST GET GET GET'
echo '[]' > "$STUB_STATE"
call apply STUB_STATUS=lagging-write
check "a write Graph replicates late matches on a later read-back" result 0 "$matches"
check "a late write is read back again, not written again" methods 'GET POST GET GET'
echo '[]' > "$STUB_STATE"
call apply
check "create confirms the match" result 0 "$matches"
check "create reads back after one POST" methods 'GET POST GET'
check "POST sends the desired credential and description" requests \
  '.[1].url == $base and .[1].body == ($want + {name:"fixture-oauth",$description})'
cp "$STUB_STATE" "$work/matching"
call apply
check "second apply sees unchanged" result 0 "plan: unchanged fixture-oauth"
check "second apply confirms the match" result 0 "$matches"
check "second apply only reads" methods GET

jq '.[0].subject = "old-subject"' "$work/matching" > "$STUB_STATE"
call apply
check "drift reports the changed subject" result 0 "plan: update fixture-oauth: subject old-subject -> $subject"
check "update confirms the match" result 0 "$matches"
check "update reads back after one PATCH" methods 'GET PATCH GET'
check "PATCH addresses the id and sends exactly issuer, subject and audiences" requests \
  '.[1].url == ($base + "/fic-id") and .[1].body == $want'
call apply
check "apply after repair sees unchanged" result 0 "plan: unchanged fixture-oauth"
check "apply after repair only reads" methods GET

jq '.[0].name = "other-name"' "$work/matching" > "$STUB_STATE"
call apply
check "refuses the conflicting issuer and subject by name" result 1 "other-name"
check "conflict leaves the app alone" methods GET
jq -n '[range(20) | {name:("other-" + tostring),issuer:"elsewhere",subject:tostring}]' > "$STUB_STATE"
call apply
check "refuses a full app" result 1 "20"
check "full app only read" methods GET

for code in 401 403; do
  call apply STUB_STATUS="$code"
  check "Graph $code explains the required permission" result 1 Application.ReadWrite.OwnedBy
  check "Graph $code stops after GET" methods GET
done
call apply STUB_STATUS=404
check "Graph 404 identifies the missing application" result 1 "no application with that appId"
call plan STUB_STATUS=500
check "Graph error code and message survive" result 1 "GraphFailure: a fixture error"
call plan STUB_STATUS=echo-token
check "a Graph diagnostic quoting the bearer is redacted" result 1 "GraphFailure: quoted Authorization: Bearer [redacted]"
call apply STUB_STATUS=down
check "Graph not answering is exit 3" result 3 "provider does not answer"
for mode in plan apply; do
  call "$mode" -u ENTRA_TOKEN_FILE
  check "$mode needs the ci_entra header file" result 2 "ci_entra"
  check "$mode without a header makes no request" methods ''
done

jq '. + [{name:"neighbor",issuer:"another",subject:"another"}, {name:"neighbor-2",issuer:"another",subject:"two"}]' \
  "$work/matching" > "$STUB_STATE"
call plan
for other in neighbor neighbor-2; do
  check "plan keeps $other" result 0 "plan: keep $other (not managed here)"
done
check "keep only reads" methods GET

call verify -u ENTRA_TOKEN_FILE
check "discovery and RS256 JWKS agree" result 0 "ok   verify: $issuer discovery and JWKS (1 keys, alg RS256)"
check "verify fetches discovery and its advertised JWKS URI" requests \
  'map(.url) == ["https://issuer.example/.well-known/openid-configuration","https://keys.example/public"]'
call verify STUB_ISSUER="$issuer/"
check "a trailing slash in discovery is a mismatch" result 1 "issuer"
check "mismatch stops at discovery" methods GET
echo '[{"alg":"ES256","kty":"EC"}]' > "$STUB_KEYS"
call verify
check "ES256-only warns and passes" result 0 \
  "warn verify: no RS256 key: Microsoft documents RS256 as the only tested algorithm for federated credentials (tacplus-dev/kernel#27)"
echo '[]' > "$STUB_KEYS"
call verify
check "empty JWKS fails" result 1 "no keys"
call verify STUB_STATUS=down
check "discovery not answering is exit 3" result 3 "provider does not answer"

cp "$work/matching" "$STUB_STATE"
yq -i '.spiffe_prefix = "changed.example"' "$operator"
call plan
check "operator input changes the planned subject" result 0 \
  "plan: update fixture-oauth: subject $subject -> spiffe://changed.example/system/services/oauth"
yq -i '(.providers[] | select(.name == "Microsoft")).client_assertion_audience = "api://fixture"' "$oauth"
call plan
check "Microsoft audience overrides the default" result 0 \
  "plan: update fixture-oauth: audiences [\"$audience\"] -> [\"api://fixture\"]"
yq -i '.providers |= map(select(.name != "Microsoft"))' "$oauth"
call apply
check "missing Microsoft provider is a refusal" result 1 Microsoft
check "missing provider makes no request" methods ''

hygiene() {
  if grep -Fq -- "$sentinel" "$work/all-output" "$work/all-requests"; then return 1; fi
  jq -es --arg header "@$ENTRA_TOKEN_FILE" --arg base "$STUB_BASE" '
    any(.[]; .argv | index($header)) and all(.[];
      .method != "DELETE" and (.url | test("passwordCredentials|addPassword|removePassword|keyCredentials") | not)
      and (if (.url | startswith($base)) then (.argv | index(["-H",$header])) != null
           else (.argv | index($header)) == null end))' "$work/all-requests" >/dev/null
}
check "bearer stays in its file, only Graph receives it, no deletes or app key/secret requests" hygiene
if ((failures)); then
  echo "$failures failed"
  exit 1
fi
echo "all passed"
