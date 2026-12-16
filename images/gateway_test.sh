#!/usr/bin/env bash
# Copyright (c) 2026 Jody Scott
# SPDX-License-Identifier: Apache-2.0
#
# Tests images/gateway.sh against a stub tacplus and small OCI images. The
# lock, build, layers and every tacplus call belong to the temporary fleet.
#
#   images/gateway_test.sh
set -uo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export FLEET_DIR=$work/fleet STUB_LOG=$work/calls PATH=$work/bin:$PATH
mkdir -p "$work/bin" "$FLEET_DIR/images" "$FLEET_DIR/build/gateway"
mkdir -p "$FLEET_DIR/build/proto"
echo "package example;" > "$FLEET_DIR/build/proto/example.proto"
touch "$FLEET_DIR/dependencies.yaml"
proof=$FLEET_DIR/images/gateway.sha256
lock=$FLEET_DIR/fleet.lock
pins=$FLEET_DIR/images/pins.yaml
image=$FLEET_DIR/build/gateway/image.tar
one=sha256:$(printf '%064d' 1)
two=sha256:$(printf '%064d' 2)
export TACPLUS_BUILD_IMAGE=registry.test/build@$one
echo "build_image: $TACPLUS_BUILD_IMAGE" > "$FLEET_DIR/build.lock"
printf 'platforms: [arm64]\n' > "$pins"

# The service's image, the output hash and the next top-level section's image
# must never stand in for gateway.image.
write_lock() {
  cat > "$lock" <<LOCK
services:
    - name: gateway
      image: $two
gateway:
    version: main-91940faddbb1
    platform: linux/arm64
    outputs:
        - name: binary
          sha256: ${two#sha256:}
    image: $1
other:
    image: $two
LOCK
}
write_lock "$one"
cat > "$work/bin/tacplus" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
echo "$*" >> "$STUB_LOG"
[ "$PWD" = "$FLEET_DIR" ] || { echo "expected tacplus in $FLEET_DIR" >&2; exit 1; }
case "$*" in
  'fleet gateway --platform linux/'*)
    sed -i "/^gateway:/,/^other:/s/^    image: .*/    image: $STUB_BUILD/" fleet.lock
    echo "fleet: gateway main-91940faddbb1 image $STUB_BUILD in build/gateway/image.tar; lock written" ;;
  'fleet gateway --check --platform linux/'*)
    run=$(awk 'END { print NR }' "$STUB_LOG")
    digest=$(sed -n "${run}p" "$STUB_DIGESTS")
    echo "fleet: the gateway rebuilt to the locked digests; image $digest"
    exit "${STUB_EXIT:-0}" ;;
  *) echo "unexpected tacplus $*" >&2; exit 1 ;;
esac
STUB
chmod +x "$work/bin/tacplus"
export STUB_DIGESTS=$work/digests STUB_BUILD=$one
printf '%s\n' "$one" "$one" "$one" > "$STUB_DIGESTS"

failures=0
fail() { echo "FAIL $*"; failures=$((failures + 1)); }
ok() { echo "ok   $*"; }
empty_proof() {
  if [ -f "$proof" ] && [ ! -s "$proof" ]; then ok "$1"; else fail "$1"; fi
}
run() {
  : > "$STUB_LOG"
  status=0
  out=$(bash "$here/images/gateway.sh" "$@" 2>"$work/err") || status=$?
  err=$(<"$work/err")
  calls=$(<"$STUB_LOG")
}
equal() {
  if [ "$2" = "$3" ]; then ok "$1"; else fail "$1: got [$2], want [$3]"; fi
}
passes() {
  if [ "$status" = 0 ]; then equal "$1" "$out" "$2"; else fail "$1: exit $status [$err]"; fi
}
rejects() { # NAME TEXT...: each text in the error
  local name=$1 want; shift
  if [ "$status" = 0 ]; then fail "$name: passed [$out]"; return; fi
  for want in "$@"; do
    [[ "$err" == *"$want"* ]] || { fail "$name: missing [$want] in [$err]"; return; }
  done
  ok "$name"
}

for args in '' unknown; do
  if [ -z "$args" ]; then run; else run "$args"; fi
  rejects "usage for [$args]" 'usage: images/gateway.sh'
  equal "usage exit for [$args]" "$status" 2
