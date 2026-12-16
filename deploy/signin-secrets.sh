#!/usr/bin/env bash
# Copyright (c) 2026 Jody Scott
# SPDX-License-Identifier: Apache-2.0
#
# Puts the sign-in providers' secrets in place on the cluster dev, from
# the deploy pipeline's protected GitLab variables and Secret Manager
# (docs/deploy-pipeline.md), never from git, a file or clipboard on a laptop, a
# terminal echo or anyone's chat. Each is optional; one that is unset keeps what
# the cluster holds now.
#
#   GOOGLE_SIGNIN_FILE              the latest version of the secret google-signin-seatrials
#                                   (ci/lib.sh, ci_google_signin; #46): the client JSON the
#                                   Console downloads when the client is made, or the bare
#                                   client secret (a rotation). Never a GitLab variable:
#                                   FLEET_GOOGLE_CLIENT_SECRET is no longer read.
#   FLEET_MICROSOFT_CLIENT_SECRET   masked variable: the Entra client secret VALUE
#   FLEET_APPLE_KEY_P8              file variable: the Sign in with Apple .p8 key
#   TEST_IDP_CLIENT_SEED            the seed of the test IdP's client secrets
#                                   (test-idp/README.md), from the secret test-idp-seeds
#                                   (ci/lib.sh, ci_test_idp_seeds), written by its job
#
#   deploy/signin-secrets.sh
#
# With none set, the override is just brought in step with
# deploy/bootstrap/services/oauth.yaml.
#
# Google: a JSON version must be for the client oauth.yaml names (a new
# client is switched to by committing its id there), and Google must take the
# secret (deploy/google-client.sh secret): one it refuses is never installed,
# since it would take Google sign-in down. If Google does not answer, the
# secret is installed unchecked, saying so.
#
# Google and Microsoft: oauth's client secrets ride the kernel-config-override
# ConfigMap, whose configs.oauth_config.providers REPLACES the bundle's
# provider list. So the override is rebuilt from
# deploy/bootstrap/services/oauth.yaml (every provider, in order), carrying
# each provider's client_secret over from the current override unless its
# variable gives a new one. Kernel polls the override and installs it; nothing
# restarts.
#
# Apple: the UniConfig operator owns the key and the OAuth rollout. Only
# legacy deployments need this script to update the Secret and restart oauth.
#
# The test IdP (#27, test-idp/): each provider whose issuer is one of its realms
# gets the client secret derived from TEST_IDP_CLIENT_SEED for that realm
# (test-idp/testidp.py secret client/<realm>/tacplus-dev), and is on only while
# the realm's discovery answers: the test IdP must never take the real
# providers down with it.
#
# oauth refuses its WHOLE config if any enabled provider lacks its credential
# (a client_secret, or for Apple the .p8 key), which would take Google down
# with it. So a provider whose credential is not in place is written with
# enable: false, and turns on with the run that supplies it.
set -euo pipefail
set +x
here=$(cd "$(dirname "$0")/.." && pwd)
ns=${NAMESPACE:-$("$here/deploy/namespaces.sh" platform)}   # oauth's: the platform namespace
[ $# -eq 0 ] || { echo "usage: $0 (the secrets come from FLEET_* variables; see the header)" >&2; exit 2; }
ctx=$(kubectl config current-context)
want_ctx=gke_${GCP_PROJECT:-tacplus-dev}_${ZONE:-us-central1-a}_${CLUSTER:-dev}
[ "$ctx" = "$want_ctx" ] || { echo "kube context is $ctx, not $want_ctx, the cluster seatrials deploys to" >&2; exit 1; }

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# Every check runs before anything is written, and none echoes a value.
refuse() { echo "$1: ${2:-fix the variable in the GitLab project and run again}" >&2; exit 1; }
ms_secret=${FLEET_MICROSOFT_CLIENT_SECRET:-}
apple_key=${FLEET_APPLE_KEY_P8:-}
# The Entra secret's Secret ID, a command line or a path have been taken for
# its VALUE; Microsoft then refuses the client (AADSTS7000215) and sign-in
# fails with a 500. So refuse a value not shaped like an Entra secret value.
if [ -n "$ms_secret" ]; then
  why="FLEET_MICROSOFT_CLIENT_SECRET"
  [[ "$ms_secret" =~ ^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$ ]] &&
    refuse "$why holds a GUID, which is the Secret ID, not the secret VALUE"
  [[ "$ms_secret" =~ [[:space:]] ]] && refuse "$why holds whitespace or a newline, as a command or a path would"
  case "$ms_secret" in [~/.]*) refuse "$why starts with ~, / or ., as a path or a command would" ;; esac
  [[ "$ms_secret" =~ ^[A-Za-z0-9_.~-]{30,60}$ ]] ||
    refuse "$why is not 30-60 characters of A-Z a-z 0-9 _ . ~ - (Entra secret values are 40)"
