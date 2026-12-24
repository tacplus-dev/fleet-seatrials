#!/usr/bin/env bash
# Copyright (c) 2026 Jody Scott
# SPDX-License-Identifier: Apache-2.0
# Requires Linux with tmpfs at /dev/shm and GNU stat for UniConfig expansion.
#
# Tests the uni-config's path through deploy/diff.sh and deploy/uniconfig.sh
# against a stub operator and kubectl and synthetic inputs (#28): diff.sh, asked
# for the uni-config's digest, assembles and validates it before it renders, the
# same inputs give the same digest, the apply step gets the same public settings
# plus current secrets and nothing if the public settings change, an invalid input stops
# diff before any render, and no secret reaches the output, an argument or the
# recorded digest. The stub checks that assembly receives the selected path,
# or its staging directory with the pipeline's registry, as a single --dir
# argument. The registry is the document's local_images: another registry is
# another digest and no document, the same one passes, and with none
# operator.yaml's own stands (those cases run uniconfig.sh itself, not through
# diff.sh). The staging directory holds operator.yaml, the generated policy and links to
# the assembly inputs only: no unrelated file, generated config, crypto file or
# Apple key of the config directory is copied or staged. Missing,
# unreadable or empty required file contents stop both modes before the operator
# runs. No document is written to a file here. Needs bash, yq and sha256sum.
#
#   deploy/uniconfig_test.sh
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

failures=0
fail() { echo "FAIL $1"; failures=$((failures + 1)); }
ok() { echo "ok   $1"; }
check() { if [ "$2" = "$3" ]; then ok "$1"; else fail "$1: got [$2], want [$3]"; fi; }

# The tree diff.sh runs in, as deploy/diff_test.sh makes it.
tree="$work/fleet tree"
conf=$tree/deploy/bootstrap
mkdir -p "$work/bin" "$conf" "$tree/images"
cp "$here/diff.sh" "$here/diff-names.sh" "$here/namespaces.sh" "$here/uniconfig.sh" "$tree/deploy/"
cat > "$tree/images/build.sh" <<'EOF'
#!/usr/bin/env bash
[ "$*" = digests ] || { echo "unexpected images/build.sh $*" >&2; exit 3; }
printf 'image_digests:\n  gateway: sha256:%064d\n  pigeonhost: sha256:%064d\n' 7 8
EOF
cat > "$work/bin/kubectl" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  "config current-context") echo gke_tacplus-dev_us-central1-a_dev ;;
  "diff -f "*)
    if [ -n "${STUB_DIFF_ERROR:-}" ]; then
      echo "SEKRIT diagnostic" >&2
      exit 2
    fi
    exit 0 ;;
  *) echo "unexpected kubectl $*" >&2; exit 3 ;;
esac
EOF
# The stub: assemble is the settings and the images with the three private inputs it is given in the environment, validate
# refuses a document with `valid: false`, quoting it as a parser would, and the digest covers only the public record.
# Assembly deliberately accepts empty secrets so callers must reject them before invoking the stub.
cat > "$work/bin/schematic-operator" <<'EOF'
#!/usr/bin/env bash
echo "operator $*" >> "$STUB_LOG"
dir=
if [ "$1" = --dir ]; then
  case "$2" in
    "$STUB_CONFIG_DIR") ;;
    /dev/shm/uniconfig.*) [ ! -e "$2/crypto.yaml" ] || { echo "the copy holds the crypto file" >&2; exit 3; }
      # What is staged, for the test to read (STUB_STAGED): each entry as a link and its target, a file, or other.
      [ -z "${STUB_STAGED:-}" ] || for entry in "$2"/* "$2"/.[!.]*; do
        if [ -L "$entry" ]; then echo "link ${entry##*/} -> $(readlink "$entry")"
        elif [ -f "$entry" ]; then echo "file ${entry##*/}"
        elif [ -e "$entry" ]; then echo "other ${entry##*/}"
        fi
      done | LC_ALL=C sort > "$STUB_STAGED" ;;
    *) echo "unexpected assembly directory: $2" >&2; exit 3 ;;
  esac
  dir=$2
  shift 2
