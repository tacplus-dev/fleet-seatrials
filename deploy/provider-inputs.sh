#!/usr/bin/env bash
# Copyright (c) 2026 Jody Scott
# SPDX-License-Identifier: Apache-2.0
# Private input to operator assembly only. Never log the result or publish it.
provider_inputs() (
  set +x
  set -euo pipefail
  umask 077
  here=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
  tmp=$(mktemp -d /dev/shm/providers.XXXXXXXX)
  trap 'rm -rf "$tmp"' EXIT
  test_idp=https://idp.test.tacplus.dev:8443/realms/
  yq -o=json '.providers' "$here/deploy/bootstrap/services/oauth.yaml" |
    jq -r '.[] | select(.enable and (.apple | not) and (.client_auth | IN("CLIENT_AUTH_FEDERATED", 2) | not))
      | [.name, .issuer, .client_id] | @tsv' >"$tmp/providers" || exit 1
  : >"$tmp/entries"
  while IFS=$'\t' read -r name issuer client; do
    case "$name" in
      Microsoft)
        ms=${FLEET_MICROSOFT_CLIENT_SECRET:-}
        [[ $ms =~ ^[A-Za-z0-9_][A-Za-z0-9_.~-]{29,59}$ &&
           ! $ms =~ ^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$ ]] || exit 1
        printf '%s' "$ms" >"$tmp/value" || exit 1 ;;
      Google)
        [ -s "${GOOGLE_SIGNIN_FILE:-}" ] || exit 1
        if [[ $(tr -d '[:space:]' <"$GOOGLE_SIGNIN_FILE") == '{'* ]]; then
          jq -ej --arg id "$client" 'select(.web.client_id == $id) | .web.client_secret | strings' \
            "$GOOGLE_SIGNIN_FILE" >"$tmp/value" 2>/dev/null || exit 1
        else
          google=$(cat "$GOOGLE_SIGNIN_FILE") || exit 1
          printf '%s' "$google" >"$tmp/value" || exit 1
        fi
        [ -s "$tmp/value" ] && ! grep -zq '[[:space:]]' "$tmp/value" || exit 1
        "$here/deploy/google-client.sh" secret "$tmp/value" >/dev/null 2>&1 || exit 1 ;;
      *)
        [[ $issuer == "$test_idp"* && -n ${TEST_IDP_CLIENT_SEED:-} && ${#TEST_IDP_CLIENT_SEED} -ge 32 ]] || exit 1
        # Refuse the rollout if an enabled test realm cannot be discovered.
        # Availability never changes the list the operator assembles.
        curl -fsS -m 10 "$issuer/.well-known/openid-configuration" 2>/dev/null |
          jq -e --arg issuer "$issuer" '.issuer == $issuer' >/dev/null || exit 1
        python3 "$here/test-idp/testidp.py" secret "client/${issuer#"$test_idp"}/$client" "$tmp/value" >/dev/null || exit 1 ;;
    esac
    jq -cn --arg name "$name" --rawfile value "$tmp/value" '{($name): $value}' >>"$tmp/entries" || exit 1
    rm "$tmp/value" || exit 1
  done <"$tmp/providers"
  jq -cs 'add // {}' "$tmp/entries"
)
