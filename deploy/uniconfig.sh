#!/usr/bin/env bash
# Copyright (c) 2026 Jody Scott
# SPDX-License-Identifier: Apache-2.0
#
# The fleet's uni-config, assembled in memory (#28; operator#17 step 5): the
# operator assembles the config directory with crypto, provider credentials
# and the Apple key, validates the document and gives its digest. The document holds secrets,
# so it is only ever a shell variable and a pipe here: no file, no argument, no
# job artifact. The digest recorded after validation identifies the redacted
# public record. Apply reassembles and validates the document and checks that
# digest. The pipeline must preserve the exact private inputs used by diff
# for apply, including crypto, provider credentials and the Apple key.
#
# Seatrials still owns four routing rules
# under deploy/bootstrap/tenants. Stage the official init-opa bundle, never
# tenant files, in the fleet document. This does not transfer ownership to
# a tenant registry. With UNI_CONFIG_DIGEST_OUT set, diff renders the document.
# With UNI_CONFIG_DIGEST set, apply renders the checked document again.
#
#   deploy/uniconfig.sh inputs      # check private inputs before contacting the cluster
#   deploy/uniconfig.sh render      # deploy/diff.sh: validated render on stdout, digest on stderr
#   deploy/uniconfig.sh digest      # assemble, validate, print "uni-config sha256:<hex>"
#                                   # and write UNI_CONFIG_DIGEST=... to UNI_CONFIG_DIGEST_OUT
#   UNI_CONFIG_DIGEST=sha256:<hex> deploy/uniconfig.sh document | <the apply step>
#                                   # the apply job: the validated document on stdout if its public
#                                   # record matches the digest diff recorded
#   SCHEMATIC_OPERATOR_DIR          the config directory (deploy/bootstrap by default)
#   FLEET_APPLE_KEY_P8              file variable: the Sign in with Apple .p8 key
#   UNI_OAUTH_PROVIDER_CLIENT_SECRETS_JSON   provider names mapped to private client secrets
#   UNI_CONFIG_CRYPTO               the crypto file (the config directory's crypto.yaml)
#   SCHEMATIC_LOCAL_IMAGES          the registry the pipeline renders against (deploy/diff.sh sets it from
#                                   REGISTRY): when not empty it is the settings' local_images, so the
#                                   registry is in the validated document and its digest; unset or empty,
#                                   operator.yaml's own local_images stands
#
# The operator reads local_images from operator.yaml and no longer reads
# SCHEMATIC_LOCAL_IMAGES (operator#17). So the registry is set in a staging
# directory in tmpfs. The staging directory holds the operator settings,
# links to assembly inputs and the generated policy. It never copies the
# crypto file or the Apple key. The source is unchanged. Needs yq v4 and jq.
set -euo pipefail
set +x
here=$(cd "$(dirname "$0")/.." && pwd)
operator=${OPERATOR:-$here/bin/schematic-operator}
dir=${SCHEMATIC_OPERATOR_DIR:-$here/deploy/bootstrap}
mode=${1:-}
case "$mode" in
  inputs | digest | render) ;;
  document) : "${UNI_CONFIG_DIGEST:?no UNI_CONFIG_DIGEST: apply only the uni-config deploy/uniconfig.sh digest recorded}" ;;
  *) echo "usage: $0 inputs | digest | render | document" >&2; exit 2 ;;
esac
: "${FLEET_APPLE_KEY_P8:?no FLEET_APPLE_KEY_P8: the file variable holding the Sign in with Apple .p8 key}"

# Both jobs must stage the same logical cluster ID in the fleet workspace.
# KernelSourceConfig is editable YAML. The operator accepts an omitted ID,
# but the kernel refuses to start with one missing, padded or over 128 bytes.
yq -o=json '.cluster_id' "$dir/services/kernel.yaml" 2>/dev/null |
  jq -es 'length == 1 and (.[0] | type == "string" and length > 0 and
    utf8bytelength <= 128 and (test("^[\\s\\x1c-\\x1f]|[\\s\\x1c-\\x1f]$") | not))' >/dev/null 2>&1 ||
  { echo "refused: missing or invalid services.kernel.cluster_id" >&2; exit 1; }

if [ "$mode" = inputs ]; then
  for input in "$FLEET_APPLE_KEY_P8" "${UNI_CONFIG_CRYPTO:-$dir/crypto.yaml}"; do
    [ -f "$input" ] && [ -r "$input" ] && [ -s "$input" ] ||
      { echo "refused: missing Apple key or fleet crypto file" >&2; exit 1; }
  done
  exit 0
fi

# The operator expands the document in a private temporary directory during
# validation and dry runs. Require a memory-backed directory in the build container.
[ "$(stat -f -c %T /dev/shm)" = tmpfs ] || { echo "uni-config requires tmpfs at /dev/shm" >&2; exit 1; }

