#!/usr/bin/env bash
# Copyright (c) 2026 Jody Scott
# SPDX-License-Identifier: Apache-2.0
#
# Dev rolls to each green main release, never back (#82; tacplus-dev/roadmap
# decisions/agentic-dev-flow-2026-11-25.md, step 8, item 12, D4). The release
# build publishes each repository's main release by digest and records it in
# tacplus-dev/build's generic package release-<repo>, version main, file
# record (tacplus-dev/looper#252; its README, Release builds by branch):
#
#   repo <repo>
#   branch main
#   commit <40 hex>
#   image <registry>/<repo>:main-<commit, 12 hex>@sha256:<64 hex>
#   tacplus <40 hex> <image by digest>    the tacplus it was built with (tacplus-dev/looper#262)
#   run <the pipeline>
#   at <UTC time>
#
# A set is one line a service: `<service> <commit> <version>`, the version a
# tag's (0.1.7) or a main release's (main-<12 hex>). The deployed set is the
# one the last apply recorded, in the ConfigMap seatrials-releases of the
# platform namespace (data key `set`).
#
#   ci/releases.sh set        # the set this checkout applies: fleet.lock's services
#   ci/releases.sh deployed   # the deployed set; nothing before the first apply
#   ci/releases.sh plan       # every service's main release record read and checked, releases.yaml written (the releases job)
#   ci/releases.sh lock       # the fleet relocked at those releases, as a patch, RELEASES_PATCH (the releases job)
#   ci/releases.sh use PATCH  # that relock applied to this checkout (every job that builds or renders)
#   ci/releases.sh guard      # refuses unless `set` is no older than `deployed`, every service (apply)
#   ci/releases.sh record     # `set` as the deployed set (apply, once applied)
#   ci/releases.sh heads      # the heads run's (#112, ci/heads.sh): `tacplus <commit>`, tacplus's main
#                             # release, then `<service> <commit> <image>` a line, its main release, or
#                             # `<service> - -` when it has none; fails on a record it cannot read or that
#                             # is malformed, and when tacplus has none. Nothing deployed is read.
#
# The heads run (FLEET_HEADS=1, #112) deploys every service's main release
# together, as a trial, not a set the lock rolls to: plan, guard and record
# leave the deployed set alone, saying so, so the next deploy of the lock
# puts dev back where its set says, unrefused.
#
# Forward only, by ancestry, never by time: a main release rolls when the
# deployed one is it or its ancestor, never when it is behind or diverged; a
# tag never after a lower tag nor after a main release; leaving a tag for a
# main release is the move #82 makes. `plan` fails, and so holds the whole
# fleet where it is, on any record it cannot read, that is malformed, names
# an image other than its commit's by digest, or is behind the deployed
# release; and (D4, consumers checked against tacplus's release before deploy,
# not in tacplus's merge path) on a record built with another tacplus than
# tacplus's own main release, whose record is read for its commit alone: it
# has no image. A service with no main release yet stays on its tag, unless a
# main release of it is deployed: that would be a step back, and it holds.
#
# `plan` names the releases to roll to in releases.yaml, beside fleet.yaml, as
# `tacplus fleet build` reads it (tacplus-dev/tacplus#981, from tacplus 2.8).
# `lock` then runs `tacplus fleet build`: each release is locked at its commit,
# its contracts, depends and build/proto read there, its image the record's by
# digest (`pinned: true`); swapping only the image would run main's code
# against its tag's contracts. Every other service stays at the commit
# fleet.lock holds. It checks the new lock (ci/fleet_lock_test.sh: each pinned
# service at its record) and builds every Go service at its locked commit
# against the fleet's compiler (ci/closure_test.sh, D4), and writes what the
# relock changed as one patch, RELEASES_PATCH: every later job applies that
# patch (`use`), never reads a record, so a record that moves while the
# pipeline runs cannot split diff from apply. A compiler that cannot lock a
# main release (images/pins.yaml's tacplus_commit without tacplus#981) rolls
# nothing and says so: dev stays on its tags. A relock that fails holds the
# fleet.
#
# The records are read with the job's own token (CI_JOB_TOKEN; tacplus-dev/build
# admits this project, tacplus-dev/looper#262), in a header file, never on a
# command line. Ancestry is read from the services' public repositories.
#
#   RELEASE_RECORDS   the generic packages of tacplus-dev/build (default: tacplus-dev/build, by its path)
#   RELEASE_REGISTRY  where the release images are (default us-central1-docker.pkg.dev/tacplus-ci/releases,
#                     tacplus-dev/cloud#115 and #120)
#   RELEASES_PATCH    where `lock` writes the relock (default releases.patch, beside fleet.yaml)
#   TACPLUS_REPO      tacplus's repository, where `lock` reads whether the fleet's compiler has tacplus#981
#   TACPLUS_RELEASES_YAML_SINCE  that commit (default 824392a3, tacplus#981's)
set -euo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
records=${RELEASE_RECORDS:-${CI_API_V4_URL:-https://gitlab.com/api/v4}/projects/tacplus-dev%2Fbuild/packages/generic}
registry=${RELEASE_REGISTRY:-us-central1-docker.pkg.dev/tacplus-ci/releases}
patch_out=${RELEASES_PATCH:-$here/releases.patch}
tacplus_repo=${TACPLUS_REPO:-https://github.com/tacplus-dev/tacplus.git}
# The tacplus commit that taught `tacplus fleet build` releases.yaml (tacplus-dev/tacplus#981; v2.8.0 has it).
releases_yaml_since=${TACPLUS_RELEASES_YAML_SINCE:-824392a3c0ef8acbad57bf02848942f7b448d613}
configmap=seatrials-releases
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

usage() { echo "usage: ci/releases.sh set | deployed | plan | lock | use PATCH | guard | record | heads" >&2; exit 2; }

# lock_services: "<service> <repo> <commit> <version>" a line, fleet.lock's services in order.
lock_services() {
  yq -r '.services[] | [.name, .repo, .commit, .version] | join(" ")' "$here/fleet.lock"
}
set_of_lock() { lock_services | awk '{ print $1, $3, $4 }'; }
namespace() { "$here/deploy/namespaces.sh" platform; }

deployed() {
  local ns
  ns=$(namespace)
  kubectl get configmap "$configmap" -n "$ns" --ignore-not-found -o jsonpath='{.data.set}' ||
    { echo "cannot read the deployed set (the ConfigMap $configmap in $ns)" >&2; return 1; }
}

# repo_name URL: the repository's name, the record's: pigeon for .../pigeon.git.
repo_name() { local r=${1%/}; r=${r##*/}; echo "${r%.git}"; }

# ancestor REPO OLD NEW: 0 when OLD is NEW or an ancestor of it; 1 when not;
# 2 when it cannot read their histories (a commit it cannot fetch).
ancestor() {
  local g
  [ "$2" != "$3" ] || return 0
  g=$(mktemp -d "$tmp/git.XXXXXX")
  git init -q "$g" &&
    git -C "$g" -c credential.helper= fetch -q --filter=tree:0 "$1" "$2" "$3" 2>/dev/null || return 2
  git -C "$g" merge-base --is-ancestor "$2" "$3" && return 0
  return 1
}

# forward SERVICE REPO OLD-COMMIT OLD-VERSION NEW-COMMIT NEW-VERSION: 0 when
# the new may follow the old (none deployed, the same, or newer); otherwise
# says why on stderr and returns 1.
forward() {
  local s=$1 repo=$2 oc=$3 ov=$4 nc=$5 nv=$6 rc
  [ -n "$oc" ] && [ "$oc" != "$nc" ] || return 0
  case "$ov:$nv" in
    main-*:main-*)
      rc=0; ancestor "$repo" "$oc" "$nc" || rc=$?
      case $rc in
        0) return 0 ;;
        1) echo "$s: refused: $nv is behind or diverged from $ov, deployed: never back to an older release" >&2 ;;
        *) echo "$s: refused: cannot read whether $ov, deployed, is an ancestor of $nv ($repo)" >&2 ;;
      esac
      return 1 ;;
    main-*:*) echo "$s: refused: v$nv after $ov, deployed: never back from a main release to a tag" >&2; return 1 ;;
    *:main-*) return 0 ;;
    *)
      if [ "$ov" != "$nv" ] && [ "$(printf '%s\n%s\n' "$ov" "$nv" | sort -V | tail -n1)" = "$nv" ]; then return 0; fi
      echo "$s: refused: v$nv is older than v$ov, deployed (or the same version at another commit)" >&2
      return 1 ;;
  esac
}

