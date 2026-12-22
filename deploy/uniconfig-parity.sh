#!/usr/bin/env bash
# Copyright (c) 2026 Jody Scott
# SPDX-License-Identifier: Apache-2.0
#
# Compare the two fleet renders offline at the operator pin (operator#17).
# Keys are ephemeral. Service image digests are fixtures derived from fleet.lock.
# Exit 0 includes the known refusals, the missing routes and no unexpected environment
# inputs (#28). Any other delta fails.
#
# Needs bin/schematic-operator (or OPERATOR), yq v4, jq, openssl and opa.
# The optional chart check also needs helm and the pinned operator checkout.
#   deploy/uniconfig-parity.sh
#   OPERATOR_SRC=/checkout/of/pinned/operator deploy/uniconfig-parity.sh
set -euo pipefail
set +x
here=$(cd "$(dirname "$0")/.." && pwd)
operator=${OPERATOR:-$here/bin/schematic-operator}
for tool in "$operator" opa yq jq openssl; do
  command -v "$tool" >/dev/null || { echo "FAIL  missing required tool $tool  fleet" >&2; exit 1; }
done
operator=$(realpath "$(command -v "$operator")")
src=${OPERATOR_SRC:-}
if [ -n "$src" ]; then src=$(realpath -m "$src"); fi
umask 077
tmp=$(mktemp -d)
stage="prepare private fixtures" owner=fleet
routing='kernel (verified domain-to-tenant mapping, operator#17 Q1/Q2) + oauth (sign-in start lookup)'
trace='operator (KernelSourceConfig)'
versions="operator (Jody's Q4 puts secret versioning outside the platform contract)"
signin='operator + fleet'
rows=()
check() { stage=$1; owner=${2:-fleet}; }
result() { rows+=("$1  $stage  $owner"); }
finish() {
  local status=$?
  trap - EXIT
  if ((status)); then result FAIL; status=1; fi
  rm -rf "$tmp"
  printf '\nResult  Check  Owner\n'
  printf '%s\n' "${rows[@]}"
  exit "$status"
}
trap finish EXIT
# Even parse errors from a tool can quote its input. Only our own diagnostics
# and the verified public routing output go to the terminal.
exec 2>"$tmp/diagnostics"
cd "$tmp"
today=$tmp/today
uni=$tmp/uni
mkdir "$today" "$uni"
git -C "$here" archive HEAD:deploy/bootstrap | tar -x -C "$today"
# Set a synthetic installation ID before copying the baseline services into the UniConfig fixture.
yq -i '.cluster_id = "fixture-cluster"' "$today/services/kernel.yaml"
# The regression test takes one delegate out of the committed config.
if [ "${PARITY_MISSING_DELEGATE:-0}" = 1 ]; then
  yq -i 'del(.delegates[] | select(.name == "tenantecho" and .tenant_namespace == "/tenants/alpha"))' "$today/services/kernel.yaml"
fi
# Seatrials supplies all four budgets explicitly. An operator with no runtime
# tuning fields must not silently replace a configured deployment at cutover.
check 'fleet supplies explicit runtime memory budgets'
yq -o=json '.runtime_memory' "$today/operator.yaml" |
  jq -e '[.kernel_heap_mib, .eventbus_heap_mib, .stratum_heap_mib, .java_initial_mib] | all(type == "number" and . > 0)' >/dev/null
result OK
cp -R "$today/operator.yaml" "$today/services" "$today/public-roots.pem" "$uni/"
export SCHEMATIC_LOCAL_IMAGES=example.invalid/seatrials
# The direct renders need the registry that uniconfig.sh stages for the
# deployment. The operator reads it from the document, never the environment.
yq -i '.local_images = strenv(SCHEMATIC_LOCAL_IMAGES)' "$uni/operator.yaml"
export SCHEMATIC_OPERATOR_DIR=$today
fqdn=$(yq -er '.fqdn' "$today/operator.yaml")
gateways=$(yq -er '.topology.gateway_nodes // 1' "$today/operator.yaml")
"$operator" init ca >/dev/null
"$operator" init cluster --fqdn "$fqdn" --type small --gateways "$gateways" --dev >/dev/null
cp "$uni/operator.yaml" "$today/operator.yaml"
hash() { sha256sum | cut -d' ' -f1; }
awk '/^    - name: / { print $3 }' "$here/fleet.lock" > services.list
test -s services.list
{
  echo 'image_digests:'
  while read -r service; do printf '  %s: sha256:%s\n' "$service" "$(printf %s "$service" | hash)"; done < services.list
} > "$today/images.yaml"
cp "$today/images.yaml" "$uni/"
openssl ecparam -name prime256v1 -genkey -noout | openssl pkcs8 -topk8 -nocrypt > apple.p8

