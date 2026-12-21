#!/usr/bin/env bash
# Copyright (c) 2026 Jody Scott
# SPDX-License-Identifier: Apache-2.0
#
# Before and after apply, replace a refused, unprovisioned claim and its
# never-started pod. An attach failure cannot establish that a disk is empty:
# an earlier pod may have used it. Leave bound and uncertain claims alone.
# When a disk type is incompatible, an operator must inspect the existing data
# and arrange compatible storage or nodes before retrying the rollout.
#
#   deploy/unattachable-volumes.sh     # needs kubectl on the cluster (ci_kube), jq, yq
set -euo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
ctx=$(kubectl config current-context)
want_ctx=gke_${GCP_PROJECT:-tacplus-dev}_${ZONE:-us-central1-a}_${CLUSTER:-dev}
[ "$ctx" = "$want_ctx" ] || { echo "kube context is $ctx, not $want_ctx, the cluster seatrials deploys to" >&2; exit 1; }
ns=$("$here/deploy/namespaces.sh" platform)

# A name can be reused, and a Pending claim can bind between inspection and
# deletion. Require the API server to check both identity and version atomically.
delete_checked() {
  local resource=$1 metadata=$2 name
  name=$(jq -er '.name' <<<"$metadata")
  jq -c '{apiVersion:"v1", kind:"DeleteOptions", preconditions:{uid,resourceVersion}}' <<<"$metadata" |
    kubectl delete --raw="/api/v1/namespaces/$ns/$resource/$name" -f - >/dev/null
}

none() { echo "volumes: no eligible refused claims in $ns"; exit 0; }

refused=$(kubectl get events -n "$ns" --field-selector reason=ProvisioningFailed -o json |
  jq -c '[.items[].involvedObject | select(.kind == "PersistentVolumeClaim") | {name,uid}]')
[ "$refused" != "[]" ] || none

# Retry only the ordinary ReadWriteOnce requests. The installer and member
# stores use ReadWriteOncePod, and a selector can reference existing storage.
pending=$(kubectl get persistentvolumeclaims -n "$ns" -o json |
  jq -c --argjson refused "$refused" '[.items[]
    | select(.status.phase == "Pending" and (.spec | type) == "object" and (.spec.volumeName // "") == ""
             and .spec.accessModes == ["ReadWriteOnce"] and .spec.selector == null
             and (.spec.storageClassName | type == "string" and length > 0)
             and .spec.dataSource == null and .spec.dataSourceRef == null
             and .metadata.annotations["pv.kubernetes.io/bind-completed"] == null)
    | .metadata | select({name,uid} | IN($refused[]))
    | select(.deletionTimestamp == null or any(.finalizers[]?; . == "kubernetes.io/pvc-protection"))
    | select(all((.name,.uid,.resourceVersion); type == "string" and length > 0))
    | {name,uid,resourceVersion,deletionTimestamp}]')
[ "$pending" != "[]" ] || none

# After a pod delete conflict, PVC protection may hold the claim open. On
# retry, use fresh pod preconditions and only finish a pod that already
# existed before termination. Leave ambiguous timestamps to manual review.
eligible_pods() {
  kubectl get pods -n "$ns" -o json |
  jq -c --argjson pending "$1" '
    def mounts: .spec.volumes[]?.persistentVolumeClaim.claimName // empty;
    ([.items[] | mounts] | group_by(.) | map(select(length == 1) | .[0])) as $single
    | .items[]
    | select(.status.phase == "Pending" and .metadata.deletionTimestamp == null)
    | select(all((.metadata.name,.metadata.uid,.metadata.resourceVersion); type == "string" and length > 0))
    | select(all((.status.initContainerStatuses[]?, .status.containerStatuses[]?);
        (.restartCount // 0) == 0 and .state.running == null and .state.terminated == null and .lastState.terminated == null))
    | [mounts | select(IN($single[]))] as $names
    | (try (.metadata.creationTimestamp | fromdateiso8601) catch null) as $created
    | [$pending[] | select(.name | IN($names[]))
       | select(.deletionTimestamp == null or
                ($created != null and $created < (try (.deletionTimestamp | fromdateiso8601) catch null)))] as $claims
    | select($claims | length > 0)
    | {pod:(.metadata | {name,uid,resourceVersion}), claims:$claims}'
}
pods=$(eligible_pods "$pending")
[ -n "$pods" ] || none
while IFS= read -r item; do
  p=$(jq -r '.pod.name' <<<"$item")
  while IFS= read -r claim; do
    c=$(jq -r '.name' <<<"$claim")
    echo "volumes: $p has never started: its claim $c was never provisioned (no disk): deleting the claim"
    delete_checked persistentvolumeclaims "$claim"
  done < <(jq -c '.claims[] | select(.deletionTimestamp == null)' <<<"$item")
  echo "volumes: deleting the pod $p, so that it and its claim are made again"
  delete_checked pods "$(jq -c '.pod' <<<"$item")" || {
    rc=$?
    # A scheduler update can race deletion while the claim terminates,
    # disappears or is recreated. Retry only the same never-started pod
    # with its fresh version. Never delete a claim during this retry.
    claims=$(jq -c '.claims' <<<"$item")
    fresh=$(eligible_pods "$claims" | jq -ec --argjson old "$item" '
      select(.pod.name == $old.pod.name and .pod.uid == $old.pod.uid
             and .pod.resourceVersion != $old.pod.resourceVersion and .claims == $old.claims)
      | .pod') || exit "$rc"
    echo "volumes: $p changed but has still never started, retrying pod deletion once"
    delete_checked pods "$fresh"
  }
done <<<"$pods"