fi
case "$*" in
  init-opa)
    [ -s "$dir/tenants/alpha/oauth.yaml" ] && [ -s "$dir/tenants/beta/oauth.yaml" ] || exit 3
    [ ! -e "$dir/services/opa" ] || exit 3
    mkdir -p "$dir/services/opa/tenants"
    echo 'synthetic' >"$dir/services/opa/tenants/namespace.rego" ;;
  "uni-config assemble --crypto-from-env "*" --secret-from-env oauth_apple_signin_key_p8="*)
    [ "$#" -eq 8 ] && [ -n "$dir" ] && [ "$7" = --secret-from-env ] &&
      [ "$8" = oauth_provider_client_secrets=UNI_OAUTH_PROVIDER_CLIENT_SECRETS_JSON ] &&
      [ "$UNI_OAUTH_PROVIDER_CLIENT_SECRETS_JSON" = '{"Google":"SEKRIT-GOOGLE"}' ] ||
      { echo "assemble requires --dir and all secret inputs" >&2; exit 3; }
    crypto=$4 apple=${6#*=}
    echo "settings:"; sed 's/^/  /' "$dir/operator.yaml"
    echo "images:"; sed 's/^/  /' "$dir/images.yaml"
    if [ -f "$dir/services/coop.yaml" ]; then
      yq '.kinds[].image' "$dir/services/coop.yaml" | sed 's/^/kind image: /'
    fi
    echo "secrets:"; echo "  crypto: ${!crypto}"; echo "  oauth_apple_signin_key_p8: ${!apple}"
    echo "  oauth_provider_client_secrets: $UNI_OAUTH_PROVIDER_CLIENT_SECRETS_JSON" ;;
  "validate -")
    doc=$(cat)
    if grep -q '^  valid: false$' <<<"$doc"; then echo "invalid uni-config: $doc" >&2; exit 1; fi ;;
  "uni-config digest -") echo "sha256:$(sed '/^secrets:/,$d' | sha256sum | cut -d' ' -f1)" ;;
  "--uni-config - apply --dry-run")
    doc=$(cat)
    echo "render input sha256:$(printf '%s\n' "$doc" | sha256sum | cut -d' ' -f1)" >> "$STUB_LOG"
    if [ -n "${STUB_RENDER_FAIL:-}" ]; then
      echo "expansion $(mktemp "$TMPDIR/expansion.XXXXXXXX")" >> "$STUB_LOG"
    fi
    [ -z "${STUB_RENDER_FAIL:-}" ] || { echo "$doc" >&2; exit 1; }
    printf 'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: kernel-config\n  namespace: tac-seatrials\n'
    printf 'data:\n  registry: %s\n' "$(sed -n 's/^  local_images: //p' <<< "$doc")" ;;
  "apply --dry-run") printf 'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: kernel-config\n  namespace: tac-seatrials\n' ;;
  *) echo "unexpected operator $*" >&2; exit 3 ;;
esac
EOF
chmod +x "$work/bin/"* "$tree/images/build.sh"
mkdir -p "$conf/services"
cat > "$conf/services/coop.yaml" <<'EOF'
kinds:
  - name: other
    image: other:local
  - name: echo.ping
    image: schematic/pigeonhost:local
EOF
cp "$here/bootstrap/operator.yaml" "$conf/"
cp "$here/bootstrap/services/oauth.yaml" "$conf/services/"
cp -R "$here/bootstrap/tenants" "$conf/"
echo 'pki: SEKRIT-CRYPTO' > "$conf/crypto.yaml"
echo 'SEKRIT-APPLE' > "$work/apple.p8"

