#!/usr/bin/env bash
# Copyright (c) 2026 Jody Scott
# SPDX-License-Identifier: Apache-2.0
#
# Tests ci/relock-mains.sh against local service repositories and a stub
# tacplus (fleet build):
#   write   releases.yaml names every service of fleet.yaml at its main head,
#           in fleet.yaml's order, with no image, under a header saying it is
#           the relock's; tacplus is not run
#   (none)  the same, then `tacplus fleet build` in the fleet's directory,
#           which sees that releases.yaml; its failure is the relock's
#   a main head it cannot read fails it, naming the service, and leaves the
#   releases.yaml it had
# Needs bash, git and yq.
#
#   ci/relock-mains_test.sh
set -uo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

failures=0
fail() { echo "FAIL $1"; failures=$((failures + 1)); }
ok() { echo "ok   $1"; }
check() { if [ "$2" = "$3" ]; then ok "$1"; else fail "$1: got [$2], want [$3]"; fi; }
has() { if grep -qF -- "$3" <<<"$2"; then ok "$1"; else fail "$1: [$3] not in: $2"; fi; }

export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t

# Two services: alpha tagged, then main moves on; beta's main.
repos=$work/repos
for r in alpha beta; do
  git init -q -b main "$repos/$r.git"
  git -C "$repos/$r.git" commit -q --allow-empty -m "$r v0.1.0"
  git -C "$repos/$r.git" tag v0.1.0
done
git -C "$repos/alpha.git" commit -q --allow-empty -m "alpha on main"
alpha=$(git -C "$repos/alpha.git" rev-parse HEAD) beta=$(git -C "$repos/beta.git" rev-parse HEAD)

fleet=$work/fleet
mkdir -p "$fleet"
cat > "$fleet/fleet.yaml" <<EOF
registries: [https://example.invalid/registry.git]
tacplus: "2.8"
images: source
services:
  - name: alpha
    version: "0.1"
    repo: file://$repos/alpha.git
  - name: beta
    version: "0.1"
    repo: file://$repos/beta.git
EOF
# The stub: where it ran, its arguments and the releases.yaml it saw.
cat > "$work/tacplus" <<'EOF'
#!/usr/bin/env bash
{ echo "cwd $PWD"; echo "args $*"; cat releases.yaml; } > "$STUB_OUT"
exit "${STUB_EXIT:-0}"
EOF
chmod +x "$work/tacplus"
export FLEET_DIR=$fleet TACPLUS=$work/tacplus STUB_OUT=$work/stub.out

out=$("$here/ci/relock-mains.sh" write 2>&1)
check "write succeeds" "$?" 0
check "write runs no tacplus" "$([ -e "$STUB_OUT" ] && echo ran || echo none)" none
check "releases.yaml names every service at its main head, in order, with no image" \
  "$(yq '.releases[] | .name + " " + .commit + " " + (.image // "-")' "$fleet/releases.yaml")" \
  "alpha $alpha -
beta $beta -"
has "releases.yaml says it is the relock's" "$(cat "$fleet/releases.yaml")" "Written by ci/relock-mains.sh, not by hand"
has "write says each head" "$out" "alpha: main ${alpha:0:12}"

git -C "$repos/beta.git" commit -q --allow-empty -m "beta on main"
beta=$(git -C "$repos/beta.git" rev-parse HEAD)
out=$("$here/ci/relock-mains.sh" 2>&1)
check "the relock succeeds" "$?" 0
check "it takes main's new head" "$(yq '.releases[1].commit' "$fleet/releases.yaml")" "$beta"
check "tacplus fleet build runs in the fleet's directory" "$(sed -n 's/^cwd //p' "$STUB_OUT")" "$fleet"
check "it runs tacplus fleet build" "$(sed -n 's/^args //p' "$STUB_OUT")" "fleet build"
has "tacplus sees the new releases.yaml" "$(cat "$STUB_OUT")" "commit: $beta"

STUB_EXIT=1 "$here/ci/relock-mains.sh" > "$work/out" 2>&1
check "a refused fleet build fails the relock" "$?" 1
has "it says the build refused the mains" "$(cat "$work/out")" "tacplus fleet build refused the mains"

before=$(cat "$fleet/releases.yaml")
rm -f "$STUB_OUT"
sed -i "s|file://$repos/beta.git|file://$repos/missing.git|" "$fleet/fleet.yaml"
"$here/ci/relock-mains.sh" > "$work/out" 2>&1
check "an unreadable main head fails the relock" "$?" 1
has "it names the service" "$(cat "$work/out")" "cannot read beta's main head"
check "the releases.yaml it had is left" "$(cat "$fleet/releases.yaml")" "$before"
check "no tacplus runs" "$([ -e "$STUB_OUT" ] && echo ran || echo none)" none
check "no temporary file is left" "$(ls "$fleet")" "fleet.yaml
releases.yaml"

"$here/ci/relock-mains.sh" bogus > /dev/null 2>&1
check "an unknown command is a usage error" "$?" 2

# The operator image and its kernel-side contract must always use the same source.
mkdir "$fleet/images"
echo "operator_commit: $alpha" > "$fleet/images/pins.yaml"
sed -i 's/name: beta/name: operator/' "$fleet/fleet.yaml"
"$here/ci/relock-mains.sh" write > "$work/out" 2>&1
check "operator uses its pinned image source without consulting the repository" "$?" 0
check "operator contract commit matches the pin" "$(yq '.releases[] | select(.name == "operator") | .commit' "$fleet/releases.yaml")" "$alpha"

[ "$failures" = 0 ] && echo "relock-mains: all passed" || { echo "relock-mains: $failures failed"; exit 1; }