fi
printf '%s' "$ms_secret" > "$tmp/ms_secret"
[ -z "${FLEET_GOOGLE_CLIENT_SECRET:-}" ] ||
  echo "google: FLEET_GOOGLE_CLIENT_SECRET is not read: Google's secret is the Secret Manager secret google-signin-seatrials (docs/deploy-pipeline.md); delete the variable"
: > "$tmp/google_secret"
if [ -n "${GOOGLE_SIGNIN_FILE:-}" ]; then
  why="the latest version of the secret google-signin-seatrials"
  google_fix="add a version that is (docs/deploy-pipeline.md, The Google sign-in client) and run again"
  if [ "$(tr -d '[:space:]' < "$GOOGLE_SIGNIN_FILE" | head -c1)" = "{" ]; then
    google_id=$(jq -r '.web.client_id // empty' "$GOOGLE_SIGNIN_FILE" 2>/dev/null) ||
      refuse "$why is neither JSON nor a bare secret" "$google_fix"
    want_id=$(yq -o=json '.providers' "$here/deploy/bootstrap/services/oauth.yaml" |
      jq -r '[.[] | select(.name == "Google")][0].client_id // empty')
    [ "$google_id" = "$want_id" ] ||
      refuse "$why is the client JSON of ${google_id:-no client_id}, but deploy/bootstrap/services/oauth.yaml names $want_id" \
        "commit ${google_id:-its client_id} as Google's client_id in deploy/bootstrap/services/oauth.yaml (the switch to a new client), or add the version of $want_id, and run again"
    jq -j '.web.client_secret // empty' "$GOOGLE_SIGNIN_FILE" > "$tmp/google_secret"
  else
    printf '%s' "$(cat "$GOOGLE_SIGNIN_FILE")" > "$tmp/google_secret"
  fi
  [ -s "$tmp/google_secret" ] || refuse "$why holds no client secret" "$google_fix"
  grep -q '[[:space:]]' "$tmp/google_secret" && refuse "$why holds a secret with whitespace in it" "$google_fix"
  google_check=0
  "$here/deploy/google-client.sh" secret "$tmp/google_secret" || google_check=$?
  case "$google_check" in
    0) ;;
    3) echo "google: Google does not answer; the secret is installed unchecked" ;;
    *) refuse "Google refuses $why" "add the client's current secret as a new version and run again" ;;
  esac
fi
if [ -n "${TEST_IDP_CLIENT_SEED:-}" ] && [ "${#TEST_IDP_CLIENT_SEED}" -lt 32 ]; then
  refuse "TEST_IDP_CLIENT_SEED is shorter than 32 characters"