done
write_lock "$two"
run build
passes "build prints the digest written to fleet.lock" "fleet: gateway main-91940faddbb1 image $one in build/gateway/image.tar; lock written
$one"
equal "build uses the pinned platform" "$calls" 'fleet gateway --platform linux/arm64'
for cmd in build check; do
  echo previous > "$proof"
  unset TACPLUS_BUILD_IMAGE
  run "$cmd"
  rejects "$cmd needs a build image" TACPLUS_BUILD_IMAGE
  equal "$cmd without a build image makes no call" "$calls" ''
  if [ "$cmd" = check ]; then
    empty_proof "missing build image invalidates prior proof"
  fi
  echo previous > "$proof"
  TACPLUS_BUILD_IMAGE=registry.test/build:latest run "$cmd"
  rejects "$cmd refuses a build image by tag" TACPLUS_BUILD_IMAGE
  equal "$cmd with a tag makes no call" "$calls" ''
  if [ "$cmd" = check ]; then
    empty_proof "tagged build image invalidates prior proof"
  fi
  echo previous > "$proof"
  TACPLUS_BUILD_IMAGE=registry.test/ci/tacplus-build@$two run "$cmd"
  rejects "$cmd refuses a different digest-pinned builder" TACPLUS_BUILD_IMAGE build.lock
  equal "$cmd with another builder makes no call" "$calls" ''
  if [ "$cmd" = check ]; then
    empty_proof "different builder invalidates prior proof"
  fi
  export TACPLUS_BUILD_IMAGE=registry.test/build@$one
done
for platforms in 'arm64, amd64' ''; do
  echo "platforms: [$platforms]" > "$pins"
  run build
  rejects "build refuses platforms [$platforms]" images/pins.yaml
  equal "platforms [$platforms] make no call" "$calls" ''
done
echo 'platforms: [arm64]' > "$pins"

check_call='fleet gateway --check --platform linux/arm64'
run check 1
empty_proof "a single rebuild cannot qualify a lock"
run check
equal "two matching rebuilds qualify a lock" "$(test -s "$proof" && echo yes || echo no)" yes
passes "check prints each rebuild's digest" "$(printf 'run %d: %s\n' 1 "$one" 2 "$one")"
equal "check rebuilds twice with the pinned platform" "$calls" "$(printf '%s\n' "$check_call" "$check_call")"
cp "$proof" "$work/verified"
touch "$FLEET_DIR/build/proto/.DS_Store"
run inputs
passes "unrelated Finder metadata does not change the checked inputs" "$(cat "$work/verified")"
for name in extra.json extensionless; do
  echo changed > "$FLEET_DIR/build/proto/$name"
  run inputs
  if [ "$status" = 0 ] && [ "$out" != "$(cat "$work/verified")" ]; then
    ok "$name changes the checked inputs"
  else
    fail "$name not included in checked inputs"
  fi
  rm "$FLEET_DIR/build/proto/$name"
done
run check 3
passes "check 3 prints three digests" "$(printf 'run %d: %s\n' 1 "$one" 2 "$one" 3 "$one")"
equal "check 3 rebuilds three times" "$calls" "$(printf '%s\n' "$check_call" "$check_call" "$check_call")"
echo previous > "$proof"
printf '%s\n' "$one" "$two" > "$STUB_DIGESTS"
run check
rejects "check catches a different second rebuild" 'run 2' "$two" "$one"
empty_proof "failed rebuild invalidates prior proof"
echo previous > "$proof"
: > "$STUB_DIGESTS"
run check
empty_proof "missing digest invalidates prior proof"
rejects "check catches a missing digest" 'run 1' 'no digest' "$one"
printf '%s\n' "$one" > "$STUB_DIGESTS"
STUB_EXIT=7 run check
rejects "check fails when tacplus fails" 'run 1' '7'
for section in absent incomplete; do
  write_lock "$one"
  case "$section" in
    absent) sed -i '/^gateway:/,$d' "$lock" ;;
    incomplete) sed -i '/^gateway:/,/^other:/{ /^    image:/d; }' "$lock" ;;
  esac
  rm -f "$proof"
  run check
  if [ "$section" = absent ]; then
    equal "failed check leaves an unlocked fleet unlocked" "$(test -e "$proof" && echo yes || echo no)" no
  else
    empty_proof "incomplete gateway lock leaves a hold marker"
  fi
  echo previous > "$proof"
  run check
  empty_proof "$section lock invalidates prior proof"
  rejects "check refuses an $section gateway lock" fleet.lock
  equal "an $section gateway lock makes no call" "$calls" ''
