#!/usr/bin/env bash
# Copyright (c) 2026 Jody Scott
# SPDX-License-Identifier: Apache-2.0
#
# Builds this fleet's operator from the operator library (github.com/tacplus-dev/
# operator at the pinned commit) against this fleet's merged protos, so the
# binary knows exactly the services this fleet runs. Output: bin/schematic-operator,
# for this machine, and bin/fresh-install, the installer of an empty cluster
# (docs/deploy-pipeline.md, The fresh install), for the arm64 nodes its job runs on.
set -euo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
commit=$(sed -n 's/^operator_commit: *//p' "$here/images/pins.yaml")
tacplus=${TACPLUS:-tacplus}
locked=$(awk '/^    - name: / { name = $3 } name == "operator" && $1 == "commit:" { print $2; exit }' "$here/fleet.lock")
[ -n "$commit" ] && [ "$commit" = "$locked" ] || { echo "operator_commit differs from fleet.lock: relock the operator contract" >&2; exit 1; }
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
src=$work/src
git clone -q https://github.com/tacplus-dev/operator.git "$src" && git -C "$src" checkout -q "$commit"
# Fleet assembly follows imports. UniConfig is a separate operator-only schema.
cp -R "$here/build/proto" "$work/proto"
cp "$src/proto/services/uniconfig.proto" "$work/proto/services/"
( cd "$src" \
  && "$tacplus" build --src "$work/proto" >/dev/null \
  && go generate ./pkg/bootstrap \
  && mkdir -p "$here/bin" \
  && go build -trimpath -o "$here/bin/schematic-operator" ./cmd/cavalier-operator \
  && CGO_ENABLED=0 GOOS=linux GOARCH=arm64 \
     go build -trimpath -buildvcs=false -o "$here/bin/fresh-install" ./cmd/fresh-install )
echo "bin/schematic-operator and bin/fresh-install built from operator ${commit:0:12} against this fleet's protos"
digest=$(sha256sum "$here/bin/fresh-install" | cut -d' ' -f1)
echo "bin/fresh-install sha256:$digest"
