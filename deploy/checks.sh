#!/usr/bin/env bash
# Copyright (c) 2026 Jody Scott
# SPDX-License-Identifier: Apache-2.0
#
# The post-deploy checks of seatrials, the deploy pipeline's test stage. Each
# needs no person and prints no secret.
#
#   deploy/checks.sh pods          # every pod of the fleet's platform namespace Ready, and
#                                  # each of its Deployments and StatefulSets with its replicas Ready
#   deploy/checks.sh tenant-pods   # the same in each tenant namespace (people's and
#                                  # restore's too), each namespace's pods named
#   deploy/checks.sh cert          # the gateway serves a publicly trusted certificate
#                                  # for the host, valid for CERT_MIN_DAYS (14) more days
#   deploy/checks.sh jwks          # OIDC discovery names the host as issuer; its JWKS has keys
#   deploy/checks.sh signin        # every provider oauth.yaml enables is listed (the test
#                                  # IdP's may be off), and Authorize sends each to its own
#                                  # IdP with its client id
#   deploy/checks.sh opa CONFIGS   # the rendered routing policy (CONFIGS: the configs/
#                                  # directory `schematic-operator generate` writes) sends each
#                                  # tenant's claim matcher to that tenant, and nothing else
#   deploy/checks.sh all [CONFIGS] # all checks including env (opa only with CONFIGS)
#   deploy/checks.sh env           # no container of the fleet's pods has an env
#                                  # var outside the runtime allowlist, or any envFrom (#28)
set -euo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
host=${SEATRIALS_HOST:-seatrials.tacplus.dev}
# The platform namespace operator.yaml names (deploy/namespaces.sh, #4), where
# the deploy account has its Role, and its tenant namespaces, deploymentproxy's,
# where the deploy account reads pods, their logs and events only once
# deploymentproxy binds it there (#85, tacplus-dev/deploymentproxy#39); its
# Deployments and StatefulSets, which tenant-pods reads too (#141), not until
# tacplus-dev/deploymentproxy#65 (until then it says so and judges the pods alone).
namespace=${CHECK_NAMESPACE:-$("$here/deploy/namespaces.sh" platform)}
min_days=${CERT_MIN_DAYS:-14}
failed=0
bad() { echo "FAIL $*"; failed=1; }
good() { echo "ok   $*"; }