check 'second generate preserves crypto.yaml'
"$operator" generate --output "$tmp/charts" >/dev/null
cp "$today/crypto.yaml" crypto.first
"$operator" generate --output "$tmp/charts" >/dev/null
cmp -s crypto.first "$today/crypto.yaml"
result SAME

# generate and every dry run add a delegate kernel.yaml lacks; the operator in cluster does not, so the release would
# never be the render diff showed, and its first upgrade of an installed fleet would restart kernel (operator#98).
check 'generate finds no delegate missing from kernel.yaml' operator
cmp -s "$uni/services/kernel.yaml" "$today/services/kernel.yaml"
result SAME

# Distinct synthetic values make a swapped provider detectable. The test
# Apple provider uses a regular client secret, unlike Apple's private key.
openssl rand -hex 32 >provider-nonce
UNI_OAUTH_PROVIDER_CLIENT_SECRETS_JSON=$(yq -o=json '.providers' "$today/services/oauth.yaml" |
  jq -c --rawfile key provider-nonce 'map(select(.enable and (.apple | not) and (.client_auth | IN("CLIENT_AUTH_FEDERATED", 2) | not))
    | {key:.name, value:("synthetic-" + ($key | rtrimstr("\n")) + (.name | @base64))}) | from_entries')
export UNI_OAUTH_PROVIDER_CLIENT_SECRETS_JSON
assemble() {
  PARITY_CRYPTO_YAML="$(cat "$today/crypto.yaml")" PARITY_APPLE_KEY_P8="$(cat apple.p8)" \
    SCHEMATIC_OPERATOR_DIR="$1" "$operator" uni-config assemble --crypto-from-env PARITY_CRYPTO_YAML \
    --secret-from-env oauth_apple_signin_key_p8=PARITY_APPLE_KEY_P8 \
    --secret-from-env oauth_provider_client_secrets=UNI_OAUTH_PROVIDER_CLIENT_SECRETS_JSON
}
refusal() {
  local reason=$1
  shift
  if "$@" >/dev/null 2>refusal.err; then return 1; fi
  grep -Fq -- "$reason" refusal.err
  echo "$reason"
  result REFUSED
}
check 'assemble with tenants/alpha' "$routing"
refusal "tenants/alpha: tenant configuration belongs in the tenant's own uni-config" assemble "$today"

check 'validate services.kernel.trace_roles' "$trace"
cat > "$uni/secret-versions.yaml" <<'YAML'
crypto: projects/tacplus-dev/secrets/fleet-crypto-seatrials/versions/1
oauth_provider_client_secrets: projects/fixture/secrets/providers/versions/1
oauth_apple_signin_key_p8: projects/tacplus-dev/secrets/apple-signin-seatrials/versions/1
YAML
assemble "$uni" > uc.yaml
# The operator reads kernel.yaml's trace_roles since 25092bf (images/pins.yaml's operator_commit carries it).
"$operator" validate - < uc.yaml >/dev/null
result OK

