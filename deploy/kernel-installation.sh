#!/usr/bin/env bash
# Copyright (c) 2026 Jody Scott
# SPDX-License-Identifier: Apache-2.0
#
# Requires the kernel installation in the platform namespace NS to be
# established, or its marker, the ConfigMap kernel-installation, to be absent
# (#157). The fresh installer (tacplus-dev/operator cmd/fresh-install) alone
# writes that marker.
#
# Established is that marker exactly as the operator writes and accepts it
# (operator pkg/bootstrap/installation.go, markerDocument and
# validMarkerObject): compared as text, not as JSON that means the same. The
# installer promotes it before it installs the fleet's release, so a deployed
# revision of the release schematic is required too: after an install that
# stopped between the two, the operator would find no release and make its own.
# Absent is the API server's answer that there is none. A marker that is
# initializing, malformed or unreadable is neither, so either request refuses.
# Read-only; kubectl's output is withheld.
#
#   deploy/kernel-installation.sh established NS   # deploy/apply.sh
#   deploy/kernel-installation.sh absent NS        # deploy/install-source.sh
set -euo pipefail
want=${1:-} ns=${2:-}
[[ "$want" =~ ^(established|absent)$ && -n "$ns" ]] || { echo "usage: $0 established|absent NS" >&2; exit 2; }
state=uncertain
if marker=$(kubectl get configmap kernel-installation -n "$ns" --ignore-not-found -o json 2>/dev/null); then
  if [ -z "$marker" ]; then
    state=absent
  elif printf '%s\n' "$marker" | jq -es --arg ns "$ns" '
      "[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}" as $uuid |
      length == 1 and (.[0] |
        .kind == "ConfigMap" and .metadata.name == "kernel-installation" and .metadata.namespace == $ns and
        (.metadata.uid // "") != "" and (.metadata.resourceVersion // "") != "" and
        .metadata.deletionTimestamp == null and (.metadata.ownerReferences // []) == [] and
        .immutable != true and (.binaryData // {}) == {} and (.data | keys) == ["marker.json"] and
        (.data["marker.json"] |
          test("\\A\\{\"version\":1,\"phase\":\"established\",\"installation_id\":\"\($uuid)\",\"volume_id\":\"\($uuid)\"\\}\\z") and
          (contains("00000000-0000-0000-0000-000000000000") | not)))' >/dev/null 2>&1 &&
    release=$(kubectl get secret -n "$ns" -l owner=helm,name=schematic,status=deployed -o name 2>/dev/null) &&
    [ -n "$release" ]; then
    state=established
  fi
fi
[ "$state" != "$want" ] || exit 0
if [ "$want" = established ]; then
  echo "refused: no established kernel installation in $ns (ConfigMap kernel-installation, release schematic); nothing was created or changed:" \
    "this pipeline never installs into an empty fleet, run the fresh install first (docs/deploy-pipeline.md, The fresh install)" >&2
else
  echo "refused: ConfigMap kernel-installation in $ns is there or cannot be read; nothing was created or changed:" \
    "a fresh install needs a namespace with none (docs/deploy-pipeline.md, The fresh install)" >&2
fi
exit 1
