#!/usr/bin/env bash
# Copyright (c) 2026 Jody Scott
# SPDX-License-Identifier: Apache-2.0
#
# Applies the fleet to the current kube context (the cluster dev) through its
# operator, in cluster: it installs or upgrades the operator's own chart
# (operator helm/, at images/pins.yaml's operator_commit) in the platform
# namespace as the deploy account, and the operator, as its own account, makes
# the TenantNamespaces, waits for deploymentproxy to report them Ready, and
# applies the render, tenant namespaces' objects included (#76;
# decisions/deploymentproxy-2026-11-02.md). The deploy account's Role is in the
# platform namespace alone, so it applies nothing in a tenant namespace itself;
# it only lists their pods at the end, beside the platform's.
#
# It applies only the render deploy/diff.sh showed: RENDER_DIGEST, the digest
# diff recorded (#34). It renders again first, and refuses when the render's
# digest is any other. The operator is handed exactly that render's inputs (the
# config directory deploy/bootstrap, generated, and the same images), and the
# apply passes only once the operator's release `schematic` is that render:
# the SHA-256 of its deployed revision's manifest is RENDER_DIGEST.
#
# The operator runs this fleet's own image, built by the images job
# (images/build.sh operator), by digest. The chart's init container is pinned
# and the operator's Role in the platform namespace added by
# deploy/operator-post-render.sh.
#
#   RENDER_DIGEST=sha256:<hex> deploy/apply.sh
#   OPERATOR_APPLY_TIMEOUT=900   # seconds to wait for the operator's release to be that render
set -euo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
export SCHEMATIC_OPERATOR_DIR="$here/deploy/bootstrap"
export SCHEMATIC_LOCAL_IMAGES=${REGISTRY:-us-central1-docker.pkg.dev/tacplus-dev/seatrials}
: "${RENDER_DIGEST:?no RENDER_DIGEST: apply only the render deploy/diff.sh showed (docs/deploy-pipeline.md)}"
timeout=${OPERATOR_APPLY_TIMEOUT:-900} interval=${OPERATOR_APPLY_INTERVAL:-10}
ctx=$(kubectl config current-context)
want_ctx=gke_${GCP_PROJECT:-tacplus-dev}_${ZONE:-us-central1-a}_${CLUSTER:-dev}
[ "$ctx" = "$want_ctx" ] || { echo "kube context is $ctx, not $want_ctx, the cluster seatrials deploys to" >&2; exit 1; }
cd "$here"
ns=$(deploy/namespaces.sh platform)
deployment=$(yq '.deployment // ""' deploy/bootstrap/operator.yaml)
[ -n "$deployment" ] || { echo "deploy/bootstrap/operator.yaml names no deployment: the operator is installed only in a deployment's namespace" >&2; exit 1; }
bin/schematic-operator generate
# By digest, as deploy/diff.sh renders: each service's image of the lock's fingerprint (images/build.sh digests),
# so a new image changes its pod template and the pods roll (#73, #99). The chart's operator renders with it too.
images/build.sh digests > deploy/bootstrap/images.yaml
digest=sha256:$(bin/schematic-operator apply --dry-run | sha256sum | cut -d' ' -f1)
if [ "$digest" != "$RENDER_DIGEST" ]; then
  echo "refused: this render is $digest, not $RENDER_DIGEST, the one diff showed; run the pipeline again" >&2
  exit 1
fi
image=$(images/build.sh operator-ref) || { echo "refused: no operator image for this commit (the images job builds it)" >&2; exit 1; }

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
commit=$(sed -n 's/^operator_commit: *//p' images/pins.yaml)
git clone -q https://github.com/tacplus-dev/operator.git "$tmp/operator" && git -C "$tmp/operator" checkout -q "$commit"
# The config directory but what the chart mounts on its own (operator.yaml,
# crypto.yaml, images.yaml) and what the operator generates there (configs/), as
# the chart's config.bundle: a base64 tar.gz, the same bytes for the same files.
find deploy/bootstrap -mindepth 1 -maxdepth 1 ! -name operator.yaml ! -name crypto.yaml ! -name images.yaml ! -name configs \
  -printf '%f\n' | LC_ALL=C sort > "$tmp/bundle.list"
tar --format=ustar --sort=name --mtime=@0 --owner=0 --group=0 --numeric-owner -C deploy/bootstrap -cf - -T "$tmp/bundle.list" |
  gzip -n | base64 -w0 > "$tmp/bundle.b64"