ns=tac-seatrials
secret="Secret/$ns/kernel-0-config"
sts="StatefulSet/$ns/kernel"
# Each map key includes the namespace, even for names shared across tenants.
index_objects() {
  yq -o=json -I=0 '.' "$1" | jq -s '
    reduce (.[] | select(. != null)) as $o ({};
      ([$o.kind, ($o.metadata.namespace // ""), $o.metadata.name] | join("/")) as $id |
      if has($id) then error("duplicate object") else .[$id] = $o end)'
}
config_text() { jq -ej --arg s "$secret" '.[$s].stringData["config.yaml"] | strings' "$1"; }

check 'today carries trace_roles into kernel-0-config' "$trace"
yq -e 'has("trace_roles")' "$today/services/kernel.yaml" >/dev/null
"$operator" apply --dry-run > committed.yaml
index_objects committed.yaml > committed.json
config_text committed.json | yq -o=json '.' | jq -e 'any(.. | objects; has("trace_roles"))' >/dev/null
result OK
# The regression test changes one supported setting in the uni fixture only.
if [ "${PARITY_EXTRA_SERVICE_EDIT:-0}" = 1 ]; then
  yq -i '.health_poll_interval_seconds = 47' "$uni/services/gateway.yaml"
fi

check 'validate without secret_versions.crypto' "$versions"
mv "$uni/secret-versions.yaml" versions.yaml
assemble "$uni" > unversioned.yaml
"$operator" validate - < unversioned.yaml >/dev/null
yq -e '(.secret_versions // .secretVersions // {}) | length == 0' unversioned.yaml >/dev/null
result OK

check 'assembled document validates' operator
mv versions.yaml "$uni/secret-versions.yaml"
assemble "$uni" > uc.yaml
yq -e '(.secret_versions // .secretVersions // {}) | length == 3' uc.yaml >/dev/null
"$operator" validate - < uc.yaml >/dev/null
result OK
render_uni() {
  # --dir selects the actual expansion directory, including on restart.
  (cd "$1" && unset SCHEMATIC_OPERATOR_DIR && "$operator" --dir "$1" --uni-config "$tmp/$2" apply --dry-run)
}
check 'render the two deployment manifests'
"$operator" apply --dry-run > today.yaml
mkdir fresh
render_uni "$tmp/fresh" uc.yaml > uni.yaml
result OK

check 'version metadata leaves the workload render unchanged' operator
mkdir unversioned
render_uni "$tmp/unversioned" unversioned.yaml > unversioned-render.yaml
cmp -s uni.yaml unversioned-render.yaml
result SAME

# ci_uniconfig (ci/lib.sh) puts the installation's binding in kernel.yaml; the installer put the same one in the unbound
# document it was given (operator pkg/bootstrap/cloud_install.go, bindKernel, sorted as its YAML is). Both must be one render, or an ordinary deploy would
# change the installed kernel StatefulSet, whose claim template is immutable (#157).
check 'the installation binding renders as the installer bound it'
bind_kernel() { # OUT VOLUME_ID
  cp -R "$uni" "$tmp/bound-$1"
  BINDING="{\"installation_id\":\"aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee\",\"volume_id\":\"$2\"}" \
    yq -i '.installation = env(BINDING)' "$tmp/bound-$1/services/kernel.yaml"
  assemble "$tmp/bound-$1" > "$1.yaml"
  "$operator" validate - < "$1.yaml" >/dev/null
  mkdir "$tmp/run-$1"
  render_uni "$tmp/run-$1" "$1.yaml" > "$1-render.yaml"
}
bind_kernel bound 99999999-8888-4777-8666-555555555555
bind_kernel rebound 12121212-3434-4565-8787-909090909090
yq '.services.kernel |= (from_yaml | .installation = {"volume_id": "99999999-8888-4777-8666-555555555555",
    "installation_id": "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"} | sort_keys(.) | to_yaml)' uc.yaml > installer.yaml
mkdir "$tmp/run-installer"
render_uni "$tmp/run-installer" installer.yaml > installer-render.yaml
cmp -s bound-render.yaml installer-render.yaml
claims() { yq -o=json 'select(.kind == "StatefulSet" and .metadata.name == "kernel") | .spec.volumeClaimTemplates' "$1"; }
claims bound-render.yaml | jq -es 'length == 1 and (.[0] | length == 1 and .[0].spec.accessModes == ["ReadWriteOncePod"])' >/dev/null
# With no binding, or another, it is another document and another render: apply refuses it by digest.
if cmp -s bound-render.yaml uni.yaml || cmp -s bound-render.yaml rebound-render.yaml; then false; fi
for doc in uc bound rebound; do "$operator" uni-config digest - < "$doc.yaml"; done | sort -u | jq -Rse 'split("\n") | length == 4' >/dev/null
result SAME

check 'index the two deployment manifests'
index_objects today.yaml > today.json
index_objects uni.yaml > uni.json

# These four public sign-ins are also the oracle for the policy diff and the CLI.
cat > routes <<'ROUTES'
https://accounts.google.com email_domain seabeam.net /tenants/alpha
https://idp.test.tacplus.dev:8443/realms/google email_domain alpha.test /tenants/alpha
https://idp.test.tacplus.dev:8443/realms/microsoft email_domain beta.test /tenants/beta
https://login.microsoftonline.com/common/v2.0 tid ec3604c3-01c7-4537-aa2b-c39874000664 /tenants/beta
ROUTES
while read -r issuer key value tenant; do
  printf -- '-namespace := "%s" if {\n-\tinput.claims.provider_iss == "%s"\n-\tinput.claims["%s"] == "%s"\n-}\n-\n' \
    "$tenant" "$issuer" "$key" "$value"
  jq -cn --arg issuer "$issuer" --arg k "$key" --arg v "$value" --arg ns "$tenant" \
    '{match:"claim", $issuer, claim_key:$k, claim_value:$v, namespace:$ns}' >> expected.routes
done < routes > expected.removals

# First compare the exact objects. Then remove only the verified policy bytes
# and the verified checksum from the comparison, retaining every other field.
changed_names() {
  jq -nr --slurpfile a "$1" --slurpfile b "$2" '
    ($a[0] + $b[0] | keys[]) as $k | select($a[0][$k] != $b[0][$k]) | $k'
}
echo 'Differing objects (today / uni-config)'
changed_names today.json uni.json
policy='.configs.opa_config.entitlements_policy.bundle.directories[].files[] | select(.name == "namespace.rego")'
for side in today uni; do
  check "read $secret stringData.config.yaml ($side)" "$routing"
  config_text "$side.json" > "$side.config"
  yq -o=json '.' "$side.config" > "$side.config.json"
  jq -er "[$policy | .content] | select(length == 1) | .[0]" "$side.config.json" > "$side.content"
  base64 -d "$side.content" > "$side.rego"
done
# An omitted policy restores default watch roles. The rendered empty message
# may omit its default-valued fields, but the message itself must survive.
check 'today and UniConfig preserve the explicitly disabled trace policy' "$trace"
for side in today uni; do
  jq -ef "$here/deploy/trace-roles.jq" "$side.config.json" >/dev/null
done
result OK
check 'both renders disable gateway trace propagation' gateway
for side in today uni; do
  jq -e '.configs.gateway_config.disable_trace_propagation == true' "$side.config.json" >/dev/null
done
result OK
check "$secret namespace.rego loses four tenant rules" "$routing"
diff_status=0
diff -U0 --label today/namespace.rego --label uni-config/namespace.rego today.rego uni.rego > policy.diff || diff_status=$?
awk 'NR > 2 && !/^@@/' policy.diff > actual.removals
if [[ $diff_status != 1 ]] || ! cmp -s expected.removals actual.removals; then
  echo "UNEXPECTED  $secret stringData.config.yaml namespace.rego.content"
  exit 1
fi
cat policy.diff
result DIFFERS

check "$sts pod template checksum/config-0 follows config.yaml" operator
for side in today uni; do
  checksum=$(jq -er --arg sts "$sts" '.[$sts].spec.template.metadata.annotations["checksum/config-0"]' "$side.json")
  [[ "$checksum" = "$(hash < "$side.config")" ]]
  # Mask only the one encoded policy, even within the literal config.yaml.
  jq --arg s "$secret" --arg sts "$sts" --rawfile encoded "$side.content" '
    (.[$s].stringData["config.yaml"] |=
      (split($encoded | rtrimstr("\n")) |
       if length == 2 then join("<namespace.rego>") else error("expected one encoded policy") end)) |
    del(.[$sts].spec.template.metadata.annotations["checksum/config-0"])' "$side.json" > "$side.rest"
done
result DIFFERS

# Report only the path to each difference, including added/removed keys whose
# value is null. For the kernel config descend into its embedded YAML as well.
field_diffs() {
  jq -nr --slurpfile a "$1" --slurpfile b "$2" --arg prefix "${3:-}" '
    def diffs($a; $b; $p):
      if $a == $b then empty
      elif ($a|type) == ($b|type) and ($a|type|IN("object","array")) then
        (($a|keys) + ($b|keys) | unique[]) as $k | ($p + [$k]) as $path |
        if ($a|has($k)) and ($b|has($k)) then diffs($a[$k]; $b[$k]; $path) else $path end
      else $p end;
    diffs($a[0]; $b[0]; []) |
    if $prefix == "" then .[0] + " " + (.[1:] | tojson) else $prefix + tojson end'
}
oauth="Deployment/$ns/oauth0"
check 'only UniConfig supplies the OAuth rollout checksum' operator
jq -e --arg id "$oauth" '.[$id].spec.template.metadata.annotations | has("checksum/secrets") | not' today.rest >/dev/null
jq -e --arg id "$oauth" '.[$id].spec.template.metadata.annotations["checksum/secrets"] | test("^[0-9a-f]{64}$")' uni.rest >/dev/null
jq --arg id "$oauth" 'del(.[$id].spec.template.metadata.annotations["checksum/secrets"])' uni.rest > checked.rest
mv checked.rest uni.rest
result DIFFERS

check 'provider inputs reach only the kernel config' operator
jq -e '.configs.oauth_config.providers |
  map(select(.client_secret != null) | {key:.name,value:.client_secret}) | from_entries ==
  (env.UNI_OAUTH_PROVIDER_CLIENT_SECRETS_JSON | fromjson)' uni.config.json >/dev/null
# No copy elsewhere in the embedded configuration or the other objects.
jq -e 'del(.configs.oauth_config.providers[].client_secret) | tostring | contains("synthetic-") | not' uni.config.json >/dev/null
jq -e --arg s "$secret" 'del(.[$s].stringData["config.yaml"]) | tostring | contains("synthetic-") | not' uni.json >/dev/null
# Only omit verified client_secret lines, leaving the rest of the YAML literal.
jq --arg s "$secret" '.[$s].stringData["config.yaml"] |=
  (split("\n") | map(select(test("^ +client_secret: .*synthetic-") | not)) | join("\n"))' uni.rest > checked.rest
mv checked.rest uni.rest
if grep -Fq 'synthetic-' uni.rest; then exit 1; fi
result OK
check 'all other manifest fields'
field_diffs today.rest uni.rest > unexpected
if [ -s unexpected ]; then
  sed 's/^/UNEXPECTED  /' unexpected
  # Name the nested field if another kernel setting changed.
  for side in today uni; do
    jq "($policy | .content) = null" "$side.config.json" > "$side.config.rest"
  done
  field_diffs today.config.rest uni.config.rest "UNEXPECTED  $secret stringData config.yaml "
  exit 1
fi
result SAME

check 'Apple key unrendered and both oauth pods reference oauth-pipeline-secrets' "$signin"
# The environment strips the final LF. Look for a unique PEM body line (also
# catches indented/escaped PEM) and both possible base64 encodings.
has_no_apple_key() {
  jq -Rse --rawfile pem "${2:-apple.p8}" '
    . as $text | ($pem | rtrimstr("\n")) as $key |
    all(($key | split("\n")[1]), ($key | @base64), ($pem | @base64);
        . as $needle | $text | contains($needle) | not)' "$1" >/dev/null
}
yq -o=json '.secrets.oauth_apple_signin_key_p8' uc.yaml |
  jq -e --rawfile pem apple.p8 '. == ($pem | rtrimstr("\n"))' >/dev/null
# The operator rolls the OAuth pod when the private key changes.
yq -o=json '.operator |= from_yaml' uc.yaml | jq -e '.operator.topology.oauth_nodes == 1' >/dev/null
expected=$(yq -o=json '.secrets.oauth_apple_signin_key_p8' uc.yaml | jq -cj '{apple_signin_key_p8:@base64}' | hash)
[[ "$expected" = "$(jq -r --arg ns "$ns" '.["Deployment/"+$ns+"/oauth0"].spec.template.metadata.annotations["checksum/secrets"]' uni.json)" ]]
for side in today uni; do
  has_no_apple_key "$side.yaml"
  jq -e --arg ns "$ns" 'any(.["Deployment/"+$ns+"/oauth0"].spec.template.spec.volumes[];
    .secret.secretName == "oauth-pipeline-secrets")' "$side.json" >/dev/null
