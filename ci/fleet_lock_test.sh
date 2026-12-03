#!/usr/bin/env bash
# Copyright (c) 2026 Jody Scott
# SPDX-License-Identifier: Apache-2.0
#
# Tests the fleet's lock against its manifest (#1): the fleet builds its own
# images from source (`images: source`, tacplus#950), so fleet.lock records
# every fleet.yaml service in its stated line, at its release tag's commit
# (what images/build.sh builds), with no image; and the compiler pinned in
# images/pins.yaml is the stamp ci/tools.sh and images/tacplus-build.cloudbuild.yaml
# give it, a release of fleet.yaml's line. Every locked commit carries what
# images/build.sh builds its image from, its tacplus.yaml and its Dockerfile:
# redo v0.1.5 had none, and the first deploy's images job failed on it (#68).
# Every locked image's launcher probes a port it can read, or the release is
# named in probe_known with the issue its fix waits on: eventbus v0.1.4 and
# llmproxy v0.2.5 crash-loop on seatrials, their launcher killing them (#131).
# Needs bash, git (it reads the tags and the commits from GitHub) and yq.
#
#   ci/fleet_lock_test.sh
set -uo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
failed=0
fail() { echo "FAIL $*"; failed=1; }
ok() { echo "ok   $*"; }
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

manifest="$here/fleet.yaml" lock="$here/fleet.lock"
# tag_commit REPO TAG: the commit TAG names (an annotated tag peeled).
tag_commit() {
  git ls-remote "$1" "refs/tags/$2" "refs/tags/$2^{}" 2>/dev/null \
    | awk '{ c[$2] = $1 } END { print (c[t "^{}"] != "" ? c[t "^{}"] : c[t]) }' t="refs/tags/$2"
}
# probe_unreadable < DOCKERFILE: whether the image's launcher probes a port it cannot read (#131). A
# launcher release (tacplus-dev/launcher v0.1.0 on, launcher#7) probes in plaintext unless HEALTH_CA
# is set, so an image that takes one and points HEALTH_PORT at the TLS port 8443 without HEALTH_CA
# fails every probe and is killed every HEALTH_TIMEOUT (eventbus#46, redo#23). An image that copies
# the fleet's launcher from beside its Dockerfile (images/service.cloudbuild.yaml) is not this case.
probe_unreadable() {
  local df port
  df=$(cat)
  grep -q 'github.com/tacplus-dev/launcher/releases/download' <<<"$df" || return 1
  grep -Eq '^[[:space:]]*ENV[[:space:]].*\bHEALTH_CA[= ]' <<<"$df" && return 1
  port=$(grep -E '^[[:space:]]*ENV[[:space:]]' <<<"$df" | grep -oE '\bHEALTH_PORT[= ]"?[0-9]+' | tail -n 1 | grep -oE '[0-9]+$')
  [ "$port" = 8443 ]
}
# The locked releases known to have it, each with the issue its fix waits on: their pods crash-loop
# until the relock that takes the fix, which drops the line here (#131).
probe_known="eventbus 0.1.4 tacplus-dev/eventbus#62
llmproxy 0.2.5 tacplus-dev/llmproxy#113"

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

while read -r name stated; do
  version=$(yq ".services[] | select(.name == \"$name\") | .version" "$lock")
  repo=$(yq ".services[] | select(.name == \"$name\") | .repo" "$lock")
  commit=$(yq ".services[] | select(.name == \"$name\") | .commit" "$lock")
  image=$(yq ".services[] | select(.name == \"$name\") | .image // \"\"" "$lock")
  [[ "$version" == "$stated".* ]] || { fail "$name: locked $version, not in its line $stated"; continue; }
  [ -z "$image" ] || fail "$name: locked with the image $image, under images: source"
  tagged=$(tag_commit "$repo" "v$version")
  [ -n "$tagged" ] && [ "$tagged" = "$commit" ] && ok "$name: v$version at its tag's commit ${commit:0:12}" \
    || fail "$name: locked at '$commit', v$version of $repo is '$tagged'"
  # What images/build.sh builds the image from: the service's tacplus.yaml and its Dockerfile.
  dir=$tmp/$name
  if git init -q "$dir" && git -C "$dir" fetch -q --depth 1 "$repo" "$commit" 2>/dev/null; then
    missing=""
    for f in tacplus.yaml Dockerfile; do
      git -C "$dir" cat-file -e "FETCH_HEAD:$f" 2>/dev/null || missing="$missing $f"
    done
    [ -z "$missing" ] && ok "$name: v$version has its tacplus.yaml and Dockerfile" \
      || fail "$name: v$version (${commit:0:12}) has no$missing: images/build.sh cannot build its image"
    known=$(awk -v n="$name" -v v="$version" '$1 == n && $2 == v { print $3 }' <<<"$probe_known")
    if git -C "$dir" show FETCH_HEAD:Dockerfile 2>/dev/null | probe_unreadable; then
      what="v$version's launcher probes TLS 8443 in plaintext (no HEALTH_CA) and kills it every HEALTH_TIMEOUT"
      [ -n "$known" ] && echo "known $name: $what ($known)" || fail "$name: $what"
    else
      [ -z "$known" ] && ok "$name: v$version's launcher probes a port it can read" \
        || fail "$name: v$version's launcher probe reads its port: drop it from probe_known ($known)"
    fi
  else
    fail "$name: cannot fetch $repo at $commit"
  fi
done < <(yq '.services[] | .name + " " + .version' "$manifest")
while read -r name version issue; do
  [ -n "$name" ] || continue
  [ "$(yq ".services[] | select(.name == \"$name\") | .version" "$lock")" = "$version" ] \
    || fail "probe_known names $name $version ($issue), which fleet.lock no longer locks: drop it"
done <<<"$probe_known"

pinned=$(sed -n 's/^tacplus_commit: *//p' "$here/images/pins.yaml")
stamps=$(grep -ho 'v[0-9][0-9.]*-seatrials' "$here/ci/tools.sh" "$here/images/tacplus-build.cloudbuild.yaml" | sort -u)
if [ "$(wc -l <<<"$stamps")" = 1 ] && [[ "$stamps" == "v$line".* ]]; then
  release=${stamps%-seatrials}
  tagged=$(tag_commit https://github.com/tacplus-dev/tacplus.git "$release")
  [ "$tagged" = "$pinned" ] && ok "the compiler is tacplus $release, stamped $stamps" \
    || fail "images/pins.yaml's tacplus_commit '$pinned' is tacplus $release ('$tagged'), the stamp $stamps"
else
  fail "ci/tools.sh and images/tacplus-build.cloudbuild.yaml stamp one release of tacplus $line, not [$(echo $stamps)]"
fi

[ "$failed" = 0 ] && echo "fleet lock tests passed" || { echo "fleet lock tests failed"; exit 1; }
