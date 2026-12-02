#!/usr/bin/env bash
# Copyright (c) 2026 Jody Scott
# SPDX-License-Identifier: Apache-2.0
#
# Tests deploy/diff.sh against a stub kubectl and operator, with
# deploy/diff-names.sh as kubectl diff's program on LIVE and MERGED
# directories shaped as kubectl diff writes them: it names each object that
# differs and never prints its content; diff.sh records the render's digest,
# and deploy/apply.sh applies only that render (deploy/apply_test.sh). The letsencrypt guard is
# retired (#35): a render that changes or removes letsencrypt passes like any
# other. Needs bash, jq and yq.
#
#   deploy/diff_test.sh
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

failures=0
fail() { echo "FAIL $1"; failures=$((failures + 1)); }
ok() { echo "ok   $1"; }

le_deploy() { # the letsencrypt Deployment, with IMAGE
  cat <<EOF
apiVersion: apps/v1
kind: Deployment
metadata:
  name: letsencrypt0
  namespace: schematic
spec:
  template:
    spec:
      serviceAccountName: letsencrypt
      containers:
        - name: letsencrypt
          image: $1
          envFrom:
            - secretRef:
                name: acme-account
          env:
            - name: X
              valueFrom:
                configMapKeyRef:
                  name: acme-env
                  key: x
      volumes:
        - name: config
          configMap:
            name: letsencrypt0-config
        - name: shared
          projected:
            sources:
              - secret:
                  name: shared-certs
EOF
}
cm() { # a ConfigMap NAME with VALUE
  printf 'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: %s\n  namespace: schematic\ndata:\n  v: %s\n' "$1" "$2"
}

# fixture NAME: a LIVE and MERGED pair holding the same objects.
fixture() {
  local d=$work/$1
  mkdir -p "$d/LIVE" "$d/MERGED"
  for side in LIVE MERGED; do
    le_deploy letsencrypt:a > "$d/$side/apps.v1.Deployment.schematic.letsencrypt0"
    cm kernel-config one > "$d/$side/v1.ConfigMap.schematic.kernel-config"
    cm letsencrypt0-config one > "$d/$side/v1.ConfigMap.schematic.letsencrypt0-config"
    cm acme-env one > "$d/$side/v1.ConfigMap.schematic.acme-env"
    cm shared-certs one > "$d/$side/v1.Secret.schematic.shared-certs"
    cm acme-account one > "$d/$side/v1.Secret.schematic.acme-account"
    cm gateway0-config one > "$d/$side/v1.ConfigMap.schematic.gateway0-config"
  done
  echo "$d"
}

# names FIXTURE NAME WANT_STATUS WANT_NAMED: runs diff-names.sh on the fixture as changed by the
# caller; WANT_NAMED is what it must name (space-separated, sorted).
names() {
  local d=$work/$1 name=$2 want_status=$3 want_named=$4 out status named
  out=$("$here/diff-names.sh" "$d/LIVE" "$d/MERGED" 2>&1)
  status=$?
  named=$(sed -n 's/^[a-z]*: //p' <<<"$out" | sort | tr '\n' ' ' | sed 's/ $//')
  if [ "$status" -ne "$want_status" ]; then fail "$name: status $status, want $want_status; out=[$out]"; return; fi
  if [ "$named" != "$want_named" ]; then fail "$name: named [$named], want [$want_named]"; return; fi
  if [[ "$out" == *SEKRIT* ]]; then fail "$name: printed an object's content: [$out]"; return; fi
  ok "$name"
}

fixture same >/dev/null
names same "no difference: status 0, nothing named" 0 ""

d=$(fixture kernel); cm kernel-config SEKRIT > "$d/MERGED/v1.ConfigMap.schematic.kernel-config"
names kernel "a changed object is named, not shown" 1 "v1.ConfigMap.schematic.kernel-config"

d=$(fixture deploy); le_deploy letsencrypt:SEKRIT > "$d/MERGED/apps.v1.Deployment.schematic.letsencrypt0"
names deploy "letsencrypt's Deployment is an object like any other" 1 "apps.v1.Deployment.schematic.letsencrypt0"

d=$(fixture added); cm x SEKRIT > "$d/MERGED/v1.Service.schematic.added"
names added "an added object is named" 1 "v1.Service.schematic.added"
out=$("$here/diff-names.sh" "$d/LIVE" "$d/MERGED" 2>&1)
[[ "$out" == "added: v1.Service.schematic.added" ]] && ok "it says how the object differs" || fail "how: [$out]"

d=$(fixture removed); rm "$d/MERGED/apps.v1.Deployment.schematic.letsencrypt0"
names removed "a removed object is named" 1 "apps.v1.Deployment.schematic.letsencrypt0"