# Why each pod that is not Ready is not (2026-11-26: the first deploy through the operator left ten pods not
# Ready for an hour, and the pipeline said only their names): its conditions and containers' states from the
# pods already read, then its last events and its log's end, as far as the deploy account may read them.
pods_why() { # NAMESPACE PODS-JSON
  local namespace=$1 name restarts log
  shift
  while read -r name restarts; do
    [ -n "$name" ] || continue
    echo "       --- $name"
    jq -r --arg n "$name" '.items[] | select(.metadata.name == $n)
      | ([.status.conditions[]? | select(.status == "False" and ((.message // "") != "")) | "\(.type): \(.message)"]
         + [((.status.initContainerStatuses // []) + (.status.containerStatuses // []))[]
            | select(.ready != true and (.state.terminated.reason // "") != "Completed")
            | "\(.name): "
              + (if .state.waiting then "waiting, \(.state.waiting.reason // "no reason")" + (if .state.waiting.message then ": \(.state.waiting.message)" else "" end)
                 elif .state.terminated then "terminated, \(.state.terminated.reason // "no reason") (exit \(.state.terminated.exitCode))"
                 else "running, not ready" end)
              + (if (.restartCount // 0) > 0 then ", \(.restartCount) restarts, the last ended \(.lastState.terminated.reason // "?") (exit \(.lastState.terminated.exitCode // "?"))" else "" end)])
      | .[] | "         " + .[0:400]' <<<"$1"
    kubectl get events -n "$namespace" --field-selector "involvedObject.name=$name" -o json 2>/dev/null |
      jq -r '[.items[] | select(.type != "Normal")] | sort_by(.lastTimestamp // .eventTime // "") | .[-3:][]
        | "         event \(.reason): \(.message // "")"[0:400]' 2>/dev/null || true
    # The log of the run that ended, or, when that gives nothing (a container that has not run twice makes
    # --previous fail for the whole pod: stratum, 2026-11-27, crash-looped for a day with no line shown), the
    # log of the run that is. Lines to 600: a refusal's reason is at the end of a long one.
    if [ "$restarts" -gt 0 ]; then
      log=$(kubectl logs -n "$namespace" "$name" --all-containers --previous --tail=12 2>/dev/null || true)
      [ -n "$log" ] || log=$(kubectl logs -n "$namespace" "$name" --all-containers --tail=12 2>/dev/null || true)
      [ -z "$log" ] || cut -c1-600 <<<"$log" | sed 's/^/         log| /'
    fi
  done < <(jq -r '.items[] | select(.status.phase | IN("Succeeded", "Failed") | not)
    | select([.status.conditions[]? | select(.type == "Ready" and .status == "True")] | length == 0)
    | "\(.metadata.name) \([((.status.initContainerStatuses // []) + (.status.containerStatuses // []))[] | .restartCount // 0] | add // 0)"' <<<"$1")
}

# check_pods CHECK NAMESPACE [EMPTY_WHY]: every pod of NAMESPACE that has not finished is Ready, and there is one,
# unless EMPTY_WHY says why the namespace runs nothing. Finished is Succeeded or Failed: a Failed pod never runs
# again, its controller has replaced it, and the cluster keeps it until pod GC (seatrials deploys U and V,
# 2026-11-29, #96: the crash-loop of tacplus-dev/operator#61 left them). Each is named, not counted; its
# replacement is, as any pod. Then NAMESPACE's workloads (check_workloads): a pod never made is none of the above.
check_pods() {
  local check=$1 ns=$2 empty_why=${3:-} json err not_ready total
  if ! json=$(kubectl get pods -n "$ns" -o json 2>/dev/null); then
    # Asked again for kubectl's error alone: a warning on stderr is no part of the JSON.
    err=$(kubectl get pods -n "$ns" -o json 2>&1 >/dev/null || true)
    if [[ "$err" == *Forbidden* ]]; then
      bad "$check: $ns: the deploy account may not read its pods (deploymentproxy binds it there: tacplus-dev/deploymentproxy#39):"
    else bad "$check: $ns: its pods cannot be read:"; fi
    head -n3 <<<"$err" | cut -c1-400 | sed 's/^/       /'; return
  fi
  jq -r --arg check "$check" '.items[] | select(.status.phase == "Failed")
    | "     \($check): terminated, not counted: \(.metadata.namespace)/\(.metadata.name) (Failed, \(.status.reason // "no reason"))"' <<<"$json"
  total=$(jq '[.items[] | select(.status.phase | IN("Succeeded", "Failed") | not)] | length' <<<"$json")
  not_ready=$(jq -r '.items[] | select(.status.phase | IN("Succeeded", "Failed") | not)
    | select([.status.conditions[]? | select(.type == "Ready" and .status == "True")] | length == 0)
    | "\(.metadata.namespace)/\(.metadata.name) (\(.status.phase))"' <<<"$json")
  if [ "$total" -eq 0 ]; then
    if [ -n "$empty_why" ]; then good "$check: none in $ns ($empty_why)"; else bad "$check: none in $ns"; fi
    check_workloads "$check" "$ns"; return
  fi
  if [ -n "$not_ready" ]; then
    bad "$check: not Ready in $ns:"; sed 's/^/       /' <<<"$not_ready"
    pods_why "$ns" "$json"
  else
    good "$check: all $total Ready in $ns: $(jq -r '[.items[] | select(.status.phase | IN("Succeeded", "Failed") | not) | .metadata.name] | sort | join(", ")' <<<"$json")"
  fi
  check_workloads "$check" "$ns"
}

# check_workloads CHECK NAMESPACE: each Deployment and StatefulSet of NAMESPACE (what the operator renders there:
# a service's, a tenant's Stratum) has as many Ready replicas as it wants. The pods that exist being Ready is not
# enough (#141): a gateway evicted and not replaced, or never created, leaves no pod to be not Ready. One that
# wants 0 replicas (spec.replicas unset is 1) is not required. Jobs are no workload: pigeons' run and finish.
check_workloads() {
  local check=$1 ns=$2 json err short
  if ! json=$(kubectl get deployments,statefulsets -n "$ns" -o json 2>/dev/null); then
    err=$(kubectl get deployments,statefulsets -n "$ns" -o json 2>&1 >/dev/null || true)
    if [[ "$err" == *Forbidden* && "$ns" != "$namespace" ]]; then
      # A tenant namespace: deploymentproxy's reader Role grants pods, their logs and events, not apps
      # (tacplus-dev/deploymentproxy#65 asks for the read). Said, and the pods judged alone, as before #141;
      # the moment the grant is live the read succeeds and the workloads are judged too.
      echo "     $check: $ns: the deploy account may not read its Deployments and StatefulSets (tacplus-dev/deploymentproxy#65), so only its pods are judged:"
    elif [[ "$err" == *Forbidden* ]]; then
      bad "$check: $ns: the deploy account may not read its Deployments and StatefulSets, so whether each has its replicas is unknown (its Role grants the read: tacplus-dev/cluster's render):"
    else bad "$check: $ns: its Deployments and StatefulSets cannot be read:"; fi
    head -n3 <<<"$err" | cut -c1-400 | sed 's/^/       /'; return
  fi
  json=$(jq '[.items[] | {name: "\(.kind | ascii_downcase)/\(.metadata.name)",
    want: (.spec.replicas // 1), ready: (.status.readyReplicas // 0)} | select(.want > 0)] | sort_by(.name)' <<<"$json")
  short=$(jq -r '.[] | select(.ready < .want) | "\(.name) (\(.ready) of \(.want) Ready)"' <<<"$json")
  if [ -n "$short" ]; then
    bad "$check: workloads short of Ready replicas in $ns:"; sed 's/^/       /' <<<"$short"; return
  fi
  if [ "$(jq length <<<"$json")" -eq 0 ]; then good "$check: no workload in $ns wants a replica"; return; fi
  good "$check: every workload has its replicas Ready in $ns: $(jq -r 'map("\(.name) \(.ready)/\(.want)") | join(", ")' <<<"$json")"
}

# Each tenant namespace of operator.yaml, people's and restore's (deploy/namespaces.sh): each tenant's Stratum,
# doppelganger and tenantecho, people's Stratum. Restore's runs nothing since redo is one /system instance in the
# platform namespace (tacplus-dev/operator#57), so it may be empty; a pod there is checked like any.
check_tenant_pods() {
  local ns restore
  restore=$namespace-00000002
  while read -r ns; do
    [ "$ns" != "$namespace" ] || continue
    if [ "$ns" = "$restore" ]; then
      check_pods tenant-pods "$ns" "nothing runs there since redo moved to the platform namespace"
    else check_pods tenant-pods "$ns"; fi
  done < <("$here/deploy/namespaces.sh")
}

# SECRETS_PATH names the mount. Runtime tuning is scoped separately to
# consumers of operator.runtime_memory, never arbitrary container names.
env_allow='SECRETS_PATH'

# check_env: each container, init container and ephemeral container (a debug container added to a running pod,
# which no render holds) of the fleet's pods has only allowlisted env names and no envFrom (a
# Secret's or ConfigMap's keys, which no allowlist bounds). Only the restore namespace can be empty.
# Check runtime tuning literals against the rendered format. Never print values.
check_env() {
  local ns namespaces
  if ! namespaces=$("$here/deploy/namespaces.sh") || [ -z "$namespaces" ]; then
    bad "env: cannot list fleet namespaces"; return
  fi
  check_namespace_env "$namespace"
  while read -r ns; do
    [ -n "$ns" ] && [ "$ns" != "$namespace" ] || continue
    check_namespace_env "$ns"
  done <<<"$namespaces"
}

check_namespace_env() {
  local ns=$1 json total found
  if ! json=$(kubectl get pods -n "$ns" -o json 2>/dev/null); then
    bad "env: pods cannot be read in $ns"; return
  fi
  if ! total=$(jq -es '
    if length == 1 and (.[0] | type == "object" and (.items | type == "array"))
    then .[0].items | length
    else error("invalid pod list")
    end' <<<"$json" 2>/dev/null); then
    bad "env: invalid pod list"; return
  fi
  if [ "$total" -eq 0 ]; then
    if [ "$ns" = "$namespace-00000002" ]; then
      good "env: no pods expected in $ns"; return
    fi
    bad "env: no pods found in $ns"; return
  fi
  if ! found=$(jq -L "$here/deploy" -r --arg allow "$env_allow" '
    include "runtime-env";
    def named: type == "object" and (.name | type == "string" and length > 0);
    def optional_array: if . == null or type == "array" then . // [] else error("invalid array") end;
    ($allow | split(" ")) as $ok | .items[]
    | if (.metadata | named | not) or (.spec.containers | type != "array" or length == 0)
      then error("invalid pod")
      else .
      end
    | .metadata.name as $pod
    | (.spec.containers | map(.name)) as $apps
    | ((.spec.initContainers | optional_array) + .spec.containers + (.spec.ephemeralContainers | optional_array))[]
    | if named then . else error("invalid container") end
    | .name as $c
    | ((.env | optional_array)[] | if named then . else error("invalid env entry") end
       | select((($c | IN($apps[])) and runtime_memory_env($c)) | not) | select(.valueFrom != null or (.name | IN($ok[]) | not)) | "\($pod)/\($c): \(.name)\(if .valueFrom != null then " (valueFrom)" else "" end)"),
      (select((.envFrom | optional_array) | length > 0) | "\($pod)/\($c): envFrom")' <<<"$json" 2>/dev/null); then
    bad "env: invalid pod list"; return
  fi
  if [ -n "$found" ]; then
    bad "env: outside the allowlist ($env_allow and scoped runtime memory) in $ns:"; sed 's/^/       /' <<<"$found"; return
  fi
  good "env: every container's env is within the allowlist ($env_allow and scoped runtime memory) in $ns"
}

check_cert() {
  local pem
  pem=$(openssl s_client -connect "$host:443" -servername "$host" -verify_hostname "$host" \
    -verify_return_error </dev/null 2>/dev/null | openssl x509) ||
    { bad "cert: $host:443 does not serve a certificate that verifies for $host"; return; }
  local about; about=$(openssl x509 -noout -subject -issuer -enddate <<<"$pem" | tr '\n' ' ')
  if ! openssl x509 -noout -checkend $((min_days * 86400)) <<<"$pem" >/dev/null; then
    bad "cert: expires within $min_days days (renewal is not happening): $about"; return
  fi
  good "cert: $about"
}

check_jwks() {
  local disc issuer uri jwks
  disc=$(curl -fsS "https://$host/.well-known/openid-configuration") || { bad "jwks: no OIDC discovery"; return; }
  issuer=$(jq -r '.issuer // empty' <<<"$disc"); uri=$(jq -r '.jwks_uri // empty' <<<"$disc")
  [ "$issuer" = "https://$host" ] || { bad "jwks: discovery names issuer [$issuer], not https://$host"; return; }
  jwks=$(curl -fsS "$uri") || { bad "jwks: $uri does not answer"; return; }
  if ! jq -e '(.keys | length) > 0 and all(.keys[]; (.kid // "") != "" and (.kty // "") != "")' <<<"$jwks" >/dev/null; then
    bad "jwks: $uri holds no usable key"; return
  fi
  good "jwks: $(jq -r '[.keys[] | "\(.kty) \(.kid)"] | join(", ")' <<<"$jwks")"
}

check_signin() {
  local want listed name index issuer client redirect rhost ihost
  want=$(yq -o=json '.providers' "$here/deploy/bootstrap/services/oauth.yaml" |
    jq '[.[] | select(.enable == true) | {name, issuer, client_id}]')
  listed=$(curl -fsS -X POST -H 'Content-Type: application/json' -d '{}' "https://$host/oauth/Auth/ListProviders") ||
    { bad "signin: ListProviders does not answer"; return; }
  while IFS=$'\t' read -r name issuer client; do
    # proto3 JSON omits a zero provider_index.
    index=$(jq -r --arg n "$name" 'first(.providers[] | select(.name == $n) | (.providerIndex // 0)) // empty' <<<"$listed")
    if [ -z "$index" ]; then
      # deploy/signin-secrets.sh turns the test IdP's providers off while it is
      # down; its own job checks it (test-idp/signin.sh).
      case "$issuer" in https://idp.test.tacplus.dev:8443/realms/*)
        echo "skip signin: $name is off (the test IdP: test-idp/README.md)"; continue ;; esac
      bad "signin: $name is not listed (its credential is not in place?)"; continue
    fi
    redirect=$(curl -fsS -X POST -H 'Content-Type: application/json' \
      -d "{\"provider_index\":$index,\"callback_url\":\"https://$host/\"}" "https://$host/oauth/Auth/Authorize" |
      jq -r '.redirectUrl // empty') || true
    rhost=$(sed -E 's|^https://([^/?]+).*|\1|' <<<"$redirect"); ihost=$(sed -E 's|^https://([^/?]+).*|\1|' <<<"$issuer")
    if [ "$rhost" != "$ihost" ] || [[ "$redirect" != *"client_id=$(jq -rn --arg c "$client" '$c | @uri')"* ]]; then
      bad "signin: $name's Authorize does not send to $ihost with client_id $client"; continue
    fi
    good "signin: $name -> $rhost"
  done < <(jq -r '.[] | [.name, .issuer, .client_id] | @tsv' <<<"$want")
}

check_opa() {
  local configs=$1 tmp policy f tenant iss key value got
  tmp=$(mktemp -d); policy=$tmp/namespace.rego
  # The policy is a file of the bootstrap config, as text or base64.
  for f in "$configs"/*.yaml; do
    yq -o=json '.' "$f" | jq -r '[.. | strings | ., (try @base64d catch "")
      | select(test("(?m)^package entitlements\\.tenants$"))] | first // empty' > "$policy"
    [ -s "$policy" ] && break
  done
  if [ ! -s "$policy" ]; then bad "opa: no tenants routing policy in $configs"; rm -rf "$tmp"; return; fi
  ask() { # input JSON -> the namespace the policy answers
    opa eval --format raw -d "$policy" --stdin-input 'data.entitlements.tenants.namespace' <<<"$1"
  }
  for f in "$here"/deploy/bootstrap/tenants/*/oauth.yaml; do
    tenant=/tenants/$(basename "$(dirname "$f")")
    while IFS=$'\t' read -r iss key value; do
      got=$(ask "$(jq -n --arg i "$iss" --arg k "$key" --arg v "$value" '{claims: {provider_iss: $i, ($k): $v}}')")
      if [ "$got" = "$tenant" ]; then good "opa: $iss $key=$value -> $tenant"
      else bad "opa: $iss $key=$value -> [$got], want $tenant"; fi
      got=$(ask "$(jq -n --arg i "$iss" --arg k "$key" --arg v "other-$value" '{claims: {provider_iss: $i, ($k): $v}}')")
      if [ -z "$got" ]; then good "opa: $iss $key=other-$value -> no tenant"
      else bad "opa: $iss $key=other-$value -> [$got], want no tenant"; fi
    done < <(yq -o=json '.claim_matchers // []' "$f" | jq -r '.[] | [.provider_issuer_url, .claim_key, .claim_value] | @tsv')
  done
  rm -rf "$tmp"
}

case "${1:-}" in
  pods) check_pods pods "$namespace" ;;
  tenant-pods) check_tenant_pods ;;
  cert) check_cert ;;
  jwks) check_jwks ;;
  signin) check_signin ;;
  opa) [ -n "${2:-}" ] || { echo "usage: $0 opa CONFIGS_DIR" >&2; exit 2; }; check_opa "$2" ;;
  all) check_pods pods "$namespace"; check_env; check_tenant_pods; check_cert; check_jwks; check_signin; [ -z "${2:-}" ] || check_opa "$2" ;;
  env) check_env ;;
  *) echo "usage: $0 pods | tenant-pods | cert | jwks | signin | opa CONFIGS_DIR | all [CONFIGS_DIR] | env" >&2; exit 2 ;;
esac
exit "$failed"