done
result OK

check 'Apple key rotation changes only the OAuth pod checksum' operator
openssl ecparam -name prime256v1 -genkey -noout | openssl pkcs8 -topk8 -nocrypt > rotated.p8
yq -o=json '.' uc.yaml | jq --rawfile key rotated.p8 '.secrets.oauth_apple_signin_key_p8 = ($key | rtrimstr("\n"))' > rotated.yaml
mkdir rotated
render_uni "$tmp/rotated" rotated.yaml > rotated.render
has_no_apple_key rotated.render rotated.p8
index_objects rotated.render > rotated.json
field_diffs uni.json rotated.json > rotated.changes
[[ "$(cat rotated.changes)" = "$oauth "'["spec","template","metadata","annotations","checksum/secrets"]' ]]
result DIFFERS

check 'tenant-routing lists four rules today and zero from uni-config' "$routing"
for side in today uni; do
  SCHEMATIC_OPERATOR_DIR="$tmp/$side" "$operator" tenant-routing > "$side.routes"
done
jq -es --slurpfile expected expected.routes 'sort == ($expected | sort)' today.routes >/dev/null
test ! -s uni.routes
echo 'tenant-routing today (4 rules)'
jq -c . today.routes
echo 'tenant-routing uni-config (0 rules)'
result DIFFERS

