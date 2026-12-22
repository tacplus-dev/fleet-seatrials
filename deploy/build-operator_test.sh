#!/usr/bin/env bash
# Copyright (c) 2026 Jody Scott
# SPDX-License-Identifier: Apache-2.0
#
# Tests deploy/build-operator.sh with stubs for git, tacplus and go: the fresh
# installer embeds the same generated registry as the operator, so both must be
# built from one source tree, after it is generated against this fleet's protos.
# An installer built from the operator repository alone does not know this
# fleet's services (tacplus-dev/operator#98). Needs bash.
#
#   deploy/build-operator_test.sh
set -uo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
failures=0
check() { # WHAT GOT WANT
  if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1"; printf '  got:  %s\n  want: %s\n' "$2" "$3"; failures=$((failures + 1)); fi
}

commit=$(sed -n 's/^operator_commit: *//p' "$here/images/pins.yaml")
tree=$work/tree
mkdir -p "$tree/deploy" "$tree/images" "$tree/build/proto/services" "$work/bin"
cp "$here/deploy/build-operator.sh" "$tree/deploy/"
cp "$here/images/pins.yaml" "$tree/images/"
cp "$here/fleet.lock" "$tree/"
echo fleet > "$tree/build/proto/services/tenantecho.proto"
cat > "$work/bin/git" <<'STUB'
#!/usr/bin/env bash
if [ "$1" = clone ]; then mkdir -p "$4/proto/services"; echo uniconfig > "$4/proto/services/uniconfig.proto"; else echo "git ${*:3}" >> "$LOG"; fi
STUB
cat > "$work/bin/tacplus" <<'STUB'
#!/usr/bin/env bash
echo "tacplus $1 with $(cd "$3/services" && echo *) in $(basename "$PWD")" >> "$LOG"
STUB
cat > "$work/bin/go" <<'STUB'
#!/usr/bin/env bash
echo "CGO_ENABLED=${CGO_ENABLED:-} GOOS=${GOOS:-} GOARCH=${GOARCH:-} go $* in $(basename "$PWD")" | sed "s|$TREE/||" >> "$LOG"
[ -z "${FAIL:-}" ] || [[ "$*" != *"$FAIL"* ]] || exit 1
[[ "$*" != *fresh-install* ]] || { mkdir -p "$TREE/bin"; echo installer > "$TREE/bin/fresh-install"; }
STUB
chmod +x "$work/bin/"*
build() { : > "$work/log"; env -u TACPLUS -u CGO_ENABLED -u GOOS -u GOARCH PATH="$work/bin:$PATH" LOG="$work/log" TREE="$tree" "$@" "$tree/deploy/build-operator.sh" > "$work/out" 2>&1; }

build env; status=$?
check "it builds" "$status" 0
check "both binaries come from one tree, generated against the fleet's protos, the installer for the arm64 cluster" "$(cat "$work/log")" \
"git checkout -q $commit
tacplus build with tenantecho.proto uniconfig.proto in src
CGO_ENABLED= GOOS= GOARCH= go generate ./pkg/bootstrap in src
CGO_ENABLED= GOOS= GOARCH= go build -trimpath -o bin/schematic-operator ./cmd/cavalier-operator in src
CGO_ENABLED=0 GOOS=linux GOARCH=arm64 go build -trimpath -buildvcs=false -o bin/fresh-install ./cmd/fresh-install in src"
check "it prints the installer's digest" "$(tail -1 "$work/out")" "bin/fresh-install sha256:$(echo installer | sha256sum | cut -d' ' -f1)"
for step in generate cavalier-operator fresh-install; do
  build env FAIL="$step"; status=$?
  check "a failed $step fails the build" "$((status != 0)) $(grep -c 'built from' "$work/out")" "1 0"
done
sed -i.bak "s/^operator_commit: .*/operator_commit: $(printf '0%.0s' {1..40})/" "$tree/images/pins.yaml"
build env; status=$?
check "a pin that is not the lock's builds nothing" "$status $(cat "$work/log")" "1 "

[ "$failures" = 0 ] && echo "build-operator: all passed" || { echo "build-operator: $failures failed"; exit 1; }