fi
# A manual sign-in job need not have the digest used to deploy the fleet.
# Check the deployed operator and OAuth templates together. During a partial
# cutover neither job should guess which one owns the key.
owner=$(kubectl -n "$ns" get deployment schematic-operator oauth0 -o json | jq -er '
  (.items[] | select(.metadata.name == "schematic-operator") | .spec.template.spec.volumes) as $volumes |
  any($volumes[]; .secret.secretName == "uni-config") as $uni |
  any($volumes[]; .name == "config-bundle" or .configMap.name == "schematic-operator-config") as $legacy |
  .items[] | select(.metadata.name == "oauth0") |
  (.spec.template.metadata.annotations // {} | has("checksum/secrets")) as $roll |
  if $uni and $roll and ($legacy | not) then "operator"
  elif $legacy and ($uni or $roll | not) then "pipeline"
  else empty end') || refuse "cannot determine Apple key ownership" "check the operator and OAuth rollout"
if [ "$owner" = operator ]; then
  echo "apple: UniConfig owns the key and the OAuth rollout"
  apple_key=
  # A successful rollout of the old generation says nothing about a newly
  # applied document. Compare the exact key bytes, including withdrawal.
  desired=$({
    kubectl -n "$ns" get secret uni-config -o jsonpath='{.data.uni-config}' |
      base64 -d | yq -o=json '.operator |= from_yaml' - |
      jq -er '.operator.topology.oauth_nodes as $n |
        select($n | type == "number" and . > 0 and . == floor) |
        "\($n):\((.secrets.oauth_apple_signin_key_p8 // "") | @base64)"'
  } 2>/dev/null) || refuse "cannot read the applied UniConfig" "check the mounted document"
  nodes=${desired%%:*}
elif [ "$owner" != pipeline ] || [ -n "${UNI_CONFIG_DIGEST:-}" ]; then
  refuse "unexpected Apple key owner" "finish the operator and OAuth rollout"
fi
if [ -n "$apple_key" ]; then
  [ -f "$apple_key" ] && grep -q "BEGIN PRIVATE KEY" "$apple_key" ||
    refuse "FLEET_APPLE_KEY_P8 is not a file variable holding a .p8 PEM key"
fi

if [ -n "$apple_key" ]; then
  current=$(kubectl -n "$ns" get secret oauth-pipeline-secrets -o jsonpath='{.data.apple_signin_key_p8}' 2>/dev/null || true)
  if [ "$current" = "$(base64 < "$apple_key" | tr -d '\n')" ]; then
    echo "apple: the key in oauth-pipeline-secrets is already this one"
  else
    kubectl -n "$ns" create secret generic oauth-pipeline-secrets --from-file=apple_signin_key_p8="$apple_key" \
      --dry-run=client -o yaml | kubectl apply -f - >/dev/null
    kubectl -n "$ns" rollout restart deployment/oauth0 >/dev/null
    kubectl -n "$ns" rollout status deployment/oauth0 --timeout=180s >/dev/null
    echo "apple: key loaded into oauth-pipeline-secrets; oauth0 restarted"
  fi
fi
# Whether oauth has an Apple key to use, from this run or an earlier one.
apple_ready=false
if current=$(kubectl -n "$ns" get secret oauth-pipeline-secrets -o jsonpath='{.data.apple_signin_key_p8}' 2>/dev/null); then
  if [ -n "$current" ]; then apple_ready=true; fi
elif [ "$owner" = operator ]; then
  refuse "OAuth Apple key is unreadable" "check the UniConfig rollout before updating sign-in providers"
fi

if [ "$owner" = operator ]; then
  [ "$current" = "${desired#*:}" ] ||
    refuse "OAuth has not received the applied Apple key" "wait for the operator to reconcile"
  # Match operator/pkg/helm.WithServiceSecrets: a single JSON byte-map entry.
  # Even after the Secret changes, a previous pod template can still be ready.
  checksum=$(printf '{"apple_signin_key_p8":"%s"}' "$current" | sha256sum | cut -d' ' -f1)
  for ((i=0; i<nodes; i++)); do
    marker=$(kubectl -n "$ns" get deployment "oauth$i" -o jsonpath='{.spec.template.metadata.annotations.checksum/secrets}' 2>/dev/null) &&
      [ "$marker" = "$checksum" ] ||
      refuse "oauth$i has not adopted the Apple key" "wait for the operator to update the pod template"
    kubectl -n "$ns" rollout status "deployment/oauth$i" --timeout=180s >/dev/null ||
      refuse "OAuth rollout is not ready" "finish the rollout before updating sign-in providers"
  done
fi
unset current desired

yq -o=json '.providers' "$here/deploy/bootstrap/services/oauth.yaml" > "$tmp/bundle.json"
# The test IdP's providers: {name: secret} for each whose realm answers now.
test_idp=https://idp.test.tacplus.dev:8443/realms/
echo '{}' > "$tmp/test_idp.json"
while IFS=$'\t' read -r name issuer; do
  [ -n "${TEST_IDP_CLIENT_SEED:-}" ] || { echo "test idp: $name off: TEST_IDP_CLIENT_SEED is not set"; continue; }
  if [ "$(curl -fsS -m 10 "$issuer/.well-known/openid-configuration" 2>/dev/null | jq -r '.issuer // empty' 2>/dev/null)" != "$issuer" ]; then
    echo "test idp: $name off: $issuer does not answer"; continue
  fi
  python3 "$here/test-idp/testidp.py" secret "client/${issuer#"$test_idp"}/tacplus-dev" "$tmp/test_secret" ||
    refuse "TEST_IDP_CLIENT_SEED"
  jq --arg n "$name" --rawfile s "$tmp/test_secret" '. + {($n): $s}' "$tmp/test_idp.json" > "$tmp/t.json"
  mv "$tmp/t.json" "$tmp/test_idp.json"
  rm -f "$tmp/test_secret"
done < <(jq -r --arg p "$test_idp" '.[] | select((.issuer // "") | startswith($p)) | [.name, .issuer] | @tsv' "$tmp/bundle.json")
# The current override: none yet on a namespace's first deploy (deploy pipeline 3120891349, 2026-11-26: "configmaps
# "kernel-config-override" not found" ended the first apply after the operator had applied the render), so this
# run makes it. Any other failure to read it ends the run: an override rebuilt from nothing would drop the
# secrets the cluster holds.
if ! kubectl -n "$ns" get configmap kernel-config-override -o jsonpath='{.data.override\.json}' > "$tmp/current.json" 2> "$tmp/get.err"; then
  grep -q 'NotFound' "$tmp/get.err" || { cat "$tmp/get.err" >&2; exit 1; }
  echo "override: no kernel-config-override in $ns yet (a first deploy): this run makes it"
  : > "$tmp/current.json"
fi
[ -s "$tmp/current.json" ] || echo '{}' > "$tmp/current.json"
jq --slurpfile bundle "$tmp/bundle.json" --rawfile ms "$tmp/ms_secret" --rawfile google "$tmp/google_secret" \
   --slurpfile test_idp "$tmp/test_idp.json" --arg test_prefix "$test_idp" \
   --argjson apple_ready "$apple_ready" --arg now "$(($(date +%s) * 1000))" '
  (.configs.oauth_config.providers // []) as $old
  | .configs.oauth_config.providers = [
      $bundle[0][] as $p
      | ([ $old[] | select(.name == $p.name) | .client_secret // "" ][0] // "") as $kept
      | (if $p.name == "Microsoft" and ($ms | length) > 0 then $ms
         elif $p.name == "Google" and ($google | length) > 0 then $google
         elif (($p.issuer // "") | startswith($test_prefix)) then ($test_idp[0][$p.name] // "")
         else $kept end) as $secret
      | (if ($secret | length) > 0 then $p + {client_secret: $secret} else $p end)
      | if .apple then .enable = ($apple_ready and (.enable // false))
        elif ((.client_secret // "") | length) == 0 then .enable = false
        else . end
    ]
  | .paths = ((.paths // []) + ["configs.oauth_config.providers"] | unique)
  | .flipped_by = (env.GITLAB_USER_LOGIN // "jody")
  | .reason = "sign-in provider client secrets (Google, Microsoft, the test IdP); the bundle carries ids only"
  | .flipped_at_ms = ($now | tonumber)
' "$tmp/current.json" > "$tmp/override.json"
kubectl -n "$ns" create configmap kernel-config-override --from-file=override.json="$tmp/override.json" \
  --dry-run=client -o yaml | kubectl apply -f - >/dev/null
echo "override: $(jq -c '[.configs.oauth_config.providers[] | {name, enable, secret: ((.client_secret // "") | length > 0)}]' "$tmp/override.json")"