# Only the seatrials bootstrap still uses legacy sign-in rules. Compile those
# with the operator before assembly. Other input directories retain the
# operator's refusal of tenant files. Never write through a link to services/.
stage_routes() {
  local src=$1
  [ ! -e "$src/services/opa" ] && [ ! -L "$src/services/opa" ] || return 1
  [ "$(find "$src/tenants" -mindepth 1 ! -type d -printf '%P\n' | LC_ALL=C sort)" = $'alpha/oauth.yaml\nbeta/oauth.yaml' ] || return 1
  # init-opa tolerates an absent tenant, matcher file or fleet provider list.
  # This fleet requires both tenants and both trial matchers per tenant.
  yq -o=json '.' "$config/operator.yaml" "$src/services/oauth.yaml" "$src/tenants/"{alpha,beta}/oauth.yaml |
    jq -es '[.[1].providers[] | select(.enable == true) | .issuer] as $issuers |
      length == 4 and (.[0].tenants | sort == ["alpha","beta"]) and
      ([.[2:][].claim_matchers[].provider_issuer_url] | unique | length == 4) and
      all(.[2:][]; keys == ["claim_matchers"] and (.claim_matchers | type == "array" and length == 2 and
        all(.[]; (.provider_issuer_url | IN($issuers[])) and
          ([.provider_issuer_url,.claim_key,.claim_value] | all(type == "string" and length > 0)))))' >/dev/null || return 1
  mkdir "$config/services" || return 1
  ln -s "$src/services/"*.yaml "$config/services/" || return 1
  ln -s "$src/tenants" "$config/tenants" || return 1
  "$operator" --dir "$config" init-opa >/dev/null || return 1
  unlink "$config/tenants" || return 1
  [ -s "$config/services/opa/tenants/namespace.rego" ]
}

stage() {
  local src input digest
  src=$(cd "$dir" && pwd) || return 1
  for input in images.yaml secret-versions.yaml service-secrets.yaml public-roots.pem; do
    [ ! -e "$src/$input" ] || ln -s "$src/$input" "$config/$input" || return 1
  done
  if [ -n "${SCHEMATIC_LOCAL_IMAGES:-}" ]; then
    yq '.local_images = strenv(SCHEMATIC_LOCAL_IMAGES)' "$src/operator.yaml" > "$config/operator.yaml" || return 1
  else
    ln -s "$src/operator.yaml" "$config/operator.yaml" || return 1
  fi
  if [[ "$src" -ef "$here/deploy/bootstrap" ]]; then
    stage_routes "$src" || return 1
    # Coop launches echo.ping as a Job, outside the operator's workload image rendering.
    # Replace only the staged link so local runs keep the source tag.
    if [ -n "${SCHEMATIC_LOCAL_IMAGES:-}" ] && [ -f "$config/services/coop.yaml" ]; then
      digest=$(yq -e '.image_digests.pigeonhost' "$config/images.yaml") || return 1
      [[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]] || return 1
      unlink "$config/services/coop.yaml" || return 1
      digest=$digest yq '(.kinds[] | select(.name == "echo.ping") | .image) =
        (strenv(SCHEMATIC_LOCAL_IMAGES) + "/schematic/pigeonhost@" + strenv(digest))' \
        "$src/services/coop.yaml" > "$config/services/coop.yaml" || return 1
    fi
  else
    for input in services tenants; do
      [ ! -e "$src/$input" ] || ln -s "$src/$input" "$config/$input" || return 1
    done
  fi
}

config=$dir
staged=
private=
trap 'rm -rf "$staged" "$private"' EXIT
if [[ "$dir" -ef "$here/deploy/bootstrap" || -n "${SCHEMATIC_LOCAL_IMAGES:-}" ]]; then
  export SCHEMATIC_LOCAL_IMAGES
  staged=$(mktemp -d /dev/shm/uniconfig.XXXXXXXX)
  config=$staged
fi

# The operator's own stderr is never shown: even a parse error can quote its input (deploy/uniconfig-parity.sh).
assemble() {
  local crypto apple
  crypto=$(cat -- "${UNI_CONFIG_CRYPTO:-$dir/crypto.yaml}" 2>/dev/null) && [ -n "$crypto" ] || return 1
  apple=$(cat -- "$FLEET_APPLE_KEY_P8" 2>/dev/null) && [ -n "$apple" ] || return 1
  [ -z "$staged" ] || stage 2>/dev/null || return 1
  UNI_CRYPTO_YAML=$crypto UNI_APPLE_KEY_P8=$apple "$operator" --dir "$config" uni-config assemble \
    --crypto-from-env UNI_CRYPTO_YAML --secret-from-env oauth_apple_signin_key_p8=UNI_APPLE_KEY_P8 \
    --secret-from-env oauth_provider_client_secrets=UNI_OAUTH_PROVIDER_CLIENT_SECRETS_JSON 2>/dev/null
}
doc=$(assemble) || { echo "the uni-config does not assemble (input and operator details are withheld)" >&2; exit 1; }
private=$(mktemp -d /dev/shm/uniconfig.XXXXXXXX)
export TMPDIR="$private"
printf '%s\n' "$doc" | "$operator" validate - >/dev/null 2>&1 ||
  { echo "the assembled uni-config does not validate (the operator's output is withheld)" >&2; exit 1; }
digest=$(printf '%s\n' "$doc" | "$operator" uni-config digest - 2>/dev/null) || digest=
[[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]] || { echo "the operator gave no digest of the assembled uni-config" >&2; exit 1; }
if [ -n "${UNI_CONFIG_DIGEST:-}" ] && [ "$digest" != "$UNI_CONFIG_DIGEST" ]; then
  echo "refused: this uni-config is $digest, not $UNI_CONFIG_DIGEST, the one diff validated; run the pipeline again" >&2
  exit 1
fi
case "$mode" in
  digest | render)
    if [ "$mode" = render ]; then
      printf '%s\n' "$doc" | "$operator" --uni-config - apply --dry-run 2>/dev/null ||
        { echo "the validated uni-config did not render (operator output withheld)" >&2; exit 1; }
      echo "uni-config $digest" >&2
    else
      echo "uni-config $digest"
    fi
    [ -z "${UNI_CONFIG_DIGEST_OUT:-}" ] || echo "UNI_CONFIG_DIGEST=$digest" > "$UNI_CONFIG_DIGEST_OUT" ;;
  document) printf '%s\n' "$doc" ;;
esac