# stubbed [ENV=VALUE...] COMMAND...: COMMAND with the stubs and the synthetic inputs, and no digest of the caller's.
# The registry is the pipeline's, as its jobs export it (REGISTRY, and SCHEMATIC_LOCAL_IMAGES from it). Temporary
# staging is under /dev/shm. The test tree and TMPDIR have paths with spaces.
registry=registry.invalid/seatrials
copies="$work/tmp dir"
mkdir "$copies"
stubbed() {
  env -u UNI_CONFIG_DIGEST -u UNI_CONFIG_DIGEST_OUT -u UNI_CONFIG_CRYPTO -u RENDER_DIGEST -u RENDER_DIGEST_OUT \
    PATH="$work/bin:$PATH" OPERATOR="$work/bin/schematic-operator" FLEET_APPLE_KEY_P8="$work/apple.p8" \
    UNI_OAUTH_PROVIDER_CLIENT_SECRETS_JSON='{"Google":"SEKRIT-GOOGLE"}' STUB_LOG="$work/log" STUB_CONFIG_DIR="$conf" TMPDIR="$copies" \
    REGISTRY="$registry" SCHEMATIC_LOCAL_IMAGES="$registry" "$@"
}
# diffsh [ENV=VALUE...]: the tree's deploy/diff.sh; its output, stderr too, in $out, and $status.
diffsh() {
  out=$(stubbed "$@" "$tree/deploy/diff.sh" 2>&1)
  status=$?
}
# document [ENV=VALUE...]: what the apply step is handed; stdout in $out, stderr in $work/err, and $status.
document() {
  out=$(stubbed SCHEMATIC_OPERATOR_DIR="$conf" "$@" "$tree/deploy/uniconfig.sh" document 2> "$work/err")
  status=$?
}
recorded() { sed -n 's/^UNI_CONFIG_DIGEST=//p' "$1" 2>/dev/null; }
ran() { grep -E '^operator (validate -|uni-config digest -|(--uni-config - )?apply --dry-run)$' "$work/log" | paste -sd' ' -; }
# The fake apply step: it keeps only the digest of the document it is handed, and how many secrets it holds.
fake_apply() {
  local doc
  doc=$(cat)
  [ -n "$doc" ] || { echo none > "$work/applied"; return; }
  echo "$(printf '%s\n' "$doc" | STUB_LOG=/dev/null "$work/bin/schematic-operator" uni-config digest -) $(grep -c SEKRIT <<<"$doc")" \
    > "$work/applied"
}

: > "$work/log"
diffsh
[ "$status" -eq 0 ] && [ "$(ran)" = "operator apply --dry-run" ] && [[ "$out" != *uni-config* ]] &&
  ok "diff.sh without UNI_CONFIG_DIGEST_OUT leaves the uni-config alone: today's diff" ||
  fail "diff.sh without UNI_CONFIG_DIGEST_OUT: status $status, ran [$(ran)], out=[$out]"

# The fleet's private assembly supplies the installation ID before both jobs.
boundary=$(printf 'é%.0s' {1..64}) # 128 UTF-8 bytes
for yaml in '{}' 'cluster_id: ""' 'cluster_id: "  "' 'cluster_id: " SEKRIT"' 'cluster_id: 123' \
            'cluster_id: "trailing "' 'cluster_id: "\x1cfixture"' "cluster_id: ${boundary}x"; do
  echo "$yaml" > "$conf/services/kernel.yaml"
  : > "$work/log"
  diffsh UNI_CONFIG_DIGEST_OUT="$work/refused.env"
  [ "$status" -ne 0 ] && [[ "$out" == *cluster_id* && "$out" != *SEKRIT* ]] &&
    [ ! -e "$work/refused.env" ] && [ -z "$(ran)" ] &&
    ok "diff refuses a missing or invalid cluster_id before rendering" ||
    fail "diff did not refuse an invalid cluster_id cleanly"
done
echo "cluster_id: $boundary" > "$conf/services/kernel.yaml"