# ---- deploy/diff.sh: renders with the operator, diffs with kubectl, names what differs.
mkdir -p "$work/bin"
cat > "$work/bin/kubectl" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  "config current-context") echo "${STUB_CONTEXT:-gke_tacplus-dev_us-central1-a_dev}" ;;
  "diff -f "*)
    { echo "--- kubectl diff"; cat "$3"; } >> "${STUB_DIFFED:-/dev/null}"
    # The deploy account's Role is in the platform namespace only (#75).
    if grep -q 'namespace: tac-seatrials-' "$3"; then
      echo 'Error from server (Forbidden): networkpolicies.networking.k8s.io "platform-ingress" is forbidden' >&2; exit 2
    fi
    # A StatefulSet named STUB_FORBIDDEN_SET in the file: the API refuses its dry run, as it does a changed
    # volumeClaimTemplates; a file without it is diffed.
    if [ -n "${STUB_FORBIDDEN_SET:-}" ] && grep -q "^  name: $STUB_FORBIDDEN_SET\$" "$3" && grep -q '^kind: StatefulSet$' "$3"; then
      echo "The StatefulSet \"$STUB_FORBIDDEN_SET\" is invalid: spec: Forbidden: updates to statefulset spec for fields other than 'replicas', 'ordinals', 'template', 'updateStrategy', 'revisionHistoryLimit', 'persistentVolumeClaimRetentionPolicy' and 'minReadySeconds' are forbidden" >&2
      [ -z "${STUB_ALSO_FAILS:-}" ] || echo 'Error from server (Forbidden): secrets is forbidden' >&2
      exit 2
    fi
    [ -n "${STUB_DIFF_STATUS:-}" ] && exit "$STUB_DIFF_STATUS"
    "$KUBECTL_EXTERNAL_DIFF" "$STUB_FIXTURE/LIVE" "$STUB_FIXTURE/MERGED" ;;
  *) echo "unexpected kubectl $*" >&2; exit 3 ;;
esac
EOF
cat > "$work/bin/schematic-operator" <<'EOF'
#!/usr/bin/env bash
[ "$*" = "apply --dry-run" ] || { echo "unexpected operator $*" >&2; exit 3; }
# What it renders with: the config directory's images.yaml, kept as STUB_SEEN.
[ -z "${STUB_SEEN:-}" ] || cat "$SCHEMATIC_OPERATOR_DIR/images.yaml" > "$STUB_SEEN" 2>&1
cat "$STUB_MANIFEST"
EOF
chmod +x "$work/bin/"*
# The tree diff.sh runs in: its operator.yaml names a deployment, so its
# platform namespace is tac-seatrials and its tenant namespaces
# tac-seatrials-<tid> (deploy/namespaces.sh, #4).
mkdir -p "$work/dtree/deploy/bootstrap" "$work/dtree/images"
cp "$here/diff.sh" "$here/diff-names.sh" "$here/namespaces.sh" "$work/dtree/deploy/"
# images/build.sh digests: the images.yaml of the images built, or its refusal while one is not (STUB_UNBUILT).
cat > "$work/dtree/images/build.sh" <<'EOF'
#!/usr/bin/env bash
[ "$*" = digests ] || { echo "unexpected images/build.sh $*" >&2; exit 3; }
[ -z "${STUB_UNBUILT:-}" ] || { echo "no gateway image fp-x in the registry" >&2; exit 1; }
printf 'image_digests:\n  gateway: sha256:%064d\n' 7
EOF
chmod +x "$work/dtree/images/build.sh"
printf 'deployment: seatrials\ntenants: [alpha]\ntenant_ids: {alpha: 741kqltx}\n' > "$work/dtree/deploy/bootstrap/operator.yaml"
le_deploy letsencrypt:a > "$work/with-le.yaml"; printf -- '---\n' >> "$work/with-le.yaml"; cm kernel-config one >> "$work/with-le.yaml"
cm kernel-config one > "$work/without-le.yaml"

# diffsh NAME WANT(pass|fail) FIXTURE MANIFEST [ENV=VALUE...]
diffsh() {
  local name=$1 want=$2 fx=$3 manifest=$4 out status
  shift 4
  out=$(env PATH="$work/bin:$PATH" OPERATOR="$work/bin/schematic-operator" STUB_FIXTURE="$work/$fx" \
    STUB_MANIFEST="$manifest" "$@" \
    "$work/dtree/deploy/diff.sh" 2>&1)
  status=$?
  if [[ "$out" == *SEKRIT* ]]; then fail "diff.sh $name: printed an object's content"; return; fi
  case "$want" in
    pass) [ "$status" -eq 0 ] || { fail "diff.sh $name: status $status; out=[$out]"; return; } ;;
    fail) [ "$status" -ne 0 ] || { fail "diff.sh $name: passed; out=[$out]"; return; } ;;
  esac
  ok "diff.sh $name"
}

