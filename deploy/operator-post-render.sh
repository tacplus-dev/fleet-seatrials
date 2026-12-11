#!/usr/bin/env bash
# Copyright (c) 2026 Jody Scott
# SPDX-License-Identifier: Apache-2.0
#
# helm's post-renderer for the operator's release (deploy/apply.sh, #76): reads the operator chart's render on
# stdin and writes it on stdout with
#   - exactly one schematic-operator Deployment. Its config-bundle volume requires one extract-config
#     init container. With or without the volume, extract-config is pinned to images/pins.yaml's
#     operator_init_image when present, and duplicate extract-config containers fail the render;
#   - every Pod and workload pod template checked for digest-pinned regular, init and ephemeral containers;
#   - the operator's Role and RoleBinding in the platform namespace (deploy/operator-role.yaml), which the chart
#     leaves to the cluster pipeline when `deployment` is set, and the cluster pipeline does not grant.
#
#   helm upgrade --install ... --post-renderer deploy/operator-post-render.sh
set -euo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
export INIT_IMAGE NAMESPACE
INIT_IMAGE=$(sed -n 's/^operator_init_image: *//p' "$here/images/pins.yaml")
[[ "$INIT_IMAGE" == *@sha256:* ]] || { echo "images/pins.yaml: operator_init_image is not pinned by digest" >&2; exit 1; }
NAMESPACE=$("$here/deploy/namespaces.sh" platform)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/in.yaml"
operator='select(.kind == "Deployment" and .metadata.name == "schematic-operator")'
[ "$(yq ea "[$operator] | length" "$tmp/in.yaml")" = 1 ] ||
  { echo "expected exactly one Deployment named schematic-operator in the operator chart's render" >&2; exit 1; }
pod="$operator | .spec.template.spec"
init="$pod.initContainers[]? | select(.name == \"extract-config\")"
bundle="$pod.volumes[]? | select(.name == \"config-bundle\")"
init_count=$(yq ea "[$init] | length" "$tmp/in.yaml")
if [ "$init_count" = 1 ]; then
  yq "($init | .image) = strenv(INIT_IMAGE)" "$tmp/in.yaml" > "$tmp/render.yaml"
elif [ "$init_count" = 0 ] && [ "$(yq ea "[$bundle] | length" "$tmp/in.yaml")" = 0 ]; then
  yq '.' "$tmp/in.yaml" > "$tmp/render.yaml"
else
  echo "expected exactly one extract-config init container to pin: has the chart changed?" >&2
  exit 1
fi

yq -o=json -I=0 '.' "$tmp/render.yaml" | jq -r '
  . as $object |
  (if .kind == "Pod" then .spec
   elif .kind == "CronJob" then .spec.jobTemplate.spec.template.spec
   elif (.kind | IN("Deployment", "StatefulSet", "DaemonSet", "ReplicaSet", "Job")) then .spec.template.spec
   else empty end) |
  (.initContainers[]?, .containers[]?, .ephemeralContainers[]?) |
  select(((.image | strings | test("\\A[^@[:space:]]+@sha256:[0-9a-f]{64}\\z")) // false) | not) |
  error("\($object.kind)/\($object.metadata.name) container \(.name) needs an image pinned by sha256 digest")
'
cat "$tmp/render.yaml"
echo ---
sed 's/\${NAMESPACE}/'"$NAMESPACE"'/g' "$here/deploy/operator-role.yaml"
