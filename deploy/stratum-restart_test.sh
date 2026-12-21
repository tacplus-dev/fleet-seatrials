#!/usr/bin/env bash
# Copyright (c) 2026 Jody Scott
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail
cd "$(dirname "$0")"
image=example.invalid/stratum@sha256:$(printf '%064d' 0)
fixture=$(jq -cn --arg image "$image" '
  def meta($name;$uid): {name:$name,uid:$uid,namespace:"tac-test-ab123456"};
  def container: {name:"stratum-alpha",image:$image,volumeMounts:[{name:"data",mountPath:"/var/lib/stratum"}]};
  def snapshot($uid): {kind:"List",items:[
    {kind:"StatefulSet",metadata:(meta("stratum-alpha";"set")+{generation:1}),
      spec:{replicas:3,template:{spec:{containers:[container]}}},
      status:{readyReplicas:3,observedGeneration:1,currentRevision:"r1",updateRevision:"r1"}},
    (range(3) as $i | ($i|tostring) as $n |
    {kind:"Pod",metadata:(meta("stratum-alpha-"+$n;$uid+$n)+{creationTimestamp:(if $uid=="old" then "2026-01-01T00:00:00Z" else "2026-01-01T00:12:00Z" end),labels:{"controller-revision-hash":"r1"},ownerReferences:[
      {kind:"StatefulSet",name:"stratum-alpha",uid:"set",controller:true}]}),
      spec:{containers:[container],volumes:[{name:"data",persistentVolumeClaim:{claimName:("data-stratum-alpha-"+$n)}}]},
      status:{phase:"Running",conditions:[{type:"Ready",status:"True"}]}},
    {kind:"PersistentVolumeClaim",metadata:meta("data-stratum-alpha-"+$n;"claim"+$n),
      status:{phase:"Bound"},spec:{volumeName:("disk"+$n)}})]};
  [snapshot("old"),snapshot("new"),{revision:"9007199254740993"},
   {found:true,owner:"spiffe://example.invalid/tenants/ab123456/services/tenantecho",value:"stratum 42 local",revision:"9007199254740993"}]')
check() {
  jq -es --arg ns tac-test-ab123456 --arg tenant alpha --arg image "$image" --arg run 42 \
    --arg owner spiffe://example.invalid/tenants/ab123456/services/tenantecho -f stratum-restart.jq
}
result=$(jq -c '.[]' <<<"$fixture" | check)
[[ $result == true ]] || exit 1
result=$(jq -c '.[0:2][] |= (.items += [(.items[0] | .metadata.name="stratum-alpha-2"),
  (.items[1] | .metadata.name="stratum-alpha-2-0"), (.items[2] | .metadata.name="other")]) | .[]' <<<"$fixture" | check)
[[ $result == true ]] || exit 1
for change in \
  '.[1].items[1].metadata.creationTimestamp="2025-01-01T00:00:00Z"' \
  'del(.[1].items[5])' '.[1].items[5].metadata.uid="old2"' '.[1].items[4].spec.volumeName="disk2"' \
  '.[1].items[5].spec.containers[0].volumeMounts[0].mountPath="/app/data"' \
  'del(.[1].items[0])' 'del(.[1].items[1])' 'del(.[1].items[2])' '.[0].items=null' \
  'del(.[1].items[1].metadata.uid)' '.[1].items[1].metadata.deletionTimestamp="now"' \
  '.[0].items[0].spec.replicas=2' '.[0].items[1].spec.containers[0].volumeMounts[0].subPath="old"' \
  '.[1].items[1].spec.volumes[0].persistentVolumeClaim.readOnly=true' '.[3].value="stratum 43 local"' \
  '.[1].items[1].metadata.labels["controller-revision-hash"]="r0"' \
  '.[1].items[0].metadata.generation=2 | .[1].items[0].status.observedGeneration=2' \
  '.[1].items[1].spec.containers[0].volumeMounts += [{name:"other",mountPath:"/var/lib/stratum/journal"}]' \
  '.[1].items[1].metadata.uid="old0"' '.[1].items[1].status.conditions=[]' \
  '.[1].items[1].metadata.namespace="tac-other-ab123456"' '.[0].items[1].status.phase="Failed"' \
  '.[1].items[0].status.observedGeneration=0' '.[1].items[0].status.updateRevision="other"' \
  '.[1].items[1].metadata.ownerReferences[0].uid="other"' '.[1].items[0].metadata.uid="other"' \
  '.[1].items[1].spec.containers[0].image="latest"' '.[1].items[1].spec.containers[0].volumeMounts[0].readOnly=true' \
  '.[1].items[1].spec.volumes[0].persistentVolumeClaim.claimName="another"' \
  '.[1].items[2].metadata.uid="new"' '.[1].items[2].spec.volumeName="different"' \
  '.[1].items[2].metadata.deletionTimestamp="now"' '.[0].items[2].status.phase="Pending"' \
  '.[1].items += [.[1].items[1]]' '.[1].items += [.[1].items[1]|.metadata.name="stratum-alpha-1"]' \
  '.[2].revision="9007199254740992"' '.[3].value="other"' '.[3].found=false' \
  '.[3].owner="spiffe://other.invalid/tenants/ab123456/services/tenantecho"' \
  '.[3].revision=null' 'del(.[0])' '. += [null]'; do
  if result=$(jq -c "($change) | .[]" <<<"$fixture" | check); then
    echo "accepted invalid evidence: $change" >&2; exit 1
  fi
  [[ $result == false ]] || { echo "unexpected diagnostic for $change" >&2; exit 1; }
done
echo "PASS Stratum restart evidence"
