#!/usr/bin/env bash
# Copyright (c) 2026 Jody Scott
# SPDX-License-Identifier: Apache-2.0
#
# Hands the fresh installer (tacplus-dev/operator cmd/fresh-install) its source
# (#157): the uni-config document deploy/diff.sh recorded, as the Secret
# uni-config-install (key uni-config, Opaque, immutable) in the platform
# namespace. The installer reads it by UID, resourceVersion and SHA-256, the one
# line this prints. The ordinary Secret uni-config is deploy/apply.sh's and is
# not touched.
#
# It refuses, with nothing created, a namespace that holds a kernel installation
# marker or whose marker it cannot read (deploy/kernel-installation.sh), a
# document or a render with another digest than diff recorded, and the heads
# run, whose set is not the one to install.
#
# It creates that Secret once and never updates, adopts or deletes one. Unless
# the API server answers with the very object asked for (one already there, a
# lost or altered answer), it fails, and the Secret has to be inspected before
# anything else is done.
#
# The document holds secrets: a shell variable and pipes only, as in
# deploy/apply.sh, with the operator's expansion of it in /dev/shm. No tool's
# output is shown.
#
#   RENDER_DIGEST=sha256:<hex> UNI_CONFIG_DIGEST=sha256:<hex> deploy/install-source.sh
#   FLEET_APPLE_KEY_P8, UNI_OAUTH_PROVIDER_CLIENT_SECRETS_JSON   # as deploy/uniconfig.sh reads them
set -euo pipefail
set +x
: "${RENDER_DIGEST:?no RENDER_DIGEST: install only the render deploy/diff.sh showed (docs/deploy-pipeline.md)}"
: "${UNI_CONFIG_DIGEST:?no UNI_CONFIG_DIGEST: install only the uni-config deploy/diff.sh recorded (docs/deploy-pipeline.md)}"
refuse() { echo "refused: $*; nothing was created or changed" >&2; exit 1; }
[ "${FLEET_HEADS:-}" != 1 ] || refuse "the heads run's set is not the one to install"
here=$(cd "$(dirname "$0")/.." && pwd)
export SCHEMATIC_OPERATOR_DIR="$here/deploy/bootstrap"
export SCHEMATIC_LOCAL_IMAGES=${REGISTRY:-us-central1-docker.pkg.dev/tacplus-dev/seatrials}
ctx=$(kubectl config current-context)
want_ctx=gke_${GCP_PROJECT:-tacplus-dev}_${ZONE:-us-central1-a}_${CLUSTER:-dev}
[ "$ctx" = "$want_ctx" ] || refuse "kube context is $ctx, not $want_ctx, the cluster seatrials deploys to"
cd "$here"
ns=$(deploy/namespaces.sh platform)
deploy/kernel-installation.sh absent "$ns"

images/build.sh digests > deploy/bootstrap/images.yaml
doc=$(OPERATOR="$here/bin/schematic-operator" deploy/uniconfig.sh document) && [ -n "$doc" ] ||
  refuse "no uni-config $UNI_CONFIG_DIGEST to install"
private=$(mktemp -d /dev/shm/uniconfig.XXXXXXXX)
trap 'rm -rf "$private"' EXIT
digest=sha256:$(printf '%s\n' "$doc" | TMPDIR="$private" bin/schematic-operator --uni-config - apply --dry-run 2>/dev/null |
  sha256sum | cut -d' ' -f1) || refuse "the verified uni-config did not render (operator output withheld)"
[ "$digest" = "$RENDER_DIGEST" ] || refuse "this render is $digest, not $RENDER_DIGEST, the one diff showed; run the pipeline again"
sha=$(printf '%s\n' "$doc" | sha256sum | cut -d' ' -f1)
secret=$(printf '%s\n' "$doc" | kubectl create secret generic uni-config-install -n "$ns" --type=Opaque \
  --from-file=uni-config=/dev/stdin --dry-run=client -o json 2>/dev/null | jq -ce '.immutable = true' 2>/dev/null) ||
  refuse "kubectl did not make the Secret uni-config-install's manifest (its output is withheld)"
unset doc

# The answer is the stored object: its identity, and the SHA-256 of the bytes it holds.
created=$(printf '%s\n' "$secret" | kubectl create -n "$ns" -f - -o json 2>/dev/null) &&
  id=$(printf '%s\n' "$created" | jq -er --arg ns "$ns" '
    select(.kind == "Secret" and .metadata.name == "uni-config-install" and .metadata.namespace == $ns and
      .metadata.deletionTimestamp == null and .type == "Opaque" and .immutable == true and (.data | keys) == ["uni-config"]) |
    "uid=\(.metadata.uid) resourceVersion=\(.metadata.resourceVersion)"' 2>/dev/null) &&
  [[ "$id" =~ ^uid=[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}\ resourceVersion=[1-9][0-9]*$ ]] &&
  stored=$(printf '%s\n' "$created" | jq -er '.data["uni-config"]' 2>/dev/null | base64 -d 2>/dev/null | sha256sum | cut -d' ' -f1) &&
  [ "$stored" = "$sha" ] ||
  { echo "the create of the Secret uni-config-install in $ns is not confirmed (kubectl's output is withheld): it may exist," \
      "from this run or an earlier one; inspect it read-only before anything else, never retry blindly" \
      "(docs/deploy-pipeline.md, The fresh install)" >&2; exit 1; }
echo "created Secret uni-config-install $id sha256=$stored"
