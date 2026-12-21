#!/usr/bin/env bash
# Copyright (c) 2026 Jody Scott
# SPDX-License-Identifier: Apache-2.0
#
# Render the fresh-install fleet. Each configured tenant has three Stratum
# members, each with its own journal claim. Only declared tenants get Stratum.
# Run deploy/stratum-journal_test.sh with yq, jq and OPERATOR or ci/tools.sh.
set -uo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
operator=${OPERATOR:-$here/bin/schematic-operator}
bootstrap=$here/deploy/bootstrap
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
failures=0
fail() { echo "FAIL $*"; failures=$((failures + 1)); }
ok() { echo "ok   $*"; }

if [ ! -x "$operator" ]; then
  echo "FAIL the operator $operator is built (ci/tools.sh builds it into bin/)"; exit 1
fi

# field FILE KEY: the first `KEY: value` in a chart template (a Helm template, not YAML), its value.
field() { sed -n "s/^ *$2: *//p" "$1" | head -1; }
# render DIR: a root CA into DIR/crypto.yaml, then generate the fleet from the
# config directory DIR, its charts in DIR/charts.
render() {
  (cd "$1" && export SCHEMATIC_OPERATOR_DIR="$1" SCHEMATIC_LOCAL_IMAGES=registry.invalid/seatrials &&
    "$operator" init ca && "$operator" generate --output "$1/charts") > "$1/generate.log" 2>&1
}
errors() { grep -m3 -i 'error' "$1/generate.log" || tail -3 "$1/generate.log"; }
fresh() {
  rm -rf "$work/bootstrap" && cp -R "$bootstrap" "$work/bootstrap"
  rm -rf "$work/bootstrap/configs" "$work/bootstrap/crypto.yaml" "$work/bootstrap/ca.pem"
}

deployment=$(yq '.deployment' "$bootstrap/operator.yaml")
platform=tac-$deployment
members=$(yq '.topology.stratum_members // 0' "$bootstrap/operator.yaml")
[ "$members" = 3 ] && ok "operator.yaml runs 3 Stratum members per tenant on seatrials" \
  || fail "operator.yaml's topology.stratum_members is 3 on seatrials, not [$members]"
[ "$(yq '.topology | has("stratum_nodes")' "$bootstrap/operator.yaml")" = false ] \
  && ok "operator.yaml has no retired topology.stratum_nodes" \
  || fail "operator.yaml has no retired topology.stratum_nodes"

fresh
if ! render "$work/bootstrap"; then
  fail "generate renders the fleet: $(errors "$work/bootstrap")"
