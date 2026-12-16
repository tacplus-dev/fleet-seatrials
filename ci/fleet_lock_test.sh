#!/usr/bin/env bash
# Copyright (c) 2026 Jody Scott
# SPDX-License-Identifier: Apache-2.0
#
# Tests the fleet's lock against its manifest (#1): the fleet builds its own
# images from source (`images: source`, tacplus#950), so fleet.lock records
# every fleet.yaml service with no image. A service releases.yaml names (its
# main release, written by ci/relock-mains.sh) is locked pinned at that commit,
# main-<12 hex>; any other at its stated line's release tag's commit. What
# images/build.sh builds is that commit. The compiler pinned in images/pins.yaml
# is its stamp there, tacplus_version, which ci/tools.sh and
# images/tacplus-build.cloudbuild.yaml give it: a release of fleet.yaml's line
# (v<line>.<patch>-seatrials, at its tag), or a commit of tacplus main past one
# (<newest tag reachable>-seatrials-main, as ci/heads.sh stamps a main build).
# Every locked commit carries what images/build.sh builds its image from, its
# tacplus.yaml and its Dockerfile: redo v0.1.5 had none, and the first deploy's
# images job failed on it (#68). The Dockerfile's final stage must set
# HEALTH_PORT to 8444 so the launcher can probe the chassis in plaintext (#131).
# Needs bash, git (it reads the tags and the commits from GitHub) and yq.
#
#   ci/fleet_lock_test.sh
set -uo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
source "$here/ci/health-port.sh"
failed=0
fail() { echo "FAIL $*"; failed=1; }
ok() { echo "ok   $*"; }
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

manifest="$here/fleet.yaml" lock="$here/fleet.lock" releases="$here/releases.yaml"
# tag_commit REPO TAG: the commit TAG names (an annotated tag peeled).
tag_commit() {
  git ls-remote "$1" "refs/tags/$2" "refs/tags/$2^{}" 2>/dev/null \
    | awk '{ c[$2] = $1 } END { print (c[t "^{}"] != "" ? c[t "^{}"] : c[t]) }' t="refs/tags/$2"
}

line=$(yq '.tacplus' "$manifest")
[ "$(yq '.tacplus' "$lock")" = "$line" ] && ok "fleet.lock is of fleet.yaml's line, tacplus $line" \
  || fail "fleet.lock's tacplus '$(yq '.tacplus' "$lock")' is fleet.yaml's '$line'"
[ "$(yq '.images' "$manifest")" = source ] && ok "fleet.yaml builds its images from source" \
  || fail "fleet.yaml says images: source, not '$(yq '.images' "$manifest")'"
[ "$(yq '.images' "$lock")" = source ] && ok "fleet.lock was written for images from source" \
  || fail "fleet.lock says images: source, not '$(yq '.images' "$lock")'"

want=$(yq '.services[].name' "$manifest") got=$(yq '.services[].name' "$lock")
[ "$want" = "$got" ] && ok "fleet.lock holds fleet.yaml's services, in order" \
  || fail "fleet.lock's services [$(echo $got)] are fleet.yaml's [$(echo $want)]"

# releases.yaml, when there is one: ci/relock-mains.sh's, every service by commit and none by image.
if [ -f "$releases" ]; then
  grep -q 'Written by ci/relock-mains.sh' "$releases" && ok "releases.yaml says it is written by ci/relock-mains.sh" \
    || fail "releases.yaml says it is written by ci/relock-mains.sh, not by hand"
  extra=$(yq '.releases[] | select(has("image")) | .name' "$releases")
  [ -z "$extra" ] && ok "releases.yaml names no image (images: source builds them)" \
    || fail "releases.yaml names an image for $(echo $extra), under images: source"
fi

