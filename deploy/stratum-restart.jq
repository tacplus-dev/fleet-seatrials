# Copyright (c) 2026 Jody Scott
# SPDX-License-Identifier: Apache-2.0
# Supplemental offline check for the local leg of deploy/e2e-rpc.sh redo.
# Use jq -es -f with --arg ns, tenant, image (pinned), run and owner (expected
# TenantEcho SPIFFE ID). Supply, in order, the two "kubectl get sts,pod,pvc
# -n NS -o json" lists before and after replacement, then the seatrials
# local record put and subsequent get replies for e2e-RUN-redo-TENANT-local.
# Process trusted captures in scratch storage. Retain the boolean only.
# The replies omit key, request tenant and timing. The runner must bind the key
# and tenant, order the put before replacement and get after readiness, and
# verify the owner independently. A true result alone proves none of those,
# physical disk detach, an independent restore or caller identity.
def require($ok): if $ok then . else error("incomplete evidence") end;
def nonempty: type == "string" and length > 0;
def one: require(length == 1) | .[0];
def live: require(.metadata.namespace == $ns and (.metadata.uid | nonempty)
                  and .metadata.deletionTimestamp == null);
def workload($name):
  [.containers[] | select(.name == $name)] | one | require(.image == $image)
  | [.volumeMounts[] | select(.name == "data" or .mountPath == "/app/data" or (.mountPath | startswith("/app/data/")))] | one
  | require(.name == "data" and .mountPath == "/app/data" and .readOnly != true and .subPath == null and .subPathExpr == null);
def snapshot:
  ("stratum-" + $tenant) as $name
  | ("data-" + $name + "-0") as $claim
  | (.items | require(type == "array")) as $items
  | ([$items[] | select(.kind == "StatefulSet" and .metadata.name == $name)] | one | live) as $set
  | require($set.spec.replicas == 1 and $set.status.readyReplicas == 1
            and ($set.metadata.generation | type == "number" and . > 0) and $set.status.observedGeneration == $set.metadata.generation
            and ($set.status.currentRevision | nonempty) and $set.status.updateRevision == $set.status.currentRevision)
  | ($set.spec.template.spec | workload($name)) as $template
  | ([$items[] | select(.kind == "Pod" and (.metadata.name | test("^" + $name + "-[0-9]+$")))] | one | live) as $pod
  | require($pod.metadata.name == ($name + "-0") and $pod.status.phase == "Running"
            and $pod.metadata.labels["controller-revision-hash"] == $set.status.currentRevision
            and [$pod.status.conditions[] | select(.type == "Ready") | .status] == ["True"])
  | ([$pod.metadata.ownerReferences[] | select(.controller == true)] | one) as $parent
  | require($parent.kind == "StatefulSet" and $parent.name == $name and $parent.uid == $set.metadata.uid)
  | ($pod.spec | workload($name)) as $mount
  | ([$pod.spec.volumes[] | select(.name == "data")] | one | .persistentVolumeClaim) as $volume
  | require($volume.claimName == $claim and $volume.readOnly != true)
  | ([$items[] | select(.kind == "PersistentVolumeClaim" and .metadata.name == $claim)] | one | live) as $pvc
  | require($pvc.status.phase == "Bound" and ($pvc.spec.volumeName | nonempty))
  | {pod:$pod.metadata.uid, created:($pod.metadata.creationTimestamp | fromdateiso8601),
     same:[$set.metadata.uid, $set.metadata.generation, $set.status.currentRevision,
      $pvc.metadata.uid, $pvc.spec.volumeName]};
try (
  require(length == 4 and ($tenant | test("^[a-z][a-z0-9-]*\\z"))
    and ($image | test("^[^[:space:]@]+@sha256:[0-9a-f]{64}\\z"))
    and ($run | nonempty) and ($owner | nonempty) and ($ns | nonempty))
  | (.[0] | snapshot) as $before | (.[1] | snapshot) as $after
  | $before.created < $after.created and $before.pod != $after.pod and $before.same == $after.same
    and (.[2].revision | type == "string" and test("^[1-9][0-9]*\\z"))
    and .[3].revision == .[2].revision and .[3].found == true
    and .[3].value == ("redo " + $run + " local") and .[3].owner == $owner
) catch false
