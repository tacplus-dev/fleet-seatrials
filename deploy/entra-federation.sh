#!/usr/bin/env bash
# Copyright (c) 2026 Jody Scott
# SPDX-License-Identifier: Apache-2.0
#
# Manage the federated identity credential for oauth on seatrials-web
# (tacplus-dev/cloud#169).
# The operator and Microsoft provider YAML determine exactly which kernel
# assertion Entra should accept. Roll back by applying from the earlier commit
# to converge to that commit's inputs. FLEET_ROOT defaults to this repo.
#
#   deploy/entra-federation.sh plan     # compare with Graph
#   deploy/entra-federation.sh apply    # create or update, then check Graph
#   deploy/entra-federation.sh verify   # check public OIDC discovery and keys
#
# plan/apply take Graph's Authorization: Bearer header from ENTRA_TOKEN_FILE.
# verify needs no token. Only oauth can obtain an assertion with its own sub,
# so only oauth at sign-in can prove that Entra accepts it for seatrials-web.
# The fleet e2e check for that sign-in is signin/microsoft-session
# (deploy/e2e.yaml). It proves a real exchange only when it uses real Entra.
#
# Exit 0: matches or plan ready. 1: refusal or mismatch. 2: usage or missing
# input. 3: provider did not answer. Requires bash, curl, jq and yq.
set -euo pipefail

usage() { echo "usage: $0 plan | apply | verify" >&2; exit 2; }
fail() { echo "FAIL $mode: $*" >&2; exit 1; }
missing() { echo "FAIL $mode: $*" >&2; exit 2; }
[[ $# == 1 ]] || usage
mode=$1
case "$mode" in
  plan|apply|verify) ;;
  *) usage ;;
esac

root=${FLEET_ROOT:-$(cd "$(dirname "$0")/.." && pwd)}
config=$root/deploy/entra-federation.yaml
operator=$root/deploy/bootstrap/operator.yaml
oauth=$root/deploy/bootstrap/services/oauth.yaml

required() {
  yq -e -r "$1 | select(tag == \"!!str\" and . != \"\")" "$2" ||
    missing "missing $1 in $2"
}
name=$(required '.credential_name' "$config")
graph=$(required '.graph' "$config")
issuer="https://$(required '.fqdn' "$operator")"
subject_prefix=$(required '.spiffe_prefix' "$operator")
subject="spiffe://$subject_prefix/system/services/oauth"
providers=$(yq -o=json '.providers' "$oauth") || missing "cannot read $oauth"
provider=$(jq -ce '[.[]? | select(.name == "Microsoft")] | select(length == 1) | first' <<<"$providers") ||
  fail "oauth.yaml must name exactly one Microsoft provider"
client_id=$(jq -er '.client_id | strings | select(length > 0)' <<<"$provider") ||
  fail "Microsoft provider has no client_id"
audience=$(jq -er '(.client_assertion_audience // "") | strings |
  if . == "" then "api://AzureADTokenExchange" else . end' <<<"$provider") ||
  missing "invalid client_assertion_audience in $oauth"

# Keep curl diagnostics and headers out of the output. Callers inspect the
# HTTP response body separately. -q disables any local curlrc (e.g. verbose).
request() {
  local response
  response=$(curl -q -sS -m 20 -w '\n%{http_code}' "$@" 2>/dev/null) ||
    { echo "FAIL $mode: provider does not answer" >&2; exit 3; }
  status=${response##*$'\n'}
  body=${response%$'\n'*}
}

if [[ $mode == verify ]]; then
  request "$issuer/.well-known/openid-configuration"
  [[ $status == 2?? ]] || fail "discovery returned HTTP $status"
  jq -e --arg issuer "$issuer" '.issuer == $issuer' <<<"$body" >/dev/null ||
    fail "discovery issuer does not exactly match $issuer"
  jwks=$(jq -er '.jwks_uri | strings | select(length > 0)' <<<"$body") ||
    fail "discovery has no jwks_uri"
  request "$jwks"
  [[ $status == 2?? ]] || fail "JWKS returned HTTP $status"
  count=$(jq -er '.keys | arrays | select(all(.[]; type == "object")) | length | select(. > 0)' <<<"$body") ||
    fail "JWKS has no keys"
  algorithms=$(jq -r '[.keys[] | .alg // "unspecified"] | unique | join(", ")' <<<"$body")
  echo "ok   verify: $issuer discovery and JWKS ($count keys, alg $algorithms)"
  if ! jq -e 'any(.keys[]; .alg == "RS256" or .kty == "RSA")' <<<"$body" >/dev/null; then
    echo "warn verify: no RS256 key: Microsoft documents RS256 as the only tested algorithm for federated credentials (tacplus-dev/kernel#27)"
  fi
  exit 0
fi

docs="docs/deploy-pipeline.md, The Microsoft federated credential, by the pipeline"
if [[ ! -f ${ENTRA_TOKEN_FILE:-} || ! -r ${ENTRA_TOKEN_FILE:-} ]] ||
   ! awk 'NR != 1 || !/^Authorization: Bearer [^[:space:]]+$/ {bad=1} END {exit (NR != 1 || bad)}' < "$ENTRA_TOKEN_FILE"; then
  missing "ENTRA_TOKEN_FILE needs a bearer header from ci_entra (ci/lib.sh); see $docs"
fi

base="${graph%/}/applications(appId='$client_id')/federatedIdentityCredentials"
graph_request() {
  local url=$1 detail
  shift
  request -H @"$ENTRA_TOKEN_FILE" "$@" "$url"
  case "$status" in
    2??) return ;;
    401|403) fail "the pipeline's identity may not write seatrials-web: it needs Application.ReadWrite.OwnedBy and to be an owner of the app ($docs)" ;;
    404) [[ $url != "$base" ]] || fail "no application with that appId ($client_id) in the tenant" ;;
  esac
  # Preserve Graph's diagnostic even if it quotes the submitted bearer.
  detail=$(jq -r --rawfile header "$ENTRA_TOKEN_FILE" '
    ($header | ltrimstr("Authorization: Bearer ") | rtrimstr("\n")) as $token |
    .error | [.code, .message] | map(strings) | join(": ") | split($token) | join("[redacted]")' \
    <<<"$body" 2>/dev/null) || detail=
  fail "Graph HTTP $status: $detail"
}

