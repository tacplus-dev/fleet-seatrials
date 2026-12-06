#!/usr/bin/env bash
# Copyright (c) 2026 Jody Scott
# SPDX-License-Identifier: Apache-2.0
#
# Generates the client (#113): `tacplus build` in DIR, a copy of client/, with
# each contract fleet.lock locks fetched at that lock's tag and commit, the
# contracts the fleet runs. client/tacplus.yaml names lines (name@MAJOR.MINOR,
# all tacplus allows there: never a patch), and tacplus resolves a line to its
# newest patch, whose tacplus floor may be past the fleet's compiler (coop
# v0.2.3 and llmproxy v0.2.6 need 2.7). So git serves each locked contract's
# registry URL from a mirror holding its locked tag alone (url.<mirror>.insteadOf,
# for this run only: GIT_CONFIG_*), and tacplus runs with a HOME of its own,
# whose proto cache holds no newer tag. A relock (#73) moves the client with it.
# A service the lock pins at its main release (releases.yaml, ci/relock-mains.sh)
# has no tag: its mirror holds the locked commit alone, tagged v<line>.0 for the
# line fleet.yaml states (the line client/tacplus.yaml names), so the line
# resolves to that commit and to nothing else. The tag is the mirror's only.
# Needs bash, git and yq; TACPLUS, the compiler (default: tacplus on PATH).
#
#   TACPLUS=bin/tacplus ci/client-generate.sh DIR
set -euo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
dir=${1:?usage: ci/client-generate.sh DIR}
TACPLUS=${TACPLUS:-$(command -v tacplus)}
work=$(mktemp -d)
trap 'chmod -R u+w "$work" 2>/dev/null; rm -rf "$work"' EXIT

n=${GIT_CONFIG_COUNT:-0}
while IFS=$'\t' read -r name contract version commit pinned; do
  if [ "$pinned" = true ]; then
    line=$(yq ".services[] | select(.name == \"$name\") | .version" "$here/fleet.yaml")
    [[ "$line" =~ ^[0-9]+\.[0-9]+$ ]] \
      || { echo "client-generate: $name is pinned at $version, but fleet.yaml states no line for it ('$line')" >&2; exit 1; }
    version=$line.0
  fi
  mirror=$work/mirrors/$name.git
  git init -q --bare "$mirror"
  git -C "$mirror" fetch -q --depth 1 "$contract" "$commit" \
    || { echo "client-generate: cannot fetch $name's contract $contract at $commit" >&2; exit 1; }
  git -C "$mirror" update-ref "refs/tags/v$version" "$commit"
  git -C "$mirror" update-ref refs/heads/main "$commit"
  git -C "$mirror" symbolic-ref HEAD refs/heads/main
  export "GIT_CONFIG_KEY_$n=url.file://$mirror.insteadOf" "GIT_CONFIG_VALUE_$n=$contract"
  n=$((n + 1))
done < <(yq '.services[] | [.name, .contract, .version, .contract_commit, .pinned // false] | @tsv' "$here/fleet.lock")
export GIT_CONFIG_COUNT=$n

# A HOME of its own for tacplus's proto cache (~/.tacplus/cache), the Go caches kept where they were.
if command -v go > /dev/null; then
  export GOPATH=${GOPATH:-$(go env GOPATH)} GOCACHE=${GOCACHE:-$(go env GOCACHE)} GOMODCACHE=${GOMODCACHE:-$(go env GOMODCACHE)}
fi
mkdir "$work/home"
# No CI job token: tacplus would send it to github.com as a GitLab credential (#14).
cd "$dir" && HOME=$work/home env -u CI_JOB_TOKEN "$TACPLUS" build