done

layout=$work/layout
blobs=$layout/blobs/sha256
root=$work/root
web=opt/tacplus/webapp/-
good='[{"service":"tenantecho","title":"Echo","path":"/-/apps/tenantecho/"}]'
entry=/-/apps/tenantecho/assets/index-fixture42.js
module=opt/tacplus/webapp$entry
page="<script type=\"module\" crossorigin src=\"$entry\"></script>"
upper_page="<h1>Echo</h1>$page"
manifest_type=application/vnd.oci.image.manifest.v1+json
index_type=application/vnd.oci.image.index.v1+json
layer_type=application/vnd.oci.image.layer.v1.tar

# Store a blob by digest and print its descriptor. Text fixtures are ASCII.
store_blob() {
  local file=$1 type=$2 size=$3 sum
  sum=$(sha256sum < "$file")
  sum=${sum%% *}
  mv "$file" "$blobs/$sum"
  printf '{"mediaType":"%s","size":%d,"digest":"sha256:%s"}' "$type" "$size" "$sum"
}
json_blob() {
  printf '%s' "$2" > "$work/json"
  store_blob "$work/json" "$1" "${#2}"
}
layer_blob() { # gzip or plain, then layer members
  local format=$1 packed raw
  shift
  tar -cf "$work/layer.tar" -C "$root" "$@"
  gzip -nc "$work/layer.tar" > "$work/layer.gz"
  read -r packed raw < <(gzip -l "$work/layer.gz" | awk 'NR == 2 {print $1, $2}')
  if [ "$format" = gzip ]; then
    store_blob "$work/layer.gz" "$layer_type+gzip" "$packed"
  else
    store_blob "$work/layer.tar" "$layer_type" "$raw"
  fi
}
make_image() (
  set -e
  local variant=$1 apps=$good layers upper manifest config desc platform index layer_digest diff_ids sum
  local statement attestation config_arch=arm64
  local whiteout=
  [ "$variant" != amd64 ] || config_arch=amd64
  rm -rf "$layout" "$root"
  mkdir -p "$blobs" "$root/${module%/*}"
  echo '{"imageLayoutVersion":"1.0.0"}' > "$layout/oci-layout"
  case "$variant" in
    no-service) apps=${good/tenantecho/another} ;;
    title) apps=${good/Echo/Other} ;;
    path) apps=${good/\/-\/apps\//\/else\/} ;;
    object) apps=${good:1:${#good}-2} ;;
  esac
  [ "$variant" = no-apps ] || printf '%s' "$apps" > "$root/$web/apps.json"
  [ "$variant" = missing ] || printf '%s\n' "$page" > "$root/$web/apps/tenantecho/index.html"
  case "$variant" in
    empty) : > "$root/$web/apps/tenantecho/index.html" ;;
    placeholder) printf 'OK' > "$root/$web/apps/tenantecho/index.html" ;;
    comment-module) printf '<!--%s-->' "$page" > "$root/$web/apps/tenantecho/index.html" ;;
    unsafe-module)
      printf '<script type="module" src="/-/apps/tenantecho/assets/../index.js"></script>' \
        > "$root/$web/apps/tenantecho/index.html" ;;
  esac
  case "$variant" in
    empty-module) : > "$root/$module" ;;
    missing-module) ;;
    *) printf 'export {};\n' > "$root/$module" ;;
  esac
  layers=$(layer_blob gzip "./$web")
  layer_digest=$(jq -r '.digest' <<< "$layers")
  diff_ids=$(sha256sum < "$work/layer.tar")
  diff_ids="\"sha256:${diff_ids%% *}\""
  if [ "$variant" = override ] || [ "$variant" = split ] || [ "$variant" = placeholder-override ]; then
    if [ "$variant" = override ]; then
      echo '[]' > "$root/$web/apps.json"
      upper=$(layer_blob gzip "$web/apps.json")
      sum=$(sha256sum < "$work/layer.tar")
    else
      if [ "$variant" = split ]; then
        printf '%s' "$upper_page" > "$root/$web/apps/tenantecho/index.html"
      else
        printf 'OK' > "$root/$web/apps/tenantecho/index.html"
      fi
      upper=$(layer_blob plain "$web/apps/tenantecho/index.html")
      sum=$(jq -r '.digest | sub("^sha256:";"")' <<< "$upper")
    fi
    layers="$layers,$upper"
    diff_ids="$diff_ids,\"sha256:${sum%% *}\""
  fi
  case "$variant" in
    file-ancestor|symlink-assets|directory-module|directory-page|directory-apps)
      local member
      case "$variant" in
        file-ancestor) member=$web/apps/tenantecho ;;
        symlink-assets) member=${module%/*} ;;
        directory-module) member=$module ;;
        directory-page) member=$web/apps/tenantecho/index.html ;;
        directory-apps) member=$web/apps.json ;;
      esac
      mv "$root/$member" "$work/lower"
      case "$variant" in
        file-ancestor) echo other > "$root/$member" ;;
        symlink-assets) ln -s absent "$root/$member" ;;
        directory-*) mkdir "$root/$member"; mv "$work/lower" "$root/$member/child" ;;
      esac
      upper=$(layer_blob gzip "./$member")
      layers="$layers,$upper"
      sum=$(sha256sum < "$work/layer.tar")
      diff_ids="$diff_ids,\"sha256:${sum%% *}\""
      rm -rf "$work/lower" ;;
  esac
  case "$variant" in
    whiteout-module) whiteout=${module%/*}/.wh.${module##*/} ;;
    whiteout-assets) whiteout=$web/apps/tenantecho/assets/.wh..wh..opq ;;
    whiteout-file) whiteout=$web/.wh.apps.json ;;
    whiteout-directory) whiteout=$web/apps/.wh.tenantecho ;;
    whiteout-opaque|whiteout-recreate-*|whiteout-later) whiteout=$web/.wh..wh..opq ;;
  esac
  if [ -n "$whiteout" ]; then
    : > "$root/$whiteout"
    printf '%s' "$upper_page" > "$root/$web/apps/tenantecho/index.html"
    case "$variant" in
      whiteout-recreate-first)
        upper=$(layer_blob gzip "./$whiteout" "$web/apps.json" "$web/apps/tenantecho/index.html" "$module") ;;
      whiteout-recreate-last)
        upper=$(layer_blob gzip "$web/apps.json" "$web/apps/tenantecho/index.html" "$module" "./$whiteout") ;;
      *) upper=$(layer_blob gzip "./$whiteout") ;;
    esac
    layers="$layers,$upper"
    sum=$(sha256sum < "$work/layer.tar")
    diff_ids="$diff_ids,\"sha256:${sum%% *}\""
    if [ "$variant" = whiteout-later ]; then
      upper=$(layer_blob gzip "$web/apps.json" "$web/apps/tenantecho/index.html" "$module")
      layers="$layers,$upper"
      sum=$(sha256sum < "$work/layer.tar")
      diff_ids="$diff_ids,\"sha256:${sum%% *}\""
    fi
  fi
  case "$variant" in
    wrong-diff-id) diff_ids=$(printf '"sha256:%064d"' 0) ;;
    missing-diff-id) diff_ids= ;;
    extra-diff-id) diff_ids="$diff_ids,$diff_ids" ;;
    non-string-diff-id) diff_ids=0 ;;
  esac
  config=$(json_blob application/vnd.oci.image.config.v1+json \
    "{\"architecture\":\"$config_arch\",\"os\":\"linux\",\"rootfs\":{\"type\":\"layers\",\"diff_ids\":[$diff_ids]}}")
  manifest=$(json_blob "$manifest_type" \
    "{\"schemaVersion\":2,\"mediaType\":\"$manifest_type\",\"config\":$config,\"layers\":[$layers]}")
  desc=$manifest
  if [ "${variant#index}" != "$variant" ]; then
    platform=$(jq -c '. + {platform:{architecture:"arm64",os:"linux"}}' <<< "$manifest")
    config=$(json_blob application/vnd.oci.empty.v1+json '{}')
    statement=$(json_blob application/vnd.in-toto+json '{"_type":"https://in-toto.io/Statement/v1"}')
    attestation=$(json_blob "$manifest_type" \
      "{\"schemaVersion\":2,\"mediaType\":\"$manifest_type\",\"config\":$config,\"layers\":[$statement]}")
    # The other-OS entry shares the pinned architecture; its config is not a Linux image config.
    index=$(jq -cn --argjson arm "$platform" --argjson att "$attestation" --arg type "$index_type" \
      --arg variant "$variant" '
      ($att + {platform:{architecture:"arm64",os:"freebsd"}}) as $other |
      {schemaVersion:2,mediaType:$type,manifests:([$att + {platform:{architecture:"unknown",os:"unknown"}}] +
        if $variant == "index-os-first" then [$other,$arm]
        elif $variant == "index-no-linux" then [$other]
        else [$arm] end)}')
    desc=$(json_blob "$index_type" "$index")
    jq -r '.digest' <<< "$manifest" > "$work/manifest.digest"
  fi
  printf '{"schemaVersion":2,"manifests":[%s]}\n' "$desc" > "$layout/index.json"
  if [ "$variant" = corrupt ]; then echo broken >> "$blobs/${layer_digest#sha256:}"; fi
  tar -cf "$image" -C "$layout" .
)