: > "$work/log"
diffsh UNI_CONFIG_DIGEST_OUT="$work/uni.env" RENDER_DIGEST_OUT="$work/render.env"
first=$(recorded "$work/uni.env")
check "diff.sh passes on a valid uni-config" "$status" 0
[[ "$first" =~ ^sha256:[0-9a-f]{64}$ && "$out" == *"uni-config $first"* ]] &&
  ok "it prints the uni-config's digest and records it for the apply job" || fail "digest: recorded [$first], out=[$out]"
check "the document is validated before its digest is taken, and both before the render" \
  "$(ran)" "operator validate - operator uni-config digest - operator --uni-config - apply --dry-run"
grep -q '^RENDER_DIGEST=sha256:' "$work/render.env" 2>/dev/null && ok "the render's digest is still recorded beside it" ||
  fail "no render digest: [$(cat "$work/render.env" 2>/dev/null)]"
[[ "$out$(cat "$work/log" "$work/uni.env")" != *SEKRIT* ]] && ok "no secret is printed, passed as an argument or recorded" ||
  fail "a secret is in the output, the operator's arguments or the dotenv: out=[$out]"

cp "$work/log" "$work/first-log"
document UNI_CONFIG_DIGEST="$first"
document_hash=sha256:$(printf '%s\n' "$out" | sha256sum | cut -d' ' -f1)
check "diff renders the one document it validated" \
  "$(grep '^render input ' "$work/first-log") $(grep -c 'uni-config assemble' "$work/first-log")" "render input $document_hash 1"
: > "$work/log"
diffsh UNI_CONFIG_DIGEST="$first" RENDER_DIGEST="$(cut -d= -f2 "$work/render.env")"
check "the apply job's repeat diff renders the same document from the recorded digest" \
  "$status $(grep '^render input ' "$work/log")" "0 render input $document_hash"
diffsh UNI_CONFIG_DIGEST=
[ "$status" -ne 0 ] && [[ "$out" == *"set but empty"* ]] &&
  ok "diff refuses a lost digest" || fail "empty digest selected directory mode"
diffsh UNI_CONFIG_DIGEST_OUT=
[ "$status" -ne 0 ] && [[ "$out" == *"set but empty"* ]] &&
  ok "diff refuses a lost digest output path" || fail "empty digest output path selected directory mode"
diffsh UNI_CONFIG_DIGEST="$first" REGISTRY=other.invalid/seatrials
[ "$status" -ne 0 ] && [[ "$out" == *"this uni-config"* ]] &&
  ok "repeat diff refuses another registry" || fail "repeat diff missed a changed document"
diffsh UNI_CONFIG_DIGEST="$first" STUB_DIFF_ERROR=1
[ "$status" -ne 0 ] && [[ "$out" != *SEKRIT* ]] &&
  ok "repeat diff withholds kubectl diagnostics" || fail "kubectl error handling"
diffsh REGISTRY=other.invalid/seatrials UNI_CONFIG_DIGEST_OUT="$work/new-reg.env" RENDER_DIGEST_OUT="$work/new-render.env"
[ "$status" -eq 0 ] && [ -s "$work/new-render.env" ] && ! cmp -s "$work/render.env" "$work/new-render.env" &&
  ok "the registry in the document changes the render" || fail "another registry gave the same render"
diffsh STUB_RENDER_FAIL=1 UNI_CONFIG_DIGEST_OUT="$work/fail.env" RENDER_DIGEST_OUT="$work/fail-render.env"
[ "$status" -ne 0 ] && [ ! -e "$work/fail-render.env" ] && [ ! -e "$work/fail.env" ] && [[ "$out" != *SEKRIT* ]] &&
  ok "failed render withholds output and records no digests" || fail "failed render or diagnostic handling"
