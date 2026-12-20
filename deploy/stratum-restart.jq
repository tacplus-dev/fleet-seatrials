# Copyright (c) 2026 Jody Scott
# SPDX-License-Identifier: Apache-2.0
# Supplemental offline check for the local leg of deploy/e2e-rpc.sh stratum.
# Use jq -es -f with --arg ns, tenant, image (pinned), run and owner (expected
# TenantEcho SPIFFE ID). Supply, in order, the two "kubectl get sts,pod,pvc
# -n NS -o json" lists before and after replacement, then the seatrials
# local record put and subsequent get replies for e2e-RUN-stratum-TENANT-local.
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
  | [.volumeMounts[] | select(.name == "data" or .mountPath == "/var/lib/stratum" or (.mountPath | startswith("/var/lib/stratum/")))] | one
  | require(.name == "data" and .mountPath == "/var/lib/stratum" and .readOnly != true and .subPath == null and .subPathExpr == null);
def member($items;$set;$name;$ordinal):
  ($name + "-" + ($ordinal|tostring)) as $podName
  | ("data-" + $podName) as $claim
  | ([$items[] | select(.kind == "Pod" and .metadata.name == $podName)] | one | live) as $pod
  | require($pod.status.phase == "Running"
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
     claim:$pvc.metadata.uid, disk:$pvc.spec.volumeName};
def snapshot:
  ("stratum-" + $tenant) as $name
  | (.items | require(type == "array")) as $items
  | ([$items[] | select(.kind == "StatefulSet" and .metadata.name == $name)] | one | live) as $set
  | require($set.spec.replicas == 3 and $set.status.readyReplicas == 3
            and ($set.metadata.generation | type == "number" and . > 0) and $set.status.observedGeneration == $set.metadata.generation
            and ($set.status.currentRevision | nonempty) and $set.status.updateRevision == $set.status.currentRevision)
  | ($set.spec.template.spec | workload($name)) as $template
  | require([$items[] | select(.kind == "Pod" and (.metadata.name | test("^" + $name + "-[0-9]+$")))] | length == 3)
  | [range(3) as $i | member($items;$set;$name;$i)] as $members
  | require(($members | unique_by(.claim) | length) == 3 and ($members | unique_by(.disk) | length) == 3)
  | {members:$members, same:[$set.metadata.uid, $set.metadata.generation, $set.status.currentRevision,
     ($members | map([.claim,.disk]))]};
try (
  require(length == 4 and ($tenant | test("^[a-z][a-z0-9-]*\\z"))
    and ($image | test("^[^[:space:]@]+@sha256:[0-9a-f]{64}\\z"))
    and ($run | nonempty) and ($owner | nonempty) and ($ns | nonempty))
  | (.[0] | snapshot) as $before | (.[1] | snapshot) as $after
  | $before.same == $after.same
    and ([$before.members[].pod, $after.members[].pod] | unique | length == 6)
    and all(range(3); . as $i | $before.members[$i].created < $after.members[$i].created)
    and (.[2].revision | type == "string" and test("^[1-9][0-9]*\\z"))
    and .[3].revision == .[2].revision and .[3].found == true
    and .[3].value == ("stratum " + $run + " local") and .[3].owner == $owner
) catch false