diffsh "no change passes" pass same "$work/with-le.yaml"
diffsh "another service's change passes" pass kernel "$work/with-le.yaml"
diffsh "a change to letsencrypt passes: the guard is retired (#35)" pass deploy "$work/with-le.yaml"
diffsh "a render without letsencrypt, while it runs, passes: its retirement (#35)" pass removed "$work/without-le.yaml"
diffsh "kubectl diff failing fails" fail same "$work/with-le.yaml" STUB_DIFF_STATUS=2
# A StatefulSet whose change Kubernetes forbids patching: named as a change, the rest diffed without it; any
# other failure beside it still fails.
{ cat "$work/with-le.yaml"; printf -- '---\napiVersion: apps/v1\nkind: StatefulSet\nmetadata:\n  name: kernel\n  namespace: schematic\nspec:\n  serviceName: kernel\n'; } > "$work/with-set.yaml"
out=$(env PATH="$work/bin:$PATH" OPERATOR="$work/bin/schematic-operator" STUB_FIXTURE="$work/same" STUB_DIFFED="$work/diffed-set" \
  STUB_MANIFEST="$work/with-set.yaml" STUB_FORBIDDEN_SET=kernel "$work/dtree/deploy/diff.sh" 2>&1); status=$?
[ "$status" -eq 0 ] && [[ "$out" == *"changed: StatefulSet kernel: fields Kubernetes forbids patching"* ]] &&
  [ "$(grep -c '^--- kubectl diff$' "$work/diffed-set")" -eq 2 ] && [ "$(grep -c '^kind: StatefulSet$' "$work/diffed-set")" -eq 1 ] &&
  ok "diff.sh a StatefulSet Kubernetes will not patch is named as a change, and the rest is diffed without it" ||
  fail "diff.sh forbidden StatefulSet: status $status; out=[$out]; diffed $(grep -c . "$work/diffed-set" 2>/dev/null) lines"
diffsh "a forbidden StatefulSet beside another failure still fails" fail same "$work/with-set.yaml" STUB_FORBIDDEN_SET=kernel STUB_ALSO_FAILS=1
# The render is by digest (#73, #99): the operator renders with images.yaml, each service's image of the lock's
# fingerprint, so a new image changes its pod template and rolls; with an image unbuilt there is no render.
env PATH="$work/bin:$PATH" OPERATOR="$work/bin/schematic-operator" STUB_FIXTURE="$work/same" STUB_MANIFEST="$work/with-le.yaml" \
  STUB_SEEN="$work/seen" "$work/dtree/deploy/diff.sh" > /dev/null 2>&1
[ "$(cat "$work/seen" 2>/dev/null)" = "$(printf 'image_digests:\n  gateway: sha256:%064d' 7)" ] &&
  ok "diff.sh renders with images/build.sh digests' images.yaml" || fail "diff.sh rendered with [$(cat "$work/seen" 2>/dev/null)]"
diffsh "an image the lock names but the registry lacks fails" fail same "$work/with-le.yaml" STUB_UNBUILT=1
diffsh "another kube context is refused" fail same "$work/with-le.yaml" STUB_CONTEXT=gke_prod
diffsh "the old cluster (jody1's seatrials) is refused" fail same "$work/with-le.yaml" \
  STUB_CONTEXT=gke_old-project_us-central1-a_seatrials
out=$(env PATH="$work/bin:$PATH" OPERATOR="$work/bin/schematic-operator" STUB_FIXTURE="$work/kernel" \
  STUB_MANIFEST="$work/with-le.yaml" "$work/dtree/deploy/diff.sh" 2>&1)
[[ "$out" == *"changed: v1.ConfigMap.schematic.kernel-config"* ]] && ok "diff.sh names what the apply would change" ||
  fail "diff.sh does not name the change: [$out]"

# ---- The render digest (#34): the render diff.sh showed is the one deploy/apply.sh applies.
# other.yaml: the same render but for kernel's config.
le_deploy letsencrypt:a > "$work/other.yaml"; printf -- '---\n' >> "$work/other.yaml"; cm kernel-config two >> "$work/other.yaml"
want=sha256:$(sha256sum < "$work/with-le.yaml" | cut -d' ' -f1)
out=$(env PATH="$work/bin:$PATH" OPERATOR="$work/bin/schematic-operator" STUB_FIXTURE="$work/same" \
  STUB_MANIFEST="$work/with-le.yaml" RENDER_DIGEST_OUT="$work/render.env" "$work/dtree/deploy/diff.sh" 2>&1)
