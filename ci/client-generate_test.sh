#!/usr/bin/env bash
# Copyright (c) 2026 Jody Scott
# SPDX-License-Identifier: Apache-2.0
#
# Tests ci/client-generate.sh (#113): the client's tacplus build fetches each
# contract fleet.lock locks at that lock's tag and commit (a service pinned at
# its main release, at its commit, tagged its line's .0), and sees no newer
# patch of its line (coop v0.2.3 needs tacplus 2.7, past the fleet's compiler),
# with a tacplus cache of its own, the caller's git config kept, and the
# compiler's exit passed on. A stub tacplus stands in for the compiler: it
# clones each contract as tacplus does, by its registry URL. Needs bash, git
# (it reads the contracts from GitHub) and yq.
#
#   ci/client-generate_test.sh
set -uo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
failed=0
fail() { echo "FAIL $*"; failed=1; }
ok() { echo "ok   $*"; }
tmp=$(mktemp -d)
trap 'chmod -R u+w "$tmp" 2>/dev/null; rm -rf "$tmp"' EXIT

lock=$here/fleet.lock
# The stub: for each contract in $STUB_CONTRACTS, "name tags head" as a clone
# of its registry URL sees them; then the HOME it ran with, and the config
# the caller set.
cat > "$tmp/tacplus" <<'EOF'
#!/usr/bin/env bash
for c in $STUB_CONTRACTS; do
  d=$(mktemp -d)
  git clone -q "https://github.com/tacplus-dev/$c.git" "$d/c" 2>/dev/null || { echo "$c cannot-clone"; continue; }
  git -C "$d/c" fetch -q origin --tags
  echo "$c $(git -C "$d/c" tag -l | tr '\n' ',') $(git -C "$d/c" rev-parse HEAD)"
done
echo "home $HOME"
echo "caller $(git config --get test.caller)"
exit "${STUB_EXIT:-0}"
EOF
chmod +x "$tmp/tacplus"

mkdir -p "$tmp/client"
export STUB_CONTRACTS="coop llmproxy kernel"
if GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=test.caller GIT_CONFIG_VALUE_0=kept \
   TACPLUS=$tmp/tacplus "$here/ci/client-generate.sh" "$tmp/client" > "$tmp/out" 2>&1; then
  ok "ci/client-generate.sh runs tacplus build"
else
  fail "ci/client-generate.sh runs tacplus build:"; sed 's/^/  /' "$tmp/out"
fi
for c in $STUB_CONTRACTS; do
  version=$(yq ".services[] | select(.name == \"$c\") | .version" "$lock")
  commit=$(yq ".services[] | select(.name == \"$c\") | .contract_commit" "$lock")
  # A service pinned at its main release (releases.yaml) is served at its commit, tagged its fleet.yaml line's .0.
  if [ "$(yq ".services[] | select(.name == \"$c\") | .pinned // false" "$lock")" = true ]; then
    version=$(yq ".services[] | select(.name == \"$c\") | .version" "$here/fleet.yaml").0
  fi
  got=$(sed -n "s/^$c //p" "$tmp/out")
  [ "$got" = "v$version, $commit" ] && ok "$c's contract is fleet.lock's: v$version at $commit, no newer tag" \
    || fail "$c's contract is fleet.lock's (v$version, at $commit): got [$got]"
done
home=$(sed -n 's/^home //p' "$tmp/out")
[ -n "$home" ] && [ "$home" != "$HOME" ] && [ ! -e "$home" ] \
  && ok "tacplus runs with a HOME of its own (its proto cache), removed after" \
  || fail "tacplus runs with a HOME of its own (its proto cache), removed after: [$home]"
[ "$(sed -n 's/^caller //p' "$tmp/out")" = kept ] && ok "the caller's git config (GIT_CONFIG_*) is kept" \
  || fail "the caller's git config (GIT_CONFIG_*) is kept"

STUB_CONTRACTS= STUB_EXIT=3 TACPLUS=$tmp/tacplus "$here/ci/client-generate.sh" "$tmp/client" > /dev/null 2>&1
[ $? = 3 ] && ok "tacplus's failure is ci/client-generate.sh's" || fail "tacplus's failure is ci/client-generate.sh's"

[ "$failed" = 0 ] && echo "client-generate: all passed" || { echo "client-generate: failed"; exit 1; }