else
  templates=$work/bootstrap/charts/schematic/templates
  # On a fresh install kernel has no stored types to fall back to.
  tenants=$(yq -o=json '.tenants' "$bootstrap/operator.yaml")
  yq -o=json '.' "$work/bootstrap/configs/bootstrap0.yaml" | jq -e --argjson names "$tenants" '
    (.tenant_types | length) == 1 and .tenant_types[0].name == "team" and
    .tenant_types[0].selection == "fixed" and
    (.tenant_types[0].services | sort) == ["doppelganger", "stratum", "tenantecho"] and
    ([.tenants[].name] | sort) == ($names | sort) and
    all(.tenants[]; .tenant_type == "team")' >/dev/null &&
    ok "kernel receives all bootstrap tenants with their declared team type" ||
    fail "kernel needs every bootstrap tenant typed with the fleet's three tenant services"
  # Each tenant's Stratum: operator.yaml's tenants by their tids.
  while read -r tenant tid; do
    set=$templates/stratum-$tenant/statefulset.yaml
    if [ ! -f "$set" ]; then
      fail "$tenant's Stratum is rendered (stratum-$tenant)"; continue
    fi
    ns=$(field "$set" namespace) replicas=$(field "$set" replicas) sa=$(field "$set" serviceAccountName)
    [ "$ns" = "$platform-$tid" ] && ok "$tenant's Stratum runs in its own namespace $ns" \
      || fail "$tenant's Stratum runs in $platform-$tid, not [$ns]"
    [ "$replicas" = "$members" ] && ok "$tenant's Stratum has $members member(s)" \
      || fail "$tenant's Stratum has $members member(s), not [$replicas]"
    [ "$sa" = "stratum-$tenant" ] && ok "$tenant's Stratum runs as stratum-$tenant" \
      || fail "$tenant's Stratum runs as stratum-$tenant, not [$sa]"
    [ "$(field "$set" podManagementPolicy)" = Parallel ] &&
      [ "$(field "$set" accessModes)" = '[ReadWriteOncePod]' ] &&
      grep -Eq '^ +mountPath: /var/lib/stratum$' "$set" &&
      grep -Fq '          {{- include "schematic.readinessProbeStratum" .' "$set" &&
      ok "$tenant starts in parallel with exclusive journal storage and Reign readiness" ||
      fail "$tenant needs parallel startup, exclusive journal storage and Reign readiness"
    # One config a member since tacplus-dev/operator#61: each names its member's own host (configs/stratum-<tenant><i>.yaml).
    for i in $(seq 0 $((members - 1))); do
      [ -f "$work/bootstrap/configs/stratum-$tenant$i.yaml" ] && ok "$tenant's Stratum member $i has its config" \
        || fail "$tenant's Stratum member $i has its config (configs/stratum-$tenant$i.yaml)"
    done
  done < <(yq '.tenant_ids | to_entries | .[] | .key + " " + .value' "$bootstrap/operator.yaml")
  # No Stratum of the platform's: stratum runs only as a tenant's.
  [ ! -e "$templates/stratum" ] && ok "no Stratum is rendered for the platform" \
    || fail "no Stratum is rendered for the platform (templates/stratum)"
  [ ! -e "$templates/redo" ] || fail "standalone journal service is still rendered"
  restore=$(grep -rl "$platform-00000002" "$templates" 2>/dev/null)
  [ -z "$restore" ] || fail "unexpected workload in the reserved restore namespace: $restore"
  kernel=$work/bootstrap/services/kernel.yaml
  yq -o=json '.delegates' "$kernel" | jq -e 'all(.[]; .name != "redo" and ((.authorized_services // []) | index("redo") == null))' >/dev/null ||
    fail "stale standalone journal delegate or grant"
  expected=$(yq -o=json '.tenants' "$bootstrap/operator.yaml" | jq -c 'map("/tenants/" + .) | sort')
  got=$(yq -o=json '[.delegates[] | select(.name == "stratum") | .tenant_namespace // "/system"] | sort' "$kernel" | jq -c .)
  [ "$got" = "$expected" ] && ok "kernel delegates to each tenant's Stratum, and to no Stratum of the platform's: $got" \
    || fail "kernel delegates to each tenant's Stratum, not $got"
  # generate rewrites kernel.yaml; the committed one is what it writes.
  diff -q "$bootstrap/services/kernel.yaml" "$kernel" >/dev/null \
    && ok "services/kernel.yaml is what generate writes" \
    || fail "services/kernel.yaml is what generate writes: $(diff "$bootstrap/services/kernel.yaml" "$kernel" | head -5)"
fi

# The shared Stratum's member count is retired: refused, saying so.
fresh
yq -i '.topology.stratum_nodes = 3' "$work/bootstrap/operator.yaml"
if render "$work/bootstrap"; then
  fail "an operator.yaml setting topology.stratum_nodes is refused"
elif grep -q 'stratum_nodes is retired' "$work/bootstrap/generate.log"; then
  ok "an operator.yaml setting topology.stratum_nodes is refused"
else
  fail "an operator.yaml setting topology.stratum_nodes is refused, saying so: $(errors "$work/bootstrap")"
fi

[ "$failures" = 0 ] && echo "Stratum journal tests passed" || { echo "Stratum journal tests failed: $failures"; exit 1; }