check 'four routed sign-ins lose their tenant and negative probes have no tenant' "$routing"
echo 'probe | today | uni-config'
probe() {
  local issuer=$1 key=$2 value=$3 want=$4 input a b
  input=$(jq -cn --arg i "$issuer" --arg k "$key" --arg v "$value" '{claims:{provider_iss:$i, ($k):$v}}')
  a=$(opa eval --format raw -d today.rego --stdin-input 'data.entitlements.tenants.namespace' <<< "$input")
  b=$(opa eval --format raw -d uni.rego --stdin-input 'data.entitlements.tenants.namespace' <<< "$input")
  if [[ "$a" != "$want" || -n "$b" ]]; then
    echo "UNEXPECTED  routing probe $issuer $key=$value"; return 1
  fi
  printf '%s %s=%s | %s | %s\n' "$issuer" "$key" "$value" "${a:-no tenant}" "${b:-no tenant}"
}
while read -r issuer key value tenant; do
  probe "$issuer" "$key" "$value" "$tenant"
  probe "$issuer" "$key" "other-$value" ''
  # A fixture claim presented by any other fixture issuer must not route.
  while read -r other _; do
    [[ "$other" = "$issuer" ]] || probe "$other" "$key" "$value" ''
  done < routes
done < routes
probe https://accounts.google.com email_domain gmail.com ''
result DIFFERS
check 'Entra re-auth with origin_tid still has no tenant' "$routing"
probe https://login.microsoftonline.com/common/v2.0 origin_tid ec3604c3-01c7-4537-aa2b-c39874000664 ''
result SAME

