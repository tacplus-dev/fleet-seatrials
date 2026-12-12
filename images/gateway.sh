#!/usr/bin/env bash
# Copyright (c) 2026 Jody Scott
# SPDX-License-Identifier: Apache-2.0
#
# Builds the fleet's gateway, checks that it rebuilds to the locked image, and
# reads the webapp from that image. The gateway needs a kernel to start.
#
#   images/gateway.sh build              # write fleet.lock and build/gateway/image.tar
#   images/gateway.sh check [N]          # rebuild against the lock N times (default 2)
#   images/gateway.sh served [IMAGE_TAR]  # check tenantecho in build/gateway/image.tar
#
# FLEET_DIR selects the checkout. Build and check need TACPLUS_BUILD_IMAGE by
# digest. The served check uses GNU tar, gzip, sha256sum and jq.
set -euo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
fleet=${FLEET_DIR:-$here}
# tenantecho contributes webapp `web`, title Echo (fleet-seatrials#73 step 6).
service=tenantecho
title=Echo
url=/-/apps/$service/
manifest_type=application/vnd.oci.image.manifest.v1+json
index_type=application/vnd.oci.image.index.v1+json
layer_type=application/vnd.oci.image.layer.v1.tar

die() { echo "$*" >&2; exit 1; }
usage() { echo "usage: images/gateway.sh build | check [N] | served [IMAGE_TAR]" >&2; exit 2; }