# fetch REPO OUT: the record of REPO's main release into OUT. 0 when read; 1
# when there is none (404); 2 when it cannot be read, saying why.
fetch() {
  local url=$records/release-$1/main/record code
  if [ -n "${CI_JOB_TOKEN:-}" ]; then
    ( umask 077; printf 'JOB-TOKEN: %s\n' "$CI_JOB_TOKEN" > "$tmp/auth" )
  else
    : > "$tmp/auth"
  fi
  code=$(curl -sS -o "$2" -w '%{http_code}' -H @"$tmp/auth" "$url" 2>"$tmp/curl-err") || code=${code:-none}
  rm -f "$tmp/auth"
  case "$code" in
    200) return 0 ;;
    404) return 1 ;;
    *) echo "release-$1/main/record: HTTP $code $(head -c 300 "$2" "$tmp/curl-err" 2>/dev/null | tr '\n' ' ')" >&2; return 2 ;;
  esac
}

# field FILE KEY: the value of a record's line KEY; fails, saying why, when it
# has none or more than one.
field() {
  local n
  n=$(grep -c "^$2 " "$1" || true)
  [ "$n" = 1 ] || { if [ "$n" = 0 ]; then echo "no $2 line" >&2; else echo "two $2 lines" >&2; fi; return 1; }
  sed -n "s/^$2 //p" "$1"
}