digest() { "$operator" uni-config digest - < "$1"; }
check 'repeat assembly has the same uni-config digest' operator
assemble "$uni" > second.yaml
doc_digest=$(digest uc.yaml)
[[ "$doc_digest" =~ ^sha256:[0-9a-f]{64}$ && "$(digest second.yaml)" = "$doc_digest" ]]
echo "Uni-config digest $doc_digest"
result SAME

check 'Microsoft rotation changes the private render but keeps the public digest' operator
yq -o=json '.' unversioned.yaml | jq '.secrets.oauth_provider_client_secrets.Microsoft.client_secret += "rotated"' > changed-ms.yaml
[[ "$(digest changed-ms.yaml)" = "$(digest unversioned.yaml)" ]]
mkdir changed-ms
render_uni "$tmp/changed-ms" changed-ms.yaml > changed-ms.render
[[ "$(hash < changed-ms.render)" != "$(hash < unversioned-render.yaml)" ]]
result DIFFERS

# The script deploy/diff.sh and the apply step run (#28), on this operator: crypto.yaml is outside the uni directory here.
check 'deploy/uniconfig.sh gives that digest and hands over that document'
uniconfig() {
  OPERATOR="$operator" SCHEMATIC_OPERATOR_DIR="$uni" UNI_CONFIG_CRYPTO="$today/crypto.yaml" \
    FLEET_APPLE_KEY_P8="$tmp/apple.p8" "$here/deploy/uniconfig.sh" "$@"
}
[[ "$(uniconfig digest)" = "uni-config $doc_digest" ]]
UNI_CONFIG_DIGEST=$doc_digest uniconfig document > handed.yaml
[[ "$(digest handed.yaml)" = "$doc_digest" ]]
jq -e --arg id "Deployment/$ns/gateway0" --arg prefix "$SCHEMATIC_LOCAL_IMAGES/schematic/gateway@" '
  any(.[$id].spec.template.spec.containers[]; .name == "gateway0" and (.image | startswith($prefix)))' \
  uni.json >/dev/null
