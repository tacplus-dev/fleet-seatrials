#!/usr/bin/env bash
# Copyright (c) 2026 Jody Scott
# SPDX-License-Identifier: Apache-2.0
#
# Builds the fleet's gateway, checks that it rebuilds to the locked image, and
# checks the packaged webapp. Live HTTP acceptance needs a running gateway and kernel.
#
#   images/gateway.sh build              # write fleet.lock and build/gateway/image.tar
#   images/gateway.sh check [N]          # after >=2 matching rebuilds, record images/gateway.sha256
#   images/gateway.sh inputs             # digest of the current fleet build inputs
#   images/gateway.sh served [IMAGE_TAR]  # check tenantecho in build/gateway/image.tar
#
# FLEET_DIR selects the checkout. Build and check need TACPLUS_BUILD_IMAGE by
# digest. The served check uses tar, gzip, sha256sum, jq and Python 3.
# Commit images/gateway.sha256 alongside both generated locks after check.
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
usage() { echo "usage: images/gateway.sh build | check [N] | inputs | served [IMAGE_TAR]" >&2; exit 2; }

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

# The compiler drops gateway on a changed re-lock. Keep the successful
# check's fingerprint outside the generated lock so deploy detects that too.
inputs() {
  {
    shasum -a 256 fleet.lock build.lock dependencies.yaml images/pins.yaml &&
      find build/proto -type f ! -name .DS_Store -print0 |
        LC_ALL=C sort -z | xargs -0 shasum -a 256
  } | shasum -a 256 | cut -c1-64
}

check() {
  local runs=$1 i locked output digest status before
  locked=$(locked_image)
  before=$(inputs)
  for ((i=1; i<=runs; i++)); do
    status=0
    output=$(tacplus fleet gateway --check --platform "linux/$arch" 2>&1) || status=$?
    digest=$(sed -n 's/^fleet: the gateway rebuilt to the locked digests; image \(sha256:[0-9a-f]\{64\}\)$/\1/p' <<< "$output")
    if (( status != 0 )) || [ "$digest" != "$locked" ]; then
      die "run $i: tacplus fleet gateway --check exited $status, image ${digest:-<no digest>}, fleet.lock has $locked${output:+; $output}"
    fi
    echo "run $i: $digest"
  done
  [ "$before" = "$(inputs)" ] || die "fleet inputs changed during gateway checks"
  if [ "$runs" -ge 2 ]; then printf '%s\n' "$before" > images/gateway.sha256; fi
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

overlay_content() {
  local target=$1 apps=${2:-} type layer file diff_id sum
  rm -f "$tmp/content"
  while IFS=$'\t' read -r type layer; do
    file=$(blob "$layer")
    case "$type" in
      "$layer_type+gzip") gzip -dc "$file" > "$tmp/layer.tar"; file=$tmp/layer.tar ;;
      "$layer_type") ;;
      *) die "$image: unsupported layer type '$type' for $layer" ;;
    esac
    IFS= read -r diff_id <&3
    sum=$(sha256sum < "$file") || die "$image: cannot hash uncompressed layer $layer"
    [ "sha256:${sum%% *}" = "$diff_id" ] ||
      die "$image: uncompressed layer $layer has diff ID sha256:${sum%% *}, expected $diff_id"
    # Use tar metadata, not recursive path extraction. A directory named
    # after the module must never contribute its children as module bytes.
    python3 -I - "$file" "$tmp" "$target" "$apps" <<'PYTHON' || die "$image: cannot read layer $layer"
from pathlib import Path, PurePosixPath
import shutil
import sys
import tarfile

archive, tmp, target, apps = sys.argv[1:]
wanted = {PurePosixPath(target): Path(tmp, "content")}
if apps:
    wanted[PurePosixPath(apps)] = Path(tmp, "apps.json")
current = {}
with tarfile.open(archive, "r:") as layer:
    for member in layer:
        path = PurePosixPath(member.name)
        for key, output in wanted.items():
            if path.name.startswith(".wh."):
                # Whiteouts affect inherited paths only. This layer's files
                # are written after the scan, regardless of member order.
                removed = path.parent if path.name == ".wh..wh..opq" else path.parent / path.name[4:]
                if removed == key or removed in key.parents:
                    output.unlink(missing_ok=True)
            elif path == key or (not member.isdir() and path in key.parents):
                output.unlink(missing_ok=True)
                if path == key and member.isfile():
                    current[key] = member
                else:
                    current.pop(key, None)
    for key, member in current.items():
        with layer.extractfile(member) as src, wanted[key].open("wb") as dst:
            shutil.copyfileobj(src, dst)
PYTHON
  done < "$tmp/layers" 3< "$tmp/diff_ids"
}

