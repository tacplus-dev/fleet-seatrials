#!/usr/bin/env bash
# Copyright (c) 2026 Jody Scott
# SPDX-License-Identifier: Apache-2.0
#
# Relocks the fleet at the services' mains (tacplus-dev/roadmap
# decisions/release-cycle-2026-12-01.md, rules 1, 5, 6): releases.yaml, beside
# fleet.yaml, names each service at its main head except the separately built
# operator, whose contract must match images/pins.yaml's operator_commit,
# with no image, since the fleet builds every image itself from the locked
# commit (images: source; tacplus-dev/tacplus's pkg/fleet takes an entry with
# no image there). Then `tacplus fleet build` locks them: fleet.lock and
# build/proto, read at those commits. fleet.yaml keeps each service's line, the
# floor a dependent's is checked against. The compiler is images/pins.yaml's,
# moved by hand with its stamp (ci/fleet_lock_test.sh).
#
# After it, as for any relock (README, To relock): deploy/build-operator.sh,
# `generate` against deploy/bootstrap, and commit releases.yaml, fleet.lock,
# build/proto and any rewritten deploy/bootstrap/services/*.yaml.
#
#   TACPLUS=bin/tacplus GH_TOKEN=... ci/relock-mains.sh           # write releases.yaml and lock it
#   ci/relock-mains.sh write                                        # write releases.yaml only
#
#   TACPLUS     the compiler (default bin/tacplus, ci/tools.sh's)
#   FLEET_DIR   the fleet's directory (default this repository's root)
# Needs bash, git and yq; GH_TOKEN for the private registry the fleet build reads.
set -euo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
fleet=${FLEET_DIR:-$here}
die() { echo "relock-mains: $*" >&2; exit 1; }

write() {
  local name repo head services out=$fleet/releases.yaml.tmp
  services=$(yq '.services[] | [.name, .repo] | @tsv' "$fleet/fleet.yaml") && [ -n "$services" ] ||
    die "cannot read the services of $fleet/fleet.yaml"
  { echo "# Copyright (c) 2026 Jody Scott"
    echo "# SPDX-License-Identifier: Apache-2.0"
    echo "#"
    echo "# The main release every service of fleet.yaml runs: its repository's main head when the"
    echo "# fleet last relocked. Written by ci/relock-mains.sh, not by hand; relock to move it."
    echo "# No image: the fleet builds every image from the commit (images: source)."
    echo "releases:"
  } > "$out"
  while IFS=$'\t' read -r name repo; do
    if [ "$name" = operator ]; then
      head=$(yq '.operator_commit' "$fleet/images/pins.yaml") || head=""
      [[ "$head" =~ ^[0-9a-f]{40}$ ]] || { rm -f "$out"; die "invalid images/pins.yaml operator_commit"; }
    else
      head=$(git -c credential.helper= ls-remote "$repo" refs/heads/main | awk '{ print $1 }') || head=""
    fi
    [[ "$head" =~ ^[0-9a-f]{40}$ ]] || { rm -f "$out"; die "cannot read $name's main head ($repo)"; }
    printf '  - name: %s\n    commit: %s\n' "$name" "$head" >> "$out"
    echo "$name: main ${head:0:12}"
  done <<< "$services"
  mv "$out" "$fleet/releases.yaml"
}

lock() {
  local tacplus=${TACPLUS:-$here/bin/tacplus}
  [ -x "$tacplus" ] || die "no tacplus at $tacplus: ci/tools.sh builds it, or set TACPLUS"
  ( cd "$fleet" && "$tacplus" fleet build ) || die "tacplus fleet build refused the mains (above)"
}

case "${1:-}" in
  "") write; lock ;;
  write) write ;;
  *) echo "usage: ci/relock-mains.sh [write]" >&2; exit 2 ;;
esac