result SAME

# The direct tenant-free control above loses the four rules. The actual
# seatrials path must retain the entire policy generated by the operator.
check 'seatrials staging preserves all four routes and OPA policy paths and bytes'
mkdir -p trial/deploy
cp "$here/deploy/uniconfig.sh" trial/deploy/
ln -s "$today" trial/deploy/bootstrap
OPERATOR="$operator" SCHEMATIC_OPERATOR_DIR="$today" FLEET_APPLE_KEY_P8="$tmp/apple.p8" \
  trial/deploy/uniconfig.sh render > staged.yaml
index_objects staged.yaml > staged.json
for side in today staged; do
  config_text "$side.json" | yq -o=json '.' | jq -Sec '
    .configs.opa_config.entitlements_policy.bundle |
    walk(if type == "object" then del(.permission) else . end |
         if type == "array" and all(.[]; type == "object" and has("name")) then sort_by(.name) else . end)' > "$side.bundle"
done
cmp -s today.bundle staged.bundle
result SAME

# The pipeline must preserve private inputs separately. A new Apple key changes
# the assembled document but not its public record when the version is unchanged.
check 'a different Apple key leaves the public digest unchanged' operator
openssl ecparam -name prime256v1 -genkey -noout | openssl pkcs8 -topk8 -nocrypt > other.p8
OPERATOR="$operator" SCHEMATIC_OPERATOR_DIR="$uni" UNI_CONFIG_CRYPTO="$today/crypto.yaml" \
  FLEET_APPLE_KEY_P8="$tmp/other.p8" UNI_CONFIG_DIGEST=$doc_digest "$here/deploy/uniconfig.sh" document > other.yaml
if cmp -s handed.yaml other.yaml; then exit 1; fi
[[ "$(digest other.yaml)" = "$doc_digest" ]]
result SAME

check 'secret-free record validates and matches the document digest' operator
"$operator" uni-config record - < uc.yaml > record.yaml
"$operator" validate --record - < record.yaml >/dev/null
[[ "$(digest record.yaml)" = "$doc_digest" ]]
if grep -Eq 'PRIVATE KEY|synthetic-' record.yaml; then exit 1; fi
has_no_apple_key record.yaml
yq -e '(.secrets // {}) | length == 0' record.yaml >/dev/null
result OK