unset TACPLUS_BUILD_IMAGE
for variant in good index index-os-first index-no-linux split amd64 unlocked no-service title path object no-apps missing empty override corrupt \
  wrong-diff-id missing-diff-id extra-diff-id non-string-diff-id \
  placeholder placeholder-override comment-module unsafe-module missing-module empty-module \
  file-ancestor symlink-assets directory-module directory-page directory-apps \
  whiteout-module whiteout-assets whiteout-file whiteout-directory whiteout-opaque whiteout-recreate-first whiteout-recreate-last whiteout-later; do
  make_image "$variant"
  fixture_status=$?
  [ "$fixture_status" = 0 ] || { fail "could not make the $variant fixture"; exit 1; }
  digest=$(jq -r '.manifests[0].digest' "$layout/index.json")
  write_lock "$digest"
  [ "$variant" != unlocked ] || write_lock "$two"
  if [ "$variant" = index ]; then run served "$image"; else run served; fi
  case "$variant" in
    good|index|index-os-first|split|whiteout-recreate-*|whiteout-later)
      bytes=$((${#page} + 1))
      case "$variant" in split|whiteout-*) bytes=${#upper_page} ;; esac
      passes "served reads the $variant layout" "served: /-/apps/tenantecho/ ($bytes bytes) and /-/apps.json lists tenantecho \"Echo\" in $digest; packaged module $entry verified (offline)" ;;
    index-no-linux) rejects "served refuses an index with no Linux manifest for the pinned architecture" \
      'no manifest for linux/arm64 in the image index' ;;
    amd64) rejects "served refuses a direct manifest whose config has another architecture" \
      'image config is for linux/amd64' 'pins linux/arm64' ;;
    unlocked) rejects "served refuses an unlocked image" "$digest" "$two" fleet.lock ;;
    no-service|title|path|object|override)
      rejects "served reports what apps.json holds ($variant)" "$web/apps.json" "$(<"$root/$web/apps.json")" ;;
    no-apps) rejects "served catches missing apps.json" "$web/apps.json" ;;
    missing|empty) rejects "served catches the $variant page" "$web/apps/tenantecho/index.html" "$variant" ;;
    placeholder|placeholder-override|comment-module|unsafe-module)
      rejects "served catches the $variant page" "$web/apps/tenantecho/index.html" "has no local module script" ;;
    missing-module|whiteout-module|whiteout-assets|directory-module|symlink-assets)
      rejects "served catches the $variant entry" "missing $module" ;;
    empty-module) rejects "served catches the empty entry" "empty $module" ;;
    whiteout-file|directory-apps) rejects "served catches $variant replacing apps.json" "missing $web/apps.json" ;;
    whiteout-directory|whiteout-opaque|file-ancestor|directory-page)
      rejects "served catches the $variant page" "missing $web/apps/tenantecho/index.html" ;;
    corrupt) rejects "served catches a corrupt layer" "blob sha256:" "contains sha256:" ;;
    wrong-diff-id) rejects "served rejects an incorrect uncompressed layer digest" \
      "uncompressed layer sha256:" "has diff ID sha256:" "expected sha256:$(printf '%064d' 0)" ;;
    missing-diff-id|extra-diff-id|non-string-diff-id)
      rejects "served rejects $variant" "one SHA256 diff ID per manifest layer in rootfs.diff_ids" ;;
  esac
  if [ "$variant" = index ]; then
    inner=$(<"$work/manifest.digest")
    write_lock "$inner"
    run served "$image"
    rejects "served rejects an index when only its arm64 manifest is locked" "$image: manifest $digest, fleet.lock has $inner"
  fi
done

if [ "$failures" -gt 0 ]; then
  echo "$failures failed"; exit 1
fi
echo "all passed"