expansion=$(sed -n 's/^expansion //p' "$work/log")
[[ "$expansion" = /dev/shm/*/expansion.* && ! -e "$expansion" ]] &&
  ok "failed render cleans up private expansion" || fail "failed render left expansion behind or used shared storage"

diffsh UNI_CONFIG_DIGEST_OUT="$work/again.env"
check "the same inputs assemble to the same digest" "$(recorded "$work/again.env")" "$first"

document UNI_CONFIG_DIGEST="$first"
check "document passes with the digest diff recorded" "$status" 0
check "only echo.ping uses the fleet's pigeonhost pin" "$(sed -n 's/^kind image: //p' <<<"$out")" \
  "$(printf 'other:local\n%s/schematic/pigeonhost@sha256:%064d' "$registry" 8)"
check "local Coop source keeps its tag" "$(yq '.kinds[1].image' "$conf/services/coop.yaml")" schematic/pigeonhost:local
printf '%s\n' "$out" | fake_apply
check "the apply step gets the recorded public settings and all current secrets" "$(cat "$work/applied")" "$first 3"


# The registry (operator#17's local_images): the pipeline's is in the validated document, so in its digest.
[ "$(grep -c '^  local_images: ' <<<"$out")" -eq 1 ] && grep -qx "  local_images: $registry" <<<"$out" &&
  ok "the document's settings name the pipeline's registry as local_images" || fail "no local_images: $registry in the document"
grep -q local_images "$conf/operator.yaml" && fail "the config directory's operator.yaml was changed" ||
  ok "the config directory's operator.yaml is left as it was"
staging_removed() {
  local staged
  staged=$(awk '$1 == "operator" && $2 == "--dir" && $4 == "uni-config" && $5 == "assemble" {print $3}' "$work/log" | tail -1)
  [[ "$staged" == /dev/shm/uniconfig.* && ! -e "$staged" ]] &&
    ok "the operator staged $1 in tmpfs and removed the directory" || fail "missing or stale staging directory for $1"
}
staging_removed seatrials

# These cases run deploy/uniconfig.sh itself, not through diff.sh: the registry is its own input.
# digestof [ENV=VALUE...]: the digest deploy/uniconfig.sh digest prints for the synthetic inputs.
digestof() {
  stubbed SCHEMATIC_OPERATOR_DIR="$conf" "$@" "$tree/deploy/uniconfig.sh" digest 2>/dev/null | sed -n 's/^uni-config //p'
}
pinned=$(digestof)
other=$(digestof SCHEMATIC_LOCAL_IMAGES=other.invalid/seatrials)
[[ "$pinned" =~ ^sha256:[0-9a-f]{64}$ && "$other" =~ ^sha256:[0-9a-f]{64}$ ]] && [ "$other" != "$pinned" ] &&
  ok "another registry is another digest" || fail "another registry's digest: [$other], the pinned one [$pinned]"
check "the same registry is the same digest" "$(digestof)" "$pinned"
document UNI_CONFIG_DIGEST="$pinned" SCHEMATIC_LOCAL_IMAGES=other.invalid/seatrials
printf '%s' "$out" | fake_apply
[ "$status" -ne 0 ] && [ -z "$out" ] && [ "$(cat "$work/applied")" = none ] && [[ "$(cat "$work/err")" == *"$pinned"* ]] &&
  ok "another registry is refused against the pinned digest, and the apply step is handed nothing" ||
  fail "another registry: status $status, applied [$(cat "$work/applied")], err=[$(cat "$work/err")]"
document UNI_CONFIG_DIGEST="$pinned"
printf '%s\n' "$out" | fake_apply
[ "$status" -eq 0 ] && [ "$(cat "$work/applied")" = "$pinned 3" ] &&
  ok "the same registry passes with the pinned digest, and the apply step is handed that document" ||
  fail "the same registry: status $status, applied [$(cat "$work/applied")], want [$pinned 2]"
check "diff.sh recorded that digest for the pipeline's registry" "$first" "$pinned"

mv "$conf/images.yaml" "$work/pins"
for image in null malformed; do
  echo "image_digests: {pigeonhost: $image}" > "$conf/images.yaml"
  check "no protected digest with pigeonhost set to $image" "$(digestof)" ""
done
echo 'image_digests: {}' > "$conf/images.yaml"
local_digest=$(digestof SCHEMATIC_LOCAL_IMAGES=)
document SCHEMATIC_LOCAL_IMAGES= UNI_CONFIG_DIGEST="$local_digest"
check "without fleet pins local mode keeps the tag" "$(sed -n 's/^kind image: //p' <<<"$out")" \
  $'other:local\nschematic/pigeonhost:local'
mv "$work/pins" "$conf/images.yaml"

# No registry from the pipeline: operator.yaml's own local_images stands, and the config directory itself is assembled.
kept="$work/kept config"
cp -R "$conf" "$kept"
echo 'local_images: committed.invalid/seatrials' >> "$kept/operator.yaml"
: > "$work/log"
keptdigest=$(stubbed SCHEMATIC_OPERATOR_DIR="$kept" STUB_CONFIG_DIR="$kept" SCHEMATIC_LOCAL_IMAGES= \
  "$tree/deploy/uniconfig.sh" digest 2>/dev/null | sed -n 's/^uni-config //p')
document SCHEMATIC_OPERATOR_DIR="$kept" STUB_CONFIG_DIR="$kept" SCHEMATIC_LOCAL_IMAGES= UNI_CONFIG_DIGEST="$keptdigest"
[ "$status" -eq 0 ] && [ "$(grep '^  local_images: ' <<<"$out")" = "  local_images: committed.invalid/seatrials" ] &&
  ! grep -qv "^operator --dir $kept " <(grep '^operator --dir ' "$work/log") &&
  ok "with no registry from the pipeline, operator.yaml's local_images stands" ||
  fail "no registry: status $status, digest [$keptdigest], local_images [$(grep '^  local_images: ' <<<"$out")]"
unsetdigest=$(stubbed SCHEMATIC_OPERATOR_DIR="$kept" STUB_CONFIG_DIR="$kept" env -u SCHEMATIC_LOCAL_IMAGES \
  "$tree/deploy/uniconfig.sh" digest 2>/dev/null | sed -n 's/^uni-config //p')
[[ "$keptdigest" =~ ^sha256:[0-9a-f]{64}$ ]] && [ "$unsetdigest" = "$keptdigest" ] &&
  ok "an unset registry, as an empty one, leaves operator.yaml's local_images: the same digest" ||
  fail "unset registry: digest [$unsetdigest], want [$keptdigest]"
document SCHEMATIC_OPERATOR_DIR="$kept" STUB_CONFIG_DIR="$kept" UNI_CONFIG_DIGEST="$keptdigest"
[ "$status" -ne 0 ] && [ -z "$out" ] && ok "the pipeline's registry over operator.yaml's own is another document, refused" ||
  fail "registry over operator.yaml's: status $status"

# What is staged for the pipeline's registry: the generated operator.yaml and a link to each assembly input, never
# a copy. The config directory here also holds what must not be staged: an unrelated subdirectory, a stray file,
# generated configs, and the crypto file and the Apple key under names of their own (UNI_CONFIG_CRYPTO,
# FLEET_APPLE_KEY_P8).
full="$work/full config"
mkdir -p "$full/services" "$full/tenants/alpha" "$full/extra" "$full/custom" "$full/configs"
full=$(cd "$full" && pwd) # as uniconfig.sh resolves it for the links' targets
cp "$conf/operator.yaml" "$conf/images.yaml" "$full/"
cp "$conf/services/kernel.yaml" "$full/services/"
echo 'health_poll_interval_seconds: 30' > "$full/services/gateway.yaml"
echo 'issuer: synthetic' > "$full/tenants/alpha/oauth.yaml"
echo 'crypto: synthetic/versions/1' > "$full/secret-versions.yaml"
echo 'oauth: [oauth_apple_signin_key_p8]' > "$full/service-secrets.yaml"
echo '# synthetic roots' > "$full/public-roots.pem"
echo 'pki: SEKRIT-CRYPTO' > "$full/crypto.yaml"
echo 'synthetic marker' > "$full/extra/fake-input"
echo 'synthetic marker' > "$full/stray.txt"
echo 'synthetic marker' > "$full/.hidden"
echo 'kernel: SEKRIT-GENERATED' > "$full/configs/kernel.yaml"
echo 'pki: SEKRIT-CRYPTO-CUSTOM' > "$full/custom/crypto.yaml"
echo 'SEKRIT-APPLE-CUSTOM' > "$full/custom/apple.p8"
before=$(cd "$full" && find . | LC_ALL=C sort; cat "$full/operator.yaml")
fulldigest=$(digestof SCHEMATIC_OPERATOR_DIR="$full" UNI_CONFIG_CRYPTO="$full/custom/crypto.yaml" \
  FLEET_APPLE_KEY_P8="$full/custom/apple.p8")
rm -f "$work/staged"
document SCHEMATIC_OPERATOR_DIR="$full" UNI_CONFIG_CRYPTO="$full/custom/crypto.yaml" \
  FLEET_APPLE_KEY_P8="$full/custom/apple.p8" STUB_STAGED="$work/staged" UNI_CONFIG_DIGEST="$fulldigest"
[ "$status" -eq 0 ] && grep -qx "  local_images: $registry" <<<"$out" &&
  grep -qx '  crypto: pki: SEKRIT-CRYPTO-CUSTOM' <<<"$out" && grep -qx '  oauth_apple_signin_key_p8: SEKRIT-APPLE-CUSTOM' <<<"$out" &&
  ok "a config directory holding other files still assembles, with the registry and the custom crypto file and Apple key" ||
  fail "full config directory: status $status, digest [$fulldigest]"
check "only operator.yaml is a file in the staging directory: every input is a link to the original, and nothing else is staged" \
  "$(cat "$work/staged" 2>/dev/null)" "file operator.yaml
link images.yaml -> $full/images.yaml
link public-roots.pem -> $full/public-roots.pem
link secret-versions.yaml -> $full/secret-versions.yaml
link service-secrets.yaml -> $full/service-secrets.yaml
link services -> $full/services
link tenants -> $full/tenants"
cut -d' ' -f2 "$work/staged" 2>/dev/null | grep -Eq 'extra|fake-input|stray|hidden|custom|apple|crypto|configs' &&
  fail "an unrelated file, the generated configs, or a crypto or Apple input is staged: [$(cat "$work/staged")]" ||
  ok "no unrelated file, generated config, or crypto or Apple input is staged"
check "the config directory is left as it was" "$(cd "$full" && find . | LC_ALL=C sort; cat "$full/operator.yaml")" "$before"
staging_removed "alternate inputs"
# An input the config directory lacks is not staged: no dangling link.
rm -f "$work/staged"
document STUB_STAGED="$work/staged" UNI_CONFIG_DIGEST="$pinned"
check "an input the config directory lacks is not staged" "$(cat "$work/staged" 2>/dev/null)" \
  "file operator.yaml
link images.yaml -> $(cd "$conf" && pwd)/images.yaml
other services"

# Seatrials still owns four existing trial routes. Never drop them silently.
grep -q '^operator --dir .* init-opa$' "$work/log" && [ ! -e "$conf/services/opa" ] &&
  ok "the policy is generated in staging only" || fail "policy generation or staging"
refuse_policy() {
  document UNI_CONFIG_DIGEST="$pinned"
  [ "$status" -ne 0 ] && [ -z "$out" ] && ! grep -q SEKRIT "$work/err" &&
    ok "no document with $1" || fail "accepted $1 or leaked private data"
}
mv "$conf/tenants" "$work/saved"
refuse_policy "no tenant tree"
mv "$work/saved" "$conf/tenants"
for file in operator.yaml services/oauth.yaml tenants/alpha/oauth.yaml tenants/beta/oauth.yaml; do
  mv "$conf/$file" "$work/saved"
  refuse_policy "missing $file"
  mv "$work/saved" "$conf/$file"
done
cp "$conf/tenants/beta/oauth.yaml" "$work/saved"
yq -i 'del(.claim_matchers[0])' "$conf/tenants/beta/oauth.yaml"
refuse_policy "a missing matcher"
yq '.claim_matchers[1] = .claim_matchers[0]' "$work/saved" > "$conf/tenants/beta/oauth.yaml"
refuse_policy "a duplicate matcher"
echo 'claim_matchers: []' > "$conf/tenants/beta/oauth.yaml"
refuse_policy "empty matchers"
mv "$work/saved" "$conf/tenants/beta/oauth.yaml"
mkdir "$conf/services/opa"
echo SEKRIT > "$conf/services/opa/unmanaged.rego"
refuse_policy "an existing policy directory"
check "existing policy is untouched" "$(cat "$conf/services/opa/unmanaged.rego")" SEKRIT
mv "$conf/services/opa" "$work/saved-opa"

document
[ "$status" -ne 0 ] && [ -z "$out" ] && ok "document refuses with no digest, handing over nothing" ||
  fail "no digest: status $status, out=[$out]"

: > "$work/empty-input"
# Reading a directory fails even when the tests run as root.
mkdir "$work/unreadable-input"
for mode in digest document; do
  for input in UNI_CONFIG_CRYPTO FLEET_APPLE_KEY_P8; do
    for problem in missing unreadable empty; do
      : > "$work/log"
      # stdout is held in a variable, never a file: were the refusal to fail, it would be the document.
      out=$(stubbed SCHEMATIC_OPERATOR_DIR="$conf" "$input=$work/$problem-input" \
        UNI_CONFIG_DIGEST="$first" UNI_CONFIG_DIGEST_OUT="$work/refused.env" \
        "$tree/deploy/uniconfig.sh" "$mode" 2> "$work/err")
      status=$?
      label="$mode refuses $problem $input"
      [ "$status" -eq 1 ] && [ ! -s "$work/log" ] && [ -z "$out" ] &&
        [ ! -e "$work/refused.env" ] && ok "$label before invoking the operator or writing output" ||
        fail "$label: expected exit 1, no operator calls and no output"
      [ "$(cat "$work/err")" = "the uni-config does not assemble (input and operator details are withheld)" ] &&
        ok "$label without exposing details" || fail "$label: unexpected diagnostic"
    done
  done
done

echo 'health_poll_interval_seconds: 47' >> "$conf/operator.yaml"
document UNI_CONFIG_DIGEST="$first"
printf '%s' "$out" | fake_apply
[ "$status" -ne 0 ] && [ "$(cat "$work/applied")" = none ] && [[ "$(cat "$work/err")" == *"$first"* ]] &&
  ok "a changed input is refused, saying which digest diff validated, and the apply step is handed nothing" ||
  fail "changed input: status $status, applied [$(cat "$work/applied")], err=[$(cat "$work/err")]"
diffsh UNI_CONFIG_DIGEST_OUT="$work/changed.env"
[ "$status" -eq 0 ] && [ -n "$(recorded "$work/changed.env")" ] && [ "$(recorded "$work/changed.env")" != "$first" ] &&
  ok "diff.sh gives the changed input another digest" || fail "changed digest: status $status, [$(recorded "$work/changed.env")]"

echo 'valid: false' >> "$conf/operator.yaml"
: > "$work/log"
diffsh UNI_CONFIG_DIGEST_OUT="$work/invalid.env" RENDER_DIGEST_OUT="$work/render-invalid.env"
[ "$status" -ne 0 ] && [ ! -e "$work/invalid.env" ] && [ ! -e "$work/render-invalid.env" ] && [ "$(ran)" = "operator validate -" ] &&
  ok "diff.sh fails on a uni-config that does not validate: no digest recorded, nothing rendered" ||
  fail "invalid: status $status, ran [$(ran)], out=[$out]"
[[ "$out" == *"does not validate"* && "$out" != *SEKRIT* ]] &&
  ok "it says so without the operator's output, which quotes the document" || fail "invalid: out=[$out]"

if [ "$failures" -gt 0 ]; then
  echo "$failures failed"; exit 1
fi
echo "all passed"
