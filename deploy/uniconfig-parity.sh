#!/usr/bin/env bash
# Copyright (c) 2026 Jody Scott
# SPDX-License-Identifier: Apache-2.0
#
# Compare the two fleet renders offline at the operator pin (operator#17).
# Keys are ephemeral. Service image digests are fixtures derived from fleet.lock.
# Exit 0 includes the known refusals and missing routes. Any other delta fails.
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
signin='operator + fleet (signin-secrets.sh)'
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
cp -R "$today/operator.yaml" "$today/services" "$uni/"
export SCHEMATIC_LOCAL_IMAGES=example.invalid/seatrials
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

assemble() {
  FLEET_CRYPTO_YAML="$(cat "$today/crypto.yaml")" FLEET_APPLE_KEY_P8="$(cat apple.p8)" \
    SCHEMATIC_OPERATOR_DIR="$1" "$operator" uni-config assemble --crypto-from-env FLEET_CRYPTO_YAML \
    --secret-from-env oauth_apple_signin_key_p8=FLEET_APPLE_KEY_P8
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
oauth_apple_signin_key_p8: projects/tacplus-dev/secrets/apple-signin-seatrials/versions/1
YAML
assemble "$uni" > uc.yaml
refusal 'unknown field(s): services.kernel.trace_roles' "$operator" validate - < uc.yaml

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

check 'today drops trace_roles from kernel-0-config' "$trace"
yq -e 'has("trace_roles")' "$today/services/kernel.yaml" >/dev/null
"$operator" apply --dry-run > committed.yaml
index_objects committed.yaml > committed.json
config_text committed.json | yq -o=json '.' | jq -e 'all(.. | objects; has("trace_roles") | not)' >/dev/null
result OK
echo 'For the comparison only, removing .trace_roles from services/kernel.yaml in both fixture directories.'
cp "$today/services/kernel.yaml" kernel.committed
for dir in "$today" "$uni"; do yq -i 'del(.trace_roles)' "$dir/services/kernel.yaml"; done
# The regression test changes one supported setting in the uni fixture only.
if [ "${PARITY_EXTRA_SERVICE_EDIT:-0}" = 1 ]; then
  yq -i '.health_poll_interval_seconds = 47' "$uni/services/gateway.yaml"
fi

check 'validate without secret_versions.crypto' "$versions"
mv "$uni/secret-versions.yaml" versions.yaml
assemble "$uni" > unversioned.yaml
refusal 'secret_versions.crypto is required' "$operator" validate - < unversioned.yaml
mv versions.yaml "$uni/secret-versions.yaml"

check 'assembled document validates' operator
assemble "$uni" > uc.yaml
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
  jq -Rse --rawfile pem apple.p8 '
    . as $text | ($pem | rtrimstr("\n")) as $key |
    all(($key | split("\n")[1]), ($key | @base64), ($pem | @base64);
        . as $needle | $text | contains($needle) | not)' "$1" >/dev/null
}
yq -o=json '.secrets.oauth_apple_signin_key_p8' uc.yaml |
  jq -e --rawfile pem apple.p8 '. == ($pem | rtrimstr("\n"))' >/dev/null
for side in today uni; do
  has_no_apple_key "$side.yaml"
  jq -e --arg ns "$ns" 'any(.["Deployment/"+$ns+"/oauth0"].spec.template.spec.volumes[];
    .secret.secretName == "oauth-pipeline-secrets")' "$side.json" >/dev/null
done
result OK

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
done < routes
probe https://accounts.google.com email_domain gmail.com ''
probe https://idp.test.tacplus.dev:8443/realms/microsoft email_domain alpha.test ''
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

check 'secret-free record validates and matches the document digest' operator
"$operator" uni-config record - < uc.yaml > record.yaml
"$operator" validate --record - < record.yaml >/dev/null
[[ "$(digest record.yaml)" = "$doc_digest" ]]
if grep -Fq 'PRIVATE KEY' record.yaml; then exit 1; fi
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

check 'both operator chart renders pass the post-renderer'
if [ -z "$src" ]; then
  echo 'chart: skipped (OPERATOR_SRC unset)'
else
  [[ "$(git -C "$src" rev-parse HEAD)" = "$(yq -er '.operator_commit' "$here/images/pins.yaml")" ]]
  cp kernel.committed "$today/services/kernel.yaml"
  find "$today" -mindepth 1 -maxdepth 1 ! -name operator.yaml ! -name crypto.yaml ! -name images.yaml ! -name configs \
    -printf '%f\n' | LC_ALL=C sort > bundle.list
  tar --format=ustar --sort=name --mtime=@0 --owner=0 --group=0 --numeric-owner -C "$today" -cf - -T bundle.list |
    gzip -n | base64 -w0 > bundle.b64
  deployment=$(yq -er '.deployment' "$today/operator.yaml")
  chart() {
    helm template schematic-operator "$src/helm" --namespace "$ns" --post-renderer "$here/deploy/operator-post-render.sh" \
      --set-string operator.deployment="$deployment" --set-string operator.image="$SCHEMATIC_LOCAL_IMAGES/schematic/operator@sha256:$(printf %s operator | hash)" \
      --set-string operator.imagePullSecret= --set-string operator.localImages="$SCHEMATIC_LOCAL_IMAGES" "$@"
  }
  chart --set-file config.settings="$today/operator.yaml" --set-file config.crypto="$today/crypto.yaml" \
    --set-file config.images="$today/images.yaml" --set-file config.bundle=bundle.b64 > chart.today
  chart > chart.uni
  for side in today uni; do
    index_objects "chart.$side" | jq -r '.[] | .kind + "/" + .metadata.name' | LC_ALL=C sort > "chart.$side.names"
  done
  echo 'Chart objects only with config.*'
  LC_ALL=C comm -23 chart.today.names chart.uni.names | tee chart.only.today
  echo 'Chart objects only without config.*'
  LC_ALL=C comm -13 chart.today.names chart.uni.names | tee chart.only.uni
  [[ "$(cat chart.only.today)" = 'Secret/schematic-operator-bundle' && ! -s chart.only.uni ]]
  echo '(none)'
  result OK
fi