# check_commit REPO FILE: the record's commit, when it is REPO's main release;
# fails, saying why. D4 reads tacplus's record with it alone: tacplus is the
# compiler, its release is a commit with no image (tacplus-dev/looper#302).
check_commit() {
  local r=$1 f=$2 v commit
  v=$(field "$f" repo) || return 1
  [ "$v" = "$r" ] || { echo "repo is $v, not $r" >&2; return 1; }
  v=$(field "$f" branch) || return 1
  [ "$v" = main ] || { echo "branch is $v, not main" >&2; return 1; }
  commit=$(field "$f" commit) || return 1
  [[ "$commit" =~ ^[0-9a-f]{40}$ ]] || { echo "commit is $commit, not 40 hex" >&2; return 1; }
  echo "$commit"
}

# check_record REPO FILE: the record's commit, when it is REPO's main release
# by digest; fails, saying why.
check_record() {
  local r=$1 f=$2 commit image
  commit=$(check_commit "$r" "$f") || return 1
  image=$(field "$f" image) || return 1
  [[ "$image" =~ ^"$registry/$r:main-${commit:0:12}"@sha256:[0-9a-f]{64}$ ]] ||
    { echo "image $image is not $registry/$r:main-${commit:0:12}@sha256:<64 hex>" >&2; return 1; }
  echo "$commit"
}