locked_image() {
  local digest
  digest=$(awk '
    /^gateway:[[:space:]]*$/ { gateway = 1; next }
    /^[^[:space:]#]/ { gateway = 0 }
    gateway && /^    image: / { print $2; exit }
  ' fleet.lock)
  [[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]] ||
    die "fleet.lock has no valid gateway image: run images/gateway.sh build"
  echo "$digest"
}

check() {
  local runs=$1 i locked output digest status
  locked=$(locked_image)
  for ((i=1; i<=runs; i++)); do
    status=0
    output=$(tacplus fleet gateway --check --platform "linux/$arch" 2>&1) || status=$?
    digest=$(sed -n 's/^fleet: the gateway rebuilt to the locked digests; image \(sha256:[0-9a-f]\{64\}\)$/\1/p' <<< "$output")
    if (( status != 0 )) || [ "$digest" != "$locked" ]; then
      die "run $i: tacplus fleet gateway --check exited $status, image ${digest:-<no digest>}, fleet.lock has $locked${output:+; $output}"
    fi
    echo "run $i: $digest"
  done
}

# blob DIGEST -> its path, once its contents match its name.
blob() {
  local digest=$1 file sum
  [[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]] || die "$image: invalid blob digest '$digest'"
  file=$tmp/layout/blobs/sha256/${digest#sha256:}
  [ -f "$file" ] || die "$image: missing blob $digest"
  sum=$(sha256sum < "$file") || die "$image: cannot hash blob $digest"
  [ "${sum%% *}" = "${digest#sha256:}" ] || die "$image: blob $digest contains sha256:${sum%% *}"
  echo "$file"
}

served() {
  local locked descriptor type digest file manifest layer member bytes
  local apps=opt/tacplus/webapp/-/apps.json page=opt/tacplus/webapp${url}index.html
  locked=$(locked_image)
  [ -f "$image" ] || die "$image missing: run images/gateway.sh build"
  tmp=$(mktemp -d)
  trap 'rm -rf "$tmp"' EXIT
  mkdir "$tmp/layout"
  tar -xf "$image" -C "$tmp/layout" || die "$image: cannot unpack OCI layout"
  descriptor=$(jq -ce '.manifests[0]' "$tmp/layout/index.json") || die "$image: missing manifest in index.json"
  # BuildKit's containerimage.digest names the top descriptor in index.json.
  digest=$(jq -r '.digest' <<< "$descriptor")
  [ "$digest" = "$locked" ] || die "$image: manifest $digest, fleet.lock has $locked"
  if [ "$(jq -r '.mediaType' <<< "$descriptor")" = "$index_type" ]; then
    file=$(blob "$digest")
    descriptor=$(jq -ce --arg arch "$arch" 'first(.manifests[] | select(.platform.architecture == $arch))' "$file") ||
      die "$image: no manifest for $arch in the image index"
    digest=$(jq -r '.digest' <<< "$descriptor")
  fi
  [ "$(jq -r '.mediaType' <<< "$descriptor")" = "$manifest_type" ] || die "$image: expected an OCI image manifest"
  manifest=$(blob "$digest")
  blob "$(jq -r '.config.digest' "$manifest")" > /dev/null

  # Replace each saved file only when the layer carries it. Keep the spelling
  # from the tar for extraction: some layers name their members with ./.
  jq -r '.layers[] | [.mediaType, .digest] | @tsv' "$manifest" > "$tmp/layers"
  while IFS=$'\t' read -r type layer; do
    file=$(blob "$layer")
    case "$type" in
      "$layer_type+gzip") gzip -dc "$file" > "$tmp/layer.tar"; file=$tmp/layer.tar ;;
      "$layer_type") ;;
      *) die "$image: unsupported layer type '$type' for $layer" ;;
    esac
    tar -tf "$file" | awk -v apps="$apps" -v page="$page" '
      { path = $0; sub(/^\.\//, "", path) }
      path == apps || path == page
    ' > "$tmp/members" || die "$image: cannot list layer $layer"
    while IFS= read -r member; do
      case "${member#./}" in
        "$apps") tar -xOf "$file" "$member" > "$tmp/apps.json" ;;
        "$page")
          # tar gives the member's size in bytes, including any final newline.
          # shellcheck disable=SC2016
          tar -xf "$file" --to-command='echo "$TAR_SIZE"' "$member" > "$tmp/page.size" ;;
      esac
    done < "$tmp/members"
  done < "$tmp/layers"

  [ -f "$tmp/page.size" ] || die "$image: missing $page"
  bytes=$(<"$tmp/page.size")
  [[ "$bytes" =~ ^[1-9][0-9]*$ ]] || die "$image: empty $page"
  [ -f "$tmp/apps.json" ] || die "$image: missing $apps"
  jq -se --arg service "$service" --arg title "$title" --arg path "$url" '
    length == 1 and (.[0] | type == "array" and
      any(.[] | objects; .service == $service and .title == $title and .path == $path))
  ' "$tmp/apps.json" > /dev/null || die "$image: $apps holds: $(<"$tmp/apps.json")"
  echo "served: $url ($bytes bytes) and /-/apps.json lists $service \"$title\" in $locked"
}

case "${1:-}" in
  build|check)
    if [ "$1" = build ]; then
      [ "$#" = 1 ] || usage
    else
      runs=${2-2}
      [[ $# -le 2 && "$runs" =~ ^[1-9][0-9]*$ ]] || usage
      [ "$runs" -gt 0 ] || usage
    fi
    [[ "${TACPLUS_BUILD_IMAGE:-}" =~ ^[^@[:space:]]+@sha256:[[:xdigit:]]{64}$ ]] ||
      die "images/gateway.sh: set TACPLUS_BUILD_IMAGE by digest (images/build.sh build-image-ref)"
    ;;
  served)
    [ "$#" -le 2 ] || usage
    image=${2:-$fleet/build/gateway/image.tar}
    [[ "$image" = /* ]] || image=$PWD/$image
    ;;
  *) usage ;;
esac
cd "$fleet"
arch=$(sed -n 's/^platforms: *\[ *\([[:alnum:]]*\) *\] *$/\1/p' images/pins.yaml)
case "$arch" in amd64|arm64) ;; *) die "images/pins.yaml: the gateway needs exactly one platform, amd64 or arm64" ;; esac
case "$1" in
  build) tacplus fleet gateway --platform "linux/$arch"; locked_image ;;
  check) check "$runs" ;;
  served) served ;;
esac
