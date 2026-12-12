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
lock=$FLEET_DIR/fleet.lock
pins=$FLEET_DIR/images/pins.yaml
image=$FLEET_DIR/build/gateway/image.tar
one=sha256:$(printf '%064d' 1)
two=sha256:$(printf '%064d' 2)
export TACPLUS_BUILD_IMAGE=registry.test/build@$one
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
  unset TACPLUS_BUILD_IMAGE
  run "$cmd"
  rejects "$cmd needs a build image" TACPLUS_BUILD_IMAGE
  equal "$cmd without a build image makes no call" "$calls" ''
  TACPLUS_BUILD_IMAGE=registry.test/build:latest run "$cmd"
  rejects "$cmd refuses a build image by tag" TACPLUS_BUILD_IMAGE
  equal "$cmd with a tag makes no call" "$calls" ''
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
run check
passes "check prints each rebuild's digest" "$(printf 'run %d: %s\n' 1 "$one" 2 "$one")"
equal "check rebuilds twice with the pinned platform" "$calls" "$(printf '%s\n' "$check_call" "$check_call")"
run check 3
passes "check 3 prints three digests" "$(printf 'run %d: %s\n' 1 "$one" 2 "$one" 3 "$one")"
equal "check 3 rebuilds three times" "$calls" "$(printf '%s\n' "$check_call" "$check_call" "$check_call")"
printf '%s\n' "$one" "$two" > "$STUB_DIGESTS"
run check
rejects "check catches a different second rebuild" 'run 2' "$two" "$one"
: > "$STUB_DIGESTS"
run check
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
  run check
  rejects "check refuses an $section gateway lock" fleet.lock
  equal "an $section gateway lock makes no call" "$calls" ''
done

layout=$work/layout
blobs=$layout/blobs/sha256
root=$work/root
web=opt/tacplus/webapp/-
good='[{"service":"tenantecho","title":"Echo","path":"/-/apps/tenantecho/"}]'
page='<h1>Echo</h1>'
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
  local statement attestation
  rm -rf "$layout" "$root"
  mkdir -p "$blobs" "$root/$web/apps/tenantecho"
  echo '{"imageLayoutVersion":"1.0.0"}' > "$layout/oci-layout"
  case "$variant" in
    no-service) apps=${good/tenantecho/another} ;;
    title) apps=${good/Echo/Other} ;;
    path) apps=${good/\/-\/apps\//\/else\/} ;;
    object) apps=${good:1:${#good}-2} ;;
  esac
  [ "$variant" = no-apps ] || printf '%s' "$apps" > "$root/$web/apps.json"
  [ "$variant" = missing ] || printf '%s\n' "$page" > "$root/$web/apps/tenantecho/index.html"
  if [ "$variant" = empty ]; then : > "$root/$web/apps/tenantecho/index.html"; fi
  layers=$(layer_blob gzip "./$web")
  layer_digest=$(jq -r '.digest' <<< "$layers")
  diff_ids=$(sha256sum < "$work/layer.tar")
  diff_ids="\"sha256:${diff_ids%% *}\""
  if [ "$variant" = override ] || [ "$variant" = split ]; then
    if [ "$variant" = override ]; then
      echo '[]' > "$root/$web/apps.json"
      upper=$(layer_blob gzip "$web/apps.json")
      sum=$(sha256sum < "$work/layer.tar")
    else
      printf 'OK' > "$root/$web/apps/tenantecho/index.html"
      upper=$(layer_blob plain "$web/apps/tenantecho/index.html")
      sum=$(jq -r '.digest | sub("^sha256:";"")' <<< "$upper")
    fi
    layers="$layers,$upper"
    diff_ids="$diff_ids,\"sha256:${sum%% *}\""
  fi
  config=$(json_blob application/vnd.oci.image.config.v1+json \
    "{\"architecture\":\"arm64\",\"os\":\"linux\",\"rootfs\":{\"type\":\"layers\",\"diff_ids\":[$diff_ids]}}")
  manifest=$(json_blob "$manifest_type" \
    "{\"schemaVersion\":2,\"mediaType\":\"$manifest_type\",\"config\":$config,\"layers\":[$layers]}")
  desc=$manifest
  if [ "$variant" = index ]; then
    platform=$(jq -c '. + {platform:{architecture:"arm64",os:"linux"}}' <<< "$manifest")
    config=$(json_blob application/vnd.oci.empty.v1+json '{}')
    statement=$(json_blob application/vnd.in-toto+json '{"_type":"https://in-toto.io/Statement/v1"}')
    attestation=$(json_blob "$manifest_type" \
      "{\"schemaVersion\":2,\"mediaType\":\"$manifest_type\",\"config\":$config,\"layers\":[$statement]}")
    index=$(jq -cn --argjson arm "$platform" --argjson att "$attestation" --arg type "$index_type" \
      '{schemaVersion:2,mediaType:$type,manifests:[($att + {platform:{architecture:"unknown",os:"unknown"}}),$arm]}')
    desc=$(json_blob "$index_type" "$index")
    jq -r '.digest' <<< "$manifest" > "$work/manifest.digest"
  fi
  printf '{"schemaVersion":2,"manifests":[%s]}\n' "$desc" > "$layout/index.json"
  if [ "$variant" = corrupt ]; then echo broken >> "$blobs/${layer_digest#sha256:}"; fi
  tar -cf "$image" -C "$layout" .
)

unset TACPLUS_BUILD_IMAGE
for variant in good index split unlocked no-service title path object no-apps missing empty override corrupt; do
  make_image "$variant"
  fixture_status=$?
  [ "$fixture_status" = 0 ] || { fail "could not make the $variant fixture"; exit 1; }
  digest=$(jq -r '.manifests[0].digest' "$layout/index.json")
  write_lock "$digest"
  [ "$variant" != unlocked ] || write_lock "$two"
  if [ "$variant" = index ]; then run served "$image"; else run served; fi
  case "$variant" in
    good|index|split)
      bytes=$((${#page} + 1))
      [ "$variant" != split ] || bytes=2
      passes "served reads the $variant layout" "served: /-/apps/tenantecho/ ($bytes bytes) and /-/apps.json lists tenantecho \"Echo\" in $digest" ;;
    unlocked) rejects "served refuses an unlocked image" "$digest" "$two" fleet.lock ;;
    no-service|title|path|object|override)
      rejects "served reports what apps.json holds ($variant)" "$web/apps.json" "$(<"$root/$web/apps.json")" ;;
    no-apps) rejects "served catches missing apps.json" "$web/apps.json" ;;
    missing|empty) rejects "served catches the $variant page" "$web/apps/tenantecho/index.html" "$variant" ;;
    corrupt) rejects "served catches a corrupt layer" "blob sha256:" "contains sha256:" ;;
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