plan() {
  local dep s repo commit version oc ov r rc commit_new held=0 candidates=() tacplus="" built why
  dep=$(deployed) || { echo "dev stays where it is: nothing new deploys" >&2; return 1; }
  while read -r s repo commit version; do
    r=$(repo_name "$repo")
    rc=0; fetch "$r" "$tmp/record-$s" || rc=$?
    case $rc in
      1) oc="" ov=""
         read -r _ oc ov < <(awk -v s="$s" '$1 == s' <<<"$dep") || true
         forward "$s" "$repo" "$oc" "$ov" "$commit" "$version" || { held=1; continue; }
         echo "$s: no main release (release-$r/main/record): stays on v$version"; continue ;;
      2) echo "$s: refused: the record cannot be read" >&2; held=1; continue ;;
    esac
    commit_new=$(check_record "$r" "$tmp/record-$s" 2>"$tmp/why") ||
      { echo "$s: refused: release-$r/main/record: $(cat "$tmp/why")" >&2; held=1; continue; }
    oc="" ov=""
    read -r _ oc ov < <(awk -v s="$s" '$1 == s' <<<"$dep") || true
    forward "$s" "$repo" "$oc" "$ov" "$commit_new" "main-${commit_new:0:12}" || { held=1; continue; }
    candidates+=("$s")
  done < <(lock_services)

  # D4: each release about to roll was built with tacplus's own main release.
  if [ ${#candidates[@]} -gt 0 ]; then
    rc=0; fetch tacplus "$tmp/record-tacplus" || rc=$?
    case $rc in
      0) tacplus=$(check_commit tacplus "$tmp/record-tacplus" 2>"$tmp/why") ||
           { echo "refused: release-tacplus/main/record: $(cat "$tmp/why")" >&2; held=1; } ;;
      1) echo "refused: release-tacplus/main/record: no main release of tacplus to check the releases against (D4)" >&2; held=1 ;;
      *) echo "refused: release-tacplus/main/record cannot be read (D4)" >&2; held=1 ;;
    esac
    for s in "${candidates[@]}"; do
      r=$(repo_name "$(lock_services | awk -v s="$s" '$1 == s { print $2 }')")
      commit_new=$(field "$tmp/record-$s" commit)
      if ! built=$(field "$tmp/record-$s" tacplus 2>"$tmp/why"); then
        why=$(cat "$tmp/why")
        if [ "$why" = "no tacplus line" ]; then
          echo "$s: main-${commit_new:0:12}: its record names no tacplus, so it is not checked against tacplus's release (tacplus-dev/looper#262)"
        else
          echo "$s: refused: release-$r/main/record: $why" >&2; held=1
        fi
      elif [ -n "$tacplus" ] && [ "${built%% *}" != "$tacplus" ]; then
        echo "$s: refused: main-${commit_new:0:12} was built with tacplus ${built:0:12}, not tacplus's main release ${tacplus:0:12} (D4)" >&2; held=1
      elif [ -n "$tacplus" ]; then
        echo "$s: main-${commit_new:0:12} built with tacplus ${tacplus:0:12}, tacplus's main release"
      fi
    done
  fi

  if [ "$held" = 1 ]; then
    echo "dev stays where it is: nothing new deploys until every record above is read, well formed and no older than what is deployed" >&2
    return 1
  fi
  rm -f "$here/releases.yaml"
  if [ ${#candidates[@]} -gt 0 ]; then
    { echo "# Written by ci/releases.sh plan from the main release records (#82): regenerate, do not edit."
      echo "releases:"
      for s in "${candidates[@]}"; do
        printf '  - name: %s\n    commit: %s\n    image: %s\n' "$s" "$(field "$tmp/record-$s" commit)" "$(field "$tmp/record-$s" image)"
      done; } > "$here/releases.yaml"
    for s in "${candidates[@]}"; do
      echo "$s: main-$(field "$tmp/record-$s" commit | cut -c1-12), $(field "$tmp/record-$s" image): rolls (releases.yaml)"
    done
  fi
  echo "the main releases are checked"
}

# compiler_locks_releases: 0 when the fleet's compiler (images/pins.yaml's
# tacplus_commit) has tacplus-dev/tacplus#981, so `tacplus fleet build` reads
# releases.yaml; 1 when it has not; 2 when it cannot tell.
compiler_locks_releases() {
  local c
  c=$(sed -n 's/^tacplus_commit: *//p' "$here/images/pins.yaml")
  [[ "$c" =~ ^[0-9a-f]{40}$ ]] || { echo "images/pins.yaml has no tacplus_commit" >&2; return 2; }
  ancestor "$tacplus_repo" "$releases_yaml_since" "$c"
}

# lock: the fleet relocked at releases.yaml's releases, checked, and what that
# changed written to RELEASES_PATCH (empty when nothing rolls).
lock() {
  local rc name commit image got
  : > "$patch_out"
  if [ ! -s "$here/releases.yaml" ]; then
    echo "no main release to roll to: dev deploys fleet.lock as it is"; return 0
  fi
  rc=0; compiler_locks_releases || rc=$?
  case $rc in
    0) ;;
    1) echo "the fleet's tacplus ($(sed -n 's/^tacplus_commit: *//p' "$here/images/pins.yaml" | cut -c1-12), images/pins.yaml) cannot lock a main release (tacplus-dev/tacplus#981, from tacplus 2.8): nothing rolls, dev stays on its tags"
       rm -f "$here/releases.yaml"; return 0 ;;
    *) echo "refused: cannot read whether the fleet's tacplus can lock a main release ($tacplus_repo): dev stays where it is" >&2; return 1 ;;
  esac
  git -C "$here" show HEAD:fleet.lock > "$tmp/fleet.lock.committed" ||
    { echo "refused: no committed fleet.lock to relock from" >&2; return 1; }
  (cd "$here" && env -u CI_JOB_TOKEN tacplus fleet build) ||
    { echo "refused: tacplus fleet build cannot lock the main releases: dev stays where it is" >&2; return 1; }
  rc=0
  while read -r name commit image; do
    got=$(yq -r ".services[] | select(.name == \"$name\") | [.pinned, .commit, .image] | join(\" \")" "$here/fleet.lock")
    [ "$got" = "true $commit $image" ] ||
      { echo "$name: refused: fleet.lock holds [$got], not its release, pinned at $commit, $image" >&2; rc=1; }
  done < <(yq -r '.releases[] | [.name, .commit, .image] | join(" ")' "$here/releases.yaml")
  # Every service releases.yaml does not name stays where main's fleet.lock holds it.
  while read -r name commit; do
    yq -e ".releases[] | select(.name == \"$name\")" "$here/releases.yaml" >/dev/null 2>&1 && continue
    got=$(yq -r ".services[] | select(.name == \"$name\") | .commit" "$here/fleet.lock")
    [ "$got" = "$commit" ] ||
      { echo "$name: refused: the relock moved it to ${got:0:12}, not fleet.lock's ${commit:0:12}: relock main first" >&2; rc=1; }
  done < <(yq -r '.services[] | [.name, .commit] | join(" ")' "$tmp/fleet.lock.committed")
  [ "$rc" = 0 ] || { echo "dev stays where it is: the relock is not the releases'" >&2; return 1; }
  "$here/ci/fleet_lock_test.sh" && "$here/ci/closure_test.sh" ||
    { echo "dev stays where it is: the relocked fleet fails its checks above" >&2; return 1; }
  git -C "$here" add -A &&
    git -C "$here" diff --cached --binary > "$tmp/patch" && mv "$tmp/patch" "$patch_out" ||
    { echo "refused: cannot write the relock" >&2; return 1; }
  echo "the fleet is relocked at its main releases: $(yq -r '[.releases[].name] | join(", ")' "$here/releases.yaml")"
}