echo "applying render $digest through the operator ($image) in $ns"
helm upgrade --install schematic-operator "$tmp/operator/helm" --namespace "$ns" --wait --timeout 5m \
  --post-renderer "$here/deploy/operator-post-render.sh" \
  --set-string operator.deployment="$deployment" --set-string operator.image="$image" \
  --set-string operator.imagePullSecret= --set-string operator.localImages="$SCHEMATIC_LOCAL_IMAGES" \
  --set-file config.settings=deploy/bootstrap/operator.yaml --set-file config.crypto=deploy/bootstrap/crypto.yaml \
  --set-file config.images=deploy/bootstrap/images.yaml --set-file config.bundle="$tmp/bundle.b64" ||
  { echo "the operator did not come up in $ns:" >&2
    kubectl logs -n "$ns" deployment/schematic-operator --all-containers --tail=80 2>&1 | sed 's/^/operator| /' >&2
    exit 1; }

# applied: the digest of the manifest of the release schematic's deployed
# revision, "sha256:<hex> <revision>", or nothing while it has none.
applied() {
  local release
  release=$(kubectl get secret -n "$ns" -l owner=helm,name=schematic,status=deployed -o json |
    jq -r '.items | max_by(.metadata.labels.version | tonumber) // {} | (.data.release // "") + " " + (.metadata.labels.version // "")')
  [ -n "${release% *}" ] || return 0
  echo "sha256:$(base64 -d <<<"${release% *}" | base64 -d | gzip -dc | jq -j .manifest | sha256sum | cut -d' ' -f1) ${release##* }"
}
start=$SECONDS
while :; do
  seen=$(applied)
  if [ "${seen% *}" = "$RENDER_DIGEST" ]; then
    echo "the operator applied render $RENDER_DIGEST (release schematic, revision ${seen##* })"
    break
  fi
  if [ $((SECONDS - start)) -ge "$timeout" ]; then
    echo "the operator has not applied render $RENDER_DIGEST in ${timeout}s: release schematic is" \
      "${seen:+render ${seen% *} (revision ${seen##* })}${seen:-not deployed}" >&2
    # What the operator's release holds (each revision's status: one left pending stops every upgrade), then its
    # log's first 40 and last 60 lines but those it repeats while it waits (for kernel's identity, for a registry
    # secret this fleet has none of): on 2026-11-27 a plain tail held nothing else, and what its reconcile said
    # (or that it said nothing) was not shown.
    kubectl get secret -n "$ns" -l owner=helm,name=schematic -o json 2>&1 |
      jq -r '.items[] | "release schematic: revision \(.metadata.labels.version) \(.metadata.labels.status) \(.metadata.creationTimestamp)"' >&2 || true
    kubectl logs -n "$ns" deployment/schematic-operator --tail=5000 2>&1 |
      { grep -v -E 'IdentityManager|ServiceManager init|auto-upgrade: failed to get registry creds' || true; } > "$tmp/operator.log"
    { head -40 "$tmp/operator.log"; [ "$(wc -l < "$tmp/operator.log")" -le 100 ] || echo "…"; tail -n +41 "$tmp/operator.log" | tail -60; } |
      sed 's/^/operator| /' >&2
    exit 1
  fi
  sleep "$interval"
done
# The suite starts only once each platform workload has rolled out to this render. The operator's helm upgrade does
# not wait (its release is "deployed" as soon as the objects are), so on 2026-12-11 the test began at 01:42:02 while
# the new kernel-0 was Ready only at 01:43:25, and alpha's PingPigeon dialled a kernel address that was gone at
# 01:43:56 (tacplus#1169). One deadline for all; a workload still rolling past it is said, and the suite's
# tenants/pods-ready item judges it.
deadline=$((SECONDS + ${ROLLOUT_TIMEOUT:-600}))
workloads=$(kubectl get statefulsets,deployments -n "$ns" -o name) ||
  { echo "apply: cannot list the workloads in $ns; not waiting for their rollout" >&2; workloads=; }
for w in $workloads; do
  left=$((deadline - SECONDS)); [ "$left" -gt 0 ] || left=1
  kubectl rollout status -n "$ns" "$w" --timeout="${left}s" ||
    echo "apply: $w has not rolled out within ${ROLLOUT_TIMEOUT:-600}s of the apply; tenants/pods-ready judges it" >&2
done
kubectl get pods -n "$ns"
# The tenant namespaces' pods too (#85): each tenant's Stratum, doppelganger and tenantecho, people's Stratum. Only a
# list, and a refusal is shown, not failed: the deploy account reads there once deploymentproxy binds it
# (tacplus-dev/deploymentproxy#39), and the test stage's tenants/pods-ready is the check.
for tenant_ns in $(deploy/namespaces.sh | tail -n +2); do
  echo "pods in $tenant_ns:"
  kubectl get pods -n "$tenant_ns" 2>&1 | sed 's/^/  /' || true
done