served() {
  local locked descriptor digest file manifest platform bytes entry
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
    descriptor=$(jq -ce --arg arch "$arch" \
      'first(.manifests[] | select(.platform.os == "linux" and .platform.architecture == $arch))' "$file") ||
      die "$image: no manifest for linux/$arch in the image index"
    digest=$(jq -r '.digest' <<< "$descriptor")
  fi
  [ "$(jq -r '.mediaType' <<< "$descriptor")" = "$manifest_type" ] || die "$image: expected an OCI image manifest"
  manifest=$(blob "$digest")
  # A direct manifest carries no platform: the verified config names it.
  file=$(blob "$(jq -r '.config.digest' "$manifest")")
  platform=$(jq -r '"\(.os)/\(.architecture)"' "$file") || die "$image: cannot read the image config"
  [ "$platform" = "linux/$arch" ] ||
    die "$image: image config is for $platform, images/pins.yaml pins linux/$arch"
  jq -er --slurpfile manifest "$manifest" '
    .rootfs | select(.type == "layers") | .diff_ids |
    select(type == "array" and length == ($manifest[0].layers | length) and
      all(.[]; type == "string" and test("^sha256:[0-9a-f]{64}\\z"))) |
    join("\n")
  ' "$file" > "$tmp/diff_ids" ||
    die "$image: expected rootfs type layers and one SHA256 diff ID per manifest layer in rootfs.diff_ids"

  jq -r '.layers[] | [.mediaType, .digest] | @tsv' "$manifest" > "$tmp/layers"
  overlay_content "$page" "$apps"

  [ -f "$tmp/content" ] || die "$image: missing $page"
  [ -s "$tmp/content" ] || die "$image: empty $page"
  bytes=$(wc -c < "$tmp/content")
  bytes=$((bytes))
  [ -f "$tmp/apps.json" ] || die "$image: missing $apps"
  jq -se --arg service "$service" --arg title "$title" --arg path "$url" '
    length == 1 and (.[0] | type == "array" and
      any(.[] | objects; .service == $service and .title == $title and .path == $path))
  ' "$tmp/apps.json" > /dev/null || die "$image: $apps holds: $(<"$tmp/apps.json")"
  # Accept only absolute JS URLs under Echo's packaged assets directory.
  entry=$(python3 -I - "$tmp/content" "$url" <<'PYTHON'
from html.parser import HTMLParser
import re
import sys

asset = re.compile(re.escape(sys.argv[2]) + r"assets/(?:[A-Za-z0-9_-]+/)*[A-Za-z0-9_-][A-Za-z0-9_.-]*\.js")

class EntryParser(HTMLParser):
    def handle_starttag(self, tag, attrs):
        attrs = dict(reversed(attrs))
        src = attrs.get("src") or ""
        if tag == "script" and attrs.get("type") == "module" and asset.fullmatch(src):
            print(src)
            raise SystemExit(0)

with open(sys.argv[1], encoding="utf-8") as page:
    EntryParser().feed(page.read())
raise SystemExit(1)
PYTHON
  ) || die "$image: $page has no local module script under ${url}assets/"
  overlay_content "opt/tacplus/webapp$entry"
  [ -f "$tmp/content" ] || die "$image: missing opt/tacplus/webapp$entry"
  [ -s "$tmp/content" ] || die "$image: empty opt/tacplus/webapp$entry"
  echo "served: $url ($bytes bytes) and /-/apps.json lists $service \"$title\" in $locked; packaged module $entry verified (offline)"
}

case "${1:-}" in
  inputs) [ "$#" = 1 ] || usage; cd "$fleet"; inputs; exit ;;
  build|check)
    if [ "$1" = build ]; then
      [ "$#" = 1 ] || usage
    else
      runs=${2-2}
      [[ $# -le 2 && "$runs" =~ ^[1-9][0-9]*$ ]] || usage
      [ "$runs" -gt 0 ] || usage
      # Invalidate existing evidence before checking. Hold a locked fleet
      # through a re-lock, but never mark a previously unlocked fleet.
      if [ -f "$fleet/images/gateway.sha256" ] || grep -q '^gateway:' "$fleet/fleet.lock"; then
        : > "$fleet/images/gateway.sha256"
      fi
    fi
    [[ "${TACPLUS_BUILD_IMAGE:-}" =~ ^[^@[:space:]]+@sha256:[[:xdigit:]]{64}$ ]] &&
      [ "$TACPLUS_BUILD_IMAGE" = "$(sed -n 's/^build_image: *//p' "$fleet/build.lock")" ] ||
      die "images/gateway.sh: run in the build_image pinned in build.lock and set TACPLUS_BUILD_IMAGE to that exact reference"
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