# use PATCH: the relock `lock` wrote, applied to this checkout; nothing when
# it is empty. A missing one refuses: every job that builds or renders waits
# for the releases job's.
use() {
  local p=${1:-}
  [ -n "$p" ] && [ -f "$p" ] || { echo "refused: no relock from the releases job (${p:-none given})" >&2; return 1; }
  if [ ! -s "$p" ]; then echo "fleet.lock as it is: no main release rolls"; return 0; fi
  git -C "$here" apply --index "$p" || { echo "refused: the relock does not apply to this checkout" >&2; return 1; }
  echo "fleet.lock at the main releases: $(yq -r '[.services[] | select(.pinned) | .name + " " + .version] | join(", ")' "$here/fleet.lock")"
}

guard() {
  local dep s repo commit version oc ov refused=0
  dep=$(deployed) || { echo "refused: the deployed set cannot be read, so nothing is applied" >&2; return 1; }
  while read -r s repo commit version; do
    oc="" ov=""
    read -r _ oc ov < <(awk -v s="$s" '$1 == s' <<<"$dep") || true
    forward "$s" "$repo" "$oc" "$ov" "$commit" "$version" || refused=1
  done < <(lock_services)
  [ "$refused" = 0 ] || { echo "refused: this set is older than the one deployed; nothing is applied" >&2; return 1; }
  echo "the set is no older than the one deployed"
}

heads() {
  local s repo commit version r rc failed=0
  rc=0; fetch tacplus "$tmp/record-tacplus" || rc=$?
  case $rc in
    0) commit=$(check_commit tacplus "$tmp/record-tacplus" 2>"$tmp/why") ||
         { echo "release-tacplus/main/record: $(cat "$tmp/why")" >&2; failed=1; } ;;
    1) echo "release-tacplus/main/record: no main release of tacplus to build the heads against" >&2; failed=1 ;;
    *) failed=1 ;;
  esac
  [ "$failed" = 1 ] || echo "tacplus $commit"
  while read -r s repo commit version; do
    r=$(repo_name "$repo")
    rc=0; fetch "$r" "$tmp/record-$s" || rc=$?
    case $rc in
      0) commit=$(check_record "$r" "$tmp/record-$s" 2>"$tmp/why") ||
           { echo "$s: release-$r/main/record: $(cat "$tmp/why")" >&2; failed=1; continue; }
         echo "$s $commit $(field "$tmp/record-$s" image)" ;;
      1) echo "$s - -" ;;
      *) echo "$s: release-$r/main/record cannot be read" >&2; failed=1 ;;
    esac
  done < <(lock_services)
  [ "$failed" = 0 ] || { echo "the heads cannot be read: every record above must be read and well formed" >&2; return 1; }
}

# heads_run COMMAND: 0, saying so, when this is the heads run, which leaves the deployed set alone.
heads_run() {
  [ "${FLEET_HEADS:-}" = 1 ] || return 1
  echo "the heads run (#112): $1"
}

record() {
  local ns
  ns=$(namespace)
  set_of_lock > "$tmp/set"
  kubectl create configmap "$configmap" -n "$ns" --from-file=set="$tmp/set" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  echo "the deployed set is recorded in the ConfigMap $configmap ($ns)"
}

case "${1:-}" in
  set) set_of_lock ;;
  deployed) deployed ;;
  plan) heads_run "the main releases are its heads, read by ci/heads.sh, not rolled to" || plan ;;
  lock) lock ;;
  use) use "${2:-}" ;;
  guard) heads_run "its set is a trial, not checked against the deployed one" || guard ;;
  record) heads_run "its set is a trial, not recorded: the next deploy of the lock puts dev back" || record ;;
  heads) heads ;;
  *) usage ;;
esac