read_credentials() {
  local url=$base page
  credentials='[]'
  while :; do
    graph_request "$url"
    page=$(jq -ce '.value | arrays' <<<"$body") || fail "invalid Graph credential list"
    credentials=$(jq -cn --argjson prev "$credentials" --argjson page "$page" '$prev + $page')
    url=$(jq -r '."@odata.nextLink" // empty' <<<"$body")
    [[ -n $url ]] || break
    # Keep the bearer on this app's Graph collection, including on later pages.
    [[ $url == "$base?"* ]] || fail "unexpected Graph credential list continuation"
  done
  current=$(jq -c --arg name "$name" 'map(select(.name == $name)) | first' <<<"$credentials")
}

desired=$(jq -cn --arg issuer "$issuer" --arg subject "$subject" --arg audience "$audience" \
  '{issuer:$issuer, subject:$subject, audiences:[$audience]}')
summary="issuer $issuer, subject $subject, audience $audience"
read_credentials
conflict=$(jq -r --arg name "$name" --argjson want "$desired" \
  '.[] | select(.name != $name and .issuer == $want.issuer and .subject == $want.subject) | .name' <<<"$credentials")
if [[ -n $conflict ]]; then
  fail "$conflict already has this issuer and subject; the account owner removes or renames it before applying"
fi

if [[ $current == null ]]; then
  [[ $(jq 'length' <<<"$credentials") -lt 20 ]] || fail "app already has 20 federated identity credentials"
  echo "plan: create $name ($summary)"
  action=create
else
  changes=$(jq -r --arg name "$name" --argjson want "$desired" '
    . as $old | $want | keys_unsorted[] as $field | select($old[$field] != $want[$field]) |
    "plan: update \($name): \($field) \($old[$field]) -> \($want[$field])"' <<<"$current")
  if [[ -n $changes ]]; then
    echo "$changes"
    action=update
  else
    echo "plan: unchanged $name"
    action=unchanged
  fi
fi
jq -r --arg name "$name" '.[] | select(.name != $name) | "plan: keep \(.name) (not managed here)"' <<<"$credentials"
[[ $mode == apply ]] || exit 0

case "$action" in
  create)
    description="oauth of the seatrials deployment signs in to Entra with kernel's client assertion (tacplus-dev/cloud#169)"
    payload=$(jq -c --arg name "$name" --arg description "$description" '. + {$name, $description}' <<<"$desired")
    graph_request "$base" -X POST -H 'Content-Type: application/json' --data "$payload" ;;
  update)
    id=$(jq -er '.id | strings | select(length > 0) | @uri' <<<"$current") || fail "Graph returned no id for $name"
    graph_request "$base/$id" -X PATCH -H 'Content-Type: application/json' --data "$desired" ;;
esac
# Graph replicates a write with a delay: read back a few times before refusing.
if [[ $action != unchanged ]]; then
  tries=${ENTRA_READBACK_TRIES:-5}
  until read_credentials
        jq -e --argjson want "$desired" '{issuer, subject, audiences} == $want' <<<"$current" >/dev/null; do
    tries=$((tries - 1))
    ((tries > 0)) || fail "Graph read-back for $name does not match"
    sleep "${ENTRA_READBACK_SLEEP:-3}"
  done
fi
echo "ok   entra: $name on $client_id matches ($summary)"