[ "$(cat "$work/render.env" 2>/dev/null)" = "RENDER_DIGEST=$want" ] && [[ "$out" == *"$want"* ]] &&
  ok "diff.sh records and prints its render's digest" || fail "diff.sh digest: [$(cat "$work/render.env" 2>/dev/null)] out=[$out]"
diffsh "the render diff showed passes" pass same "$work/with-le.yaml" RENDER_DIGEST="$want"
diffsh "another render passes without a digest" pass same "$work/other.yaml"
diffsh "a render other than the one diff showed fails" fail same "$work/other.yaml" RENDER_DIGEST="$want"

# ---- Tenant namespaces (#75): the deploy account's Role is in the platform
# namespace only, and the tenant namespaces are deploymentproxy's, so diff.sh
# names a tenant namespace's object and never asks kubectl about it.
np() { # a NetworkPolicy NAME in NAMESPACE
  printf 'apiVersion: networking.k8s.io/v1\nkind: NetworkPolicy\nmetadata:\n  name: %s\n  namespace: %s\nspec:\n  podSelector: {}\n' "$1" "$2"
}
cp "$work/with-le.yaml" "$work/tenant.yaml"
{ printf -- '---\n'; np platform-ingress tac-seatrials-00000002; printf -- '---\n'; np platform-ingress tac-seatrials-741kqltx; } >> "$work/tenant.yaml"
: > "$work/diffed"
out=$(env PATH="$work/bin:$PATH" OPERATOR="$work/bin/schematic-operator" STUB_FIXTURE="$work/kernel" \
  STUB_MANIFEST="$work/tenant.yaml" STUB_DIFFED="$work/diffed" RENDER_DIGEST_OUT="$work/tenant.env" \
  "$work/dtree/deploy/diff.sh" 2>&1)
status=$?
[ "$status" -eq 0 ] && ok "diff.sh passes a render with objects in tenant namespaces" || fail "diff.sh tenant: status $status; out=[$out]"
[[ "$out" == *"changed: v1.ConfigMap.schematic.kernel-config"* ]] && ok "diff.sh still diffs the platform namespace's objects" ||
  fail "diff.sh tenant: no platform diff: [$out]"
[[ "$out" == *deploymentproxy* &&
  "$out" == *"networking.k8s.io.v1.NetworkPolicy.tac-seatrials-00000002.platform-ingress"* &&
  "$out" == *"networking.k8s.io.v1.NetworkPolicy.tac-seatrials-741kqltx.platform-ingress"* ]] &&
  ok "diff.sh names the tenant namespaces' objects, applied through deploymentproxy" || fail "diff.sh tenant: not named: [$out]"
diffed=$(cat "$work/diffed")
[ "$(grep -c '^--- kubectl diff$' "$work/diffed")" -eq 1 ] && [[ "$diffed" == *kernel-config* && "$diffed" != *tac-seatrials-* ]] &&
  ok "kubectl is asked about the platform namespace's objects only" || fail "diff.sh tenant: kubectl was given [$diffed]"
[ "$(cat "$work/tenant.env" 2>/dev/null)" = "RENDER_DIGEST=sha256:$(sha256sum < "$work/tenant.yaml" | cut -d' ' -f1)" ] &&
  ok "the digest is over the whole render, tenant namespaces' objects included" || fail "diff.sh tenant digest: [$(cat "$work/tenant.env" 2>/dev/null)]"
{ np platform-ingress tac-seatrials-00000002; printf -- '---\n'; np platform-ingress tac-seatrials-00000001; } > "$work/tenant-only.yaml"
: > "$work/diffed"
out=$(env PATH="$work/bin:$PATH" OPERATOR="$work/bin/schematic-operator" STUB_FIXTURE="$work/same" \
  STUB_MANIFEST="$work/tenant-only.yaml" STUB_DIFFED="$work/diffed" "$work/dtree/deploy/diff.sh" 2>&1)
status=$?
[ "$status" -eq 0 ] && [ ! -s "$work/diffed" ] && [[ "$out" == *tac-seatrials-00000001.platform-ingress* ]] &&
  ok "a render with nothing in the platform namespace asks kubectl nothing" || fail "diff.sh tenant-only: status $status, kubectl given [$(cat "$work/diffed")]; out=[$out]"

if [ "$failures" -gt 0 ]; then
  echo "$failures failed"; exit 1
fi
echo "all passed"