while read -r name stated; do
  version=$(yq ".services[] | select(.name == \"$name\") | .version" "$lock")
  repo=$(yq ".services[] | select(.name == \"$name\") | .repo" "$lock")
  commit=$(yq ".services[] | select(.name == \"$name\") | .commit" "$lock")
  image=$(yq ".services[] | select(.name == \"$name\") | .image // \"\"" "$lock")
  pinned=$(yq ".services[] | select(.name == \"$name\") | .pinned // false" "$lock")
  main=""
  [ ! -f "$releases" ] || main=$(yq ".releases[] | select(.name == \"$name\") | .commit" "$releases")
  [ -z "$image" ] || fail "$name: locked with the image $image, under images: source"
  if [ -n "$main" ]; then
    [ "$pinned" = true ] && [ "$commit" = "$main" ] && [ "$version" = "main-${main:0:12}" ] \
      && ok "$name: pinned at its main release $version, releases.yaml's commit" \
      || { fail "$name: locked $version at '$commit' (pinned: $pinned), not releases.yaml's main-${main:0:12} at $main"; continue; }
  else
    [ "$pinned" != true ] || { fail "$name: locked pinned at $version, but releases.yaml does not name it"; continue; }
    [[ "$version" == "$stated".* ]] || { fail "$name: locked $version, not in its line $stated"; continue; }
    tagged=$(tag_commit "$repo" "v$version")
    [ -n "$tagged" ] && [ "$tagged" = "$commit" ] && ok "$name: v$version at its tag's commit ${commit:0:12}" \
      || fail "$name: locked at '$commit', v$version of $repo is '$tagged'"
  fi
  # What images/build.sh builds the image from: the service's tacplus.yaml and its Dockerfile.
  dir=$tmp/$name
  if git init -q "$dir" && git -C "$dir" fetch -q --depth 1 "$repo" "$commit" 2>/dev/null; then
    missing=""
    for f in tacplus.yaml Dockerfile; do
      git -C "$dir" cat-file -e "FETCH_HEAD:$f" 2>/dev/null || missing="$missing $f"
    done
    [ -z "$missing" ] && ok "$name: $version has its tacplus.yaml and Dockerfile" \
      || fail "$name: $version (${commit:0:12}) has no$missing: images/build.sh cannot build its image"
    # Operator runs its own binary directly, without the chassis launcher.
    if [ "$name" = operator ]; then
      [ "$commit" = "$(yq '.operator_commit' "$here/images/pins.yaml")" ] \
        && ok "operator: contract matches the image pin" || fail "operator: contract differs from operator_commit"
      git -C "$dir" cat-file blob FETCH_HEAD:proto/services/operator.proto | cmp -s - "$here/build/proto/services/operator.proto" \
        && ok "operator: generated fleet input matches its source" || fail "operator: stale contract in build/proto"
    elif ! port=$(git -C "$dir" cat-file blob FETCH_HEAD:Dockerfile | dockerfile_health_port); then
      fail "$name: cannot read HEALTH_PORT from $version's Dockerfile"
    elif [ "$port" = 8444 ]; then
      ok "$name: $version's launcher probes the plaintext health port 8444"
    else
      fail "$name: $version's final stage has HEALTH_PORT=${port:-<unset> (launcher defaults to 5000, a TLS gRPC port)};" \
        "the launcher's plaintext probe needs the chassis's health port 8444"
    fi
  else
    fail "$name: cannot fetch $repo at $commit"
  fi
done < <(yq '.services[] | .name + " " + .version' "$manifest")

pinned=$(sed -n 's/^tacplus_commit: *//p' "$here/images/pins.yaml")
stamps=$(sed -n 's/^tacplus_version: *//p' "$here/images/pins.yaml")
tacplus_repo=https://github.com/tacplus-dev/tacplus.git
if [[ "$stamps" =~ ^v[0-9][0-9.]*-seatrials$ ]] && [[ "$stamps" == "v$line".* ]]; then
  release=${stamps%-seatrials}
  tagged=$(tag_commit "$tacplus_repo" "$release")
  [ "$tagged" = "$pinned" ] && ok "the compiler is tacplus $release, stamped $stamps" \
    || fail "images/pins.yaml's tacplus_commit '$pinned' is tacplus $release ('$tagged'), the stamp $stamps"
elif [[ "$stamps" =~ ^v[0-9][0-9.]*-seatrials-main$ ]] && [[ "$stamps" == "v$line".* ]]; then
  # A build of tacplus main: the commit is on main, and its newest release tag is the stamp's.
  release=${stamps%-seatrials-main} g=$tmp/tacplus
  if git init -q "$g" && git -C "$g" fetch -q --filter=tree:0 --tags "$tacplus_repo" main 2>/dev/null; then
    git -C "$g" merge-base --is-ancestor "$pinned" FETCH_HEAD 2>/dev/null \
      && ok "the compiler, tacplus_commit ${pinned:0:12}, is on tacplus main" \
      || fail "images/pins.yaml's tacplus_commit '$pinned' is not on tacplus main"
    described=$(git -C "$g" describe --tags --abbrev=0 --match 'v[0-9]*' "$pinned" 2>/dev/null)
    [ "$described" = "$release" ] && ok "the compiler is tacplus main past $release, stamped $stamps" \
      || fail "images/pins.yaml's tacplus_commit '$pinned' is past tacplus '$described', not the stamp's $release ($stamps)"
  else
    fail "cannot fetch tacplus main from $tacplus_repo"
  fi
else
  fail "images/pins.yaml's tacplus_version stamps tacplus $line: v$line.<patch>-seatrials (a release) or v$line.<patch>-seatrials-main (main past it), not [$stamps]"
fi

[ "$failed" = 0 ] && echo "fleet lock tests passed" || { echo "fleet lock tests failed"; exit 1; }