check 'every workload image is pinned by SHA-256'
jq -r 'to_entries[] | .key as $id | .value |
  (.spec.template.spec // .spec.jobTemplate.spec.template.spec // (select(.kind == "Pod") | .spec)) |
  ("containers", "initContainers") as $list | (.[$list] // [] | to_entries[]) |
  if (.value.image | strings | test("\\A[^@[:space:]]+@sha256:[0-9a-f]{64}\\z")) // false
  then "pinned" else "UNEXPECTED  \($id) \($list)[\(.key)].image" end' uni.json > image-checks
test -s image-checks
if grep -F 'UNEXPECTED  ' image-checks; then exit 1; fi
result OK

# Check the same scoped runtime names as the live fleet check.
check "both renders carry only permitted runtime env names and no envFrom" 'operator (operator#17)'
env_allow=$(sed -n "s/^env_allow='\(.*\)'$/\1/p" "$here/deploy/checks.sh")
test -n "$env_allow"
for side in today uni; do
  jq -L "$here/deploy" -r --arg allow "$env_allow" 'include "runtime-env"; ($allow | split(" ")) as $ok | to_entries[] | .key as $id | .value |
    (.spec.template.spec // .spec.jobTemplate.spec.template.spec // (select(.kind == "Pod") | .spec)) |
    ((.containers // []) | map(.name)) as $apps |
    ((.initContainers // []) + (.containers // []))[] | .name as $c |
    ((.env // [])[] | select((($c | IN($apps[])) and runtime_memory_env($c)) | not) | select(.valueFrom != null or (.name | IN($ok[]) | not)) | .name | "\(.) \($id) \($c)"),
    (select((.envFrom // []) | length > 0) | "envFrom \($id) \($c)")' "$side.json" | LC_ALL=C sort > "$side.env"
  if [[ -s "$side.env" ]]; then
    echo "UNEXPECTED  $side contains unapproved environment inputs"
    sed 's/^/UNEXPECTED  /' "$side.env"
    exit 1
  fi
done
result OK

check 'recreated fleet has the same render digest'
mkdir recreated
render_uni "$tmp/recreated" uc.yaml > recreated.yaml
render_digest=sha256:$(hash < uni.yaml)
[[ "sha256:$(hash < recreated.yaml)" = "$render_digest" ]]
echo "Render digest $render_digest"
result SAME
check 'restart in the expanded directory has the same render digest'
test -f fresh/operator.yaml
render_uni "$tmp/fresh" uc.yaml > restart.yaml
[[ "sha256:$(hash < restart.yaml)" = "$render_digest" ]]
result SAME

check 'gateway image edit changes both digests and only gateway objects'
gateway_digest=sha256:$(printf %s gateway-edited | hash)
gateway_digest=$gateway_digest yq -i '.image_digests.gateway = strenv(gateway_digest)' "$uni/images.yaml"
assemble "$uni" > edited.yaml
edited_digest=$(digest edited.yaml)
[[ "$edited_digest" =~ ^sha256:[0-9a-f]{64}$ && "$edited_digest" != "$doc_digest" ]]
mkdir edited
render_uni "$tmp/edited" edited.yaml > edited.render
edited_render=sha256:$(hash < edited.render)
[[ "$edited_render" != "$render_digest" ]]
echo "Edited uni-config digest $edited_digest"
echo "Edited render digest $edited_render (apply would refuse the recorded render digest)"
index_objects edited.render > edited.json
changed_names uni.json edited.json > gateway.changes
echo 'Differing objects after the gateway image edit'
cat gateway.changes
[[ "$(cat gateway.changes)" = "Deployment/$ns/gateway0" ]]
jq -e --arg id "Deployment/$ns/gateway0" --arg digest "$gateway_digest" '
  any(.[$id].spec.template.spec.containers[]; .name == "gateway0" and (.image | endswith("@"+$digest)))' \
  edited.json >/dev/null
result DIFFERS

check 'operator chart accepts UniConfig and rejects removed values'
if [ -z "$src" ]; then
  echo 'chart: skipped (OPERATOR_SRC unset)'
else
  [[ "$(git -C "$src" rev-parse HEAD)" = "$(yq -er '.operator_commit' "$here/images/pins.yaml")" ]]
  deployment=$(yq -er '.deployment' "$today/operator.yaml")
  chart_image="$SCHEMATIC_LOCAL_IMAGES/schematic/operator@sha256:$(printf %s operator | hash)"
  chart() {
    helm template schematic-operator "$src/helm" --namespace "$ns" --is-upgrade="$upgrade" \
      --set-string operator.deployment="$deployment" --set-string operator.image="$chart_image" \
      --set-string operator.imagePullSecret= "$@"
  }
  for upgrade in false true; do
    # Check the exact directory mount and Secret projection required by apply, not just the argument.
    chart | "$here/deploy/apply.sh" uni-config-post-render "$ns" "$chart_image" "$tmp/chart.refusal" >/dev/null
    for key in config.crypto operator.localImages; do
      if chart --set-string "$key=fixture" >/dev/null 2> chart.error; then exit 1; fi
      grep -Fq 'uni-config Secret' chart.error
    done
  done
  result OK
fi
