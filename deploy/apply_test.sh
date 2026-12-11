#!/usr/bin/env bash
# Copyright (c) 2026 Jody Scott
# SPDX-License-Identifier: Apache-2.0
#
# Tests deploy/apply.sh against stub kubectl, helm, git, operator and
# images/build.sh: it applies only the render diff showed (#34), and only
# through the operator in cluster (#76): it installs the operator's chart in the
# platform namespace, by the image's digest, with the config directory as the
# chart's bundle, never runs the CLI's own apply, reaches a tenant namespace
# only to list its pods (#85), and passes only once the operator's release is
# that render. And
# deploy/operator-post-render.sh: the chart's init container pinned, the
# operator's Role in the platform namespace added. Needs bash, jq, yq, gzip
# and GNU tar.
#
#   deploy/apply_test.sh
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

failures=0
fail() { echo "FAIL $1"; failures=$((failures + 1)); }
ok() { echo "ok   $1"; }
check() { if [ "$2" = "$3" ]; then ok "$1"; else fail "$1: got [$2], want [$3]"; fi; }

cm() { # a ConfigMap NAME in NAMESPACE with VALUE
  printf 'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: %s\n  namespace: %s\ndata:\n  v: %s\n' "$1" "$2" "$3"
}
# render.yaml: a platform object and a tenant namespace's; other.yaml: another render.
{ cm kernel-config tac-seatrials one; printf -- '---\n'; cm platform-ingress tac-seatrials-00000002 one; } > "$work/render.yaml"
{ cm kernel-config tac-seatrials two; printf -- '---\n'; cm platform-ingress tac-seatrials-00000002 one; } > "$work/other.yaml"
want=sha256:$(sha256sum < "$work/render.yaml" | cut -d' ' -f1)
other=sha256:$(sha256sum < "$work/other.yaml" | cut -d' ' -f1)
image=us-central1-docker.pkg.dev/tacplus-dev/seatrials/schematic/operator@sha256:$(printf '%064d' 1)

# The tree apply.sh runs in: its operator.yaml names a deployment, so its
# platform namespace is tac-seatrials (deploy/namespaces.sh, #4).
tree=$work/tree
mkdir -p "$tree/deploy/bootstrap/services" "$tree/deploy/bootstrap/tenants/alpha" "$tree/deploy/bootstrap/configs" \
  "$tree/bin" "$tree/images" "$work/bin"
cp "$here/apply.sh" "$here/namespaces.sh" "$here/operator-post-render.sh" "$here/operator-role.yaml" "$tree/deploy/"
cp "$here/../images/pins.yaml" "$tree/images/"
printf 'deployment: seatrials\ntenants: [alpha]\ntenant_ids: {alpha: 741kqltx}\n' > "$tree/deploy/bootstrap/operator.yaml"
echo 'pki: SEKRIT' > "$tree/deploy/bootstrap/crypto.yaml"
echo 'kernel: {}' > "$tree/deploy/bootstrap/services/kernel.yaml"
echo 'oauth: {}' > "$tree/deploy/bootstrap/tenants/alpha/oauth.yaml"
echo 'generated' > "$tree/deploy/bootstrap/configs/kernel.yaml"

cat > "$tree/bin/schematic-operator" <<'EOF'
#!/usr/bin/env bash
echo "operator $*" >> "$STUB_LOG"
case "$*" in
  generate) ;;
  # It renders with the config directory's images.yaml, logged.
  "apply --dry-run") echo "images.yaml: $(tr '\n' ' ' < "$SCHEMATIC_OPERATOR_DIR/images.yaml" 2>&1)" >> "$STUB_LOG"; cat "$STUB_MANIFEST" ;;
  *) echo "unexpected operator $*" >&2; exit 3 ;;
esac
EOF
cat > "$tree/images/build.sh" <<'EOF'
#!/usr/bin/env bash
echo "images/build.sh $*" >> "$STUB_LOG"
case "$*" in
  operator-ref)
    [ -z "${STUB_NO_IMAGE:-}" ] || { echo "no operator image with fingerprint fp-x" >&2; exit 1; }
    echo "$STUB_IMAGE" ;;
  # The images.yaml of the services' images, or its refusal while one is not built (STUB_UNBUILT).
  digests)
    [ -z "${STUB_UNBUILT:-}" ] || { echo "no gateway image fp-x in the registry" >&2; exit 1; }
    printf 'image_digests:\n  gateway: sha256:%064d\n' 7 ;;
  *) echo "unexpected images/build.sh $*" >&2; exit 3 ;;
esac
EOF
cat > "$work/bin/git" <<'EOF'
#!/usr/bin/env bash
echo "git $*" >> "$STUB_LOG"
case "$*" in
  "clone -q https://github.com/tacplus-dev/operator.git "*) mkdir -p "$4/helm" ;;
  "-C "*" checkout -q "*) ;;
  *) echo "unexpected git $*" >&2; exit 3 ;;
esac
EOF
# helm: logs its arguments, keeps the bundle it is given, and, as the operator
# would once it runs, stores the release schematic as STUB_APPLIED (a render's
# file) in $STUB_STATE, unless STUB_HELM_FAILS.
cat > "$work/bin/helm" <<'EOF'
#!/usr/bin/env bash
printf 'helm' >> "$STUB_LOG"; printf ' [%s]' "$@" >> "$STUB_LOG"; echo >> "$STUB_LOG"
[ "$1 $2" = "upgrade --install" ] || { echo "unexpected helm $*" >&2; exit 3; }
for a in "$@"; do case "$a" in config.bundle=*) cp "${a#config.bundle=}" "$STUB_BUNDLE" ;; esac; done
[ -z "${STUB_HELM_FAILS:-}" ] || { echo "Error: context deadline exceeded" >&2; exit 1; }
release() { jq -n --rawfile m "$1" '{name: "schematic", manifest: $m}' | gzip | base64 -w0; }
[ -z "${STUB_APPLIED:-}" ] || { release "$STUB_APPLIED" > "$STUB_STATE"; release "$STUB_OLDER" > "$STUB_STATE.old"; }
EOF
# kubectl: the context, helm's release secrets (the stored release, encoded as
# helm stores it: base64 of its gzipped JSON, base64 again as Secret data), the
# operator's logs, the pods.
cat > "$work/bin/kubectl" <<'EOF'
#!/usr/bin/env bash
echo "kubectl $*" >> "$STUB_LOG"
case "$*" in
  "config current-context") echo "${STUB_CONTEXT:-gke_tacplus-dev_us-central1-a_dev}" ;;
  "get secret -n tac-seatrials -l owner=helm,name=schematic,status=deployed -o json")
    if [ -s "$STUB_STATE" ]; then
      # Revision 10 is the operator's apply; 9, listed after it, is an older render.
      jq -n --arg r "$(base64 -w0 < "$STUB_STATE")" --arg o "$(base64 -w0 < "$STUB_STATE.old")" \
        '{items: [{metadata: {labels: {version: "10"}}, data: {release: $r}}, {metadata: {labels: {version: "9"}}, data: {release: $o}}]}'
    else echo '{"items": []}'; fi ;;
  "get secret -n tac-seatrials -l owner=helm,name=schematic -o json")
    echo '{"items": [{"metadata": {"labels": {"version": "3", "status": "pending-upgrade"}, "creationTimestamp": "2026-11-27T11:01:00Z"}}]}' ;;
  "logs -n tac-seatrials deployment/schematic-operator "*) echo "waiting for tenant namespace tac-seatrials-741kqltx"
    echo '{"level":"warn","msg":"IdentityManager: initial token exchange failed, retrying","attempt":7}'
    echo '{"level":"warn","msg":"ServiceManager init: identity not ready, retrying"}'
    echo '{"level":"warn","msg":"auto-upgrade: failed to get registry creds"}' ;;
  "get statefulsets,deployments -n tac-seatrials -o name") printf 'statefulset.apps/kernel\ndeployment.apps/coop0\n' ;;
  "rollout status -n tac-seatrials "*)
    [ -z "${STUB_ROLLOUT_STUCK:-}" ] || [ "$5" != statefulset.apps/kernel ] ||
      { echo "error: timed out waiting for the condition" >&2; exit 1; }
    echo "$5 successfully rolled out" ;;
  "get pods -n tac-seatrials") echo "kernel0-0 1/1 Running" ;;
  # A tenant namespace's pods, or the refusal while deploymentproxy binds the deploy account there to nothing.
  "get pods -n tac-seatrials-"*)
    [ -z "${STUB_TENANTS_FORBIDDEN:-}" ] || { echo "Error from server (Forbidden): pods is forbidden" >&2; exit 1; }
    echo "stratum-$4-0 1/1 Running" ;;
  *) echo "unexpected kubectl $*" >&2; exit 3 ;;
esac
EOF
chmod +x "$tree/bin/"* "$tree/images/build.sh" "$work/bin/"*

# applysh NAME WANT(applied|refused) MANIFEST [ENV=VALUE...]: runs apply.sh; $out, $status, the calls in $work/log.
applysh() {
  local name=$1 want=$2 manifest=$3
  shift 3
  : > "$work/log"; rm -f "$work/state" "$work/state.old" "$work/bundle"
  out=$(env -u RENDER_DIGEST PATH="$work/bin:$PATH" STUB_LOG="$work/log" STUB_MANIFEST="$manifest" STUB_IMAGE="$image" \
    STUB_STATE="$work/state" STUB_OLDER="$work/other.yaml" STUB_BUNDLE="$work/bundle" OPERATOR_APPLY_TIMEOUT=2 OPERATOR_APPLY_INTERVAL=0 "$@" \
    "$tree/deploy/apply.sh" 2>&1)
  status=$?
  if [[ "$out" == *SEKRIT* ]]; then fail "apply.sh $name: printed the crypto file"; return 1; fi
  if grep -qx "operator apply" "$work/log"; then fail "apply.sh $name: ran the CLI's own apply as the deploy account"; return 1; fi
  case "$want" in
    applied) [ "$status" -eq 0 ] && grep -q '^helm ' "$work/log" || { fail "apply.sh $name: status $status; out=[$out]"; return 1; } ;;
    refused) [ "$status" -ne 0 ] || { fail "apply.sh $name: passed; out=[$out]"; return 1; } ;;
  esac
  ok "apply.sh $name"
}
helm_arg() { # FLAG -> each value helm was given for FLAG
  grep '^helm ' "$work/log" | grep -o "\[$1\] \[[^]]*\]" | sed "s/^\[$1\] \[\(.*\)\]$/\1/"
}

if applysh "applies the render diff showed, through the operator" applied "$work/render.yaml" \
    RENDER_DIGEST="$want" STUB_APPLIED="$work/render.yaml"; then
  [[ "$out" == *"the operator applied render $want (release schematic, revision 10)"* ]] &&
    ok "it says the operator applied that render, in the release's latest revision" || fail "applied: not said: [$out]"
  check "the operator's chart is installed as the release schematic-operator, from the operator's helm/" \
    "$(grep '^helm ' "$work/log" | cut -d' ' -f1-4) $(grep '^helm ' "$work/log" | cut -d' ' -f5 | grep -c '/operator/helm\]$')" \
    "helm [upgrade] [--install] [schematic-operator] 1"
  check "the chart is the operator's at images/pins.yaml's operator_commit" \
    "$(grep -c "^git -C .*/operator checkout -q $(sed -n 's/^operator_commit: *//p' "$here/../images/pins.yaml")$" "$work/log")" 1
  check "it is installed in the platform namespace, and waited for" \
    "$(helm_arg --namespace) $(grep -c '^helm .*\[--wait\]' "$work/log")" "tac-seatrials 1"
  check "in cluster mode for the deployment, by the image's digest, from the fleet's registry, with no pull secret" \
    "$(helm_arg --set-string | sort | xargs)" \
    "operator.deployment=seatrials operator.image=$image operator.imagePullSecret= operator.localImages=us-central1-docker.pkg.dev/tacplus-dev/seatrials"
  check "its settings, crypto and images are the generated config directory's" \
    "$(helm_arg --set-file | grep -v '^config.bundle=' | sed "s|$tree/||" | sort | xargs)" \
    "config.crypto=deploy/bootstrap/crypto.yaml config.images=deploy/bootstrap/images.yaml config.settings=deploy/bootstrap/operator.yaml"
  # By digest (#73, #99): what it renders, and what the chart's operator renders, names each service's image of the
  # lock's fingerprint, so a new image rolls its pods; by :local alone none ever did.
  check "it renders with images/build.sh digests' images.yaml, and installs that" \
    "$(grep '^images.yaml: ' "$work/log" | sort -u) $(xargs < "$tree/deploy/bootstrap/images.yaml")" \
    "images.yaml: image_digests:   gateway: sha256:$(printf '%064d' 7)  image_digests: gateway: sha256:$(printf '%064d' 7)"
  check "the post-renderer pins its init container and adds its Role" "$(helm_arg --post-renderer)" "$tree/deploy/operator-post-render.sh"
  check "the bundle is the rest of the config directory, the generated configs/ left out" \
    "$(base64 -d "$work/bundle" | tar -tzf - | grep -v '/$' | xargs)" "services/kernel.yaml tenants/alpha/oauth.yaml"
  cp "$work/bundle" "$work/bundle.1"
  applysh "applies again" applied "$work/render.yaml" RENDER_DIGEST="$want" STUB_APPLIED="$work/render.yaml" >/dev/null &&
    check "the same config is the same bundle, so the operator's pod is not restarted for nothing" \
      "$(cmp -s "$work/bundle" "$work/bundle.1" && echo same || echo differs)" same
  check "nothing but a pod list reaches a tenant namespace" \
    "$(grep 'tac-seatrials-' "$work/log" | grep -vc '^kubectl get pods -n tac-seatrials-[0-9a-z]*$')" 0
  check "the pod table lists the platform namespace and each tenant namespace" \
    "$(grep '^kubectl get pods -n ' "$work/log" | cut -d' ' -f5 | xargs)" \
    "tac-seatrials tac-seatrials-00000001 tac-seatrials-00000002 tac-seatrials-741kqltx"
  [[ "$out" == *"pods in tac-seatrials-741kqltx:"*"stratum-tac-seatrials-741kqltx-0 1/1 Running"* ]] &&
    ok "each tenant namespace's pods are shown under its name" || fail "the tenant pod table: [$out]"
  rendered=$(grep -n -m1 '^operator apply --dry-run$' "$work/log" | cut -d: -f1)
  installed=$(grep -n -m1 '^helm ' "$work/log" | cut -d: -f1)
  [ "${rendered:-0}" -gt 0 ] && [ "$rendered" -lt "${installed:-0}" ] && ok "the render is checked before anything is installed" ||
    fail "the render is checked at line [$rendered], the install at [$installed]"
fi
check "each platform workload's rollout is waited for, after the operator applied and before the pod table" \
  "$(grep -E '^kubectl (rollout status|get pods -n tac-seatrials$)' "$work/log" | sed 's/ --timeout=[0-9]*s//' | xargs)" \
  "kubectl rollout status -n tac-seatrials statefulset.apps/kernel kubectl rollout status -n tac-seatrials deployment.apps/coop0 kubectl get pods -n tac-seatrials"
applysh "a workload still rolling out is said, and the suite judges it" applied "$work/render.yaml" \
    RENDER_DIGEST="$want" STUB_APPLIED="$work/render.yaml" STUB_ROLLOUT_STUCK=1 &&
  { [[ "$out" == *"statefulset.apps/kernel has not rolled out"* ]] && ok "it names the workload" || fail "stuck: [$out]"
    check "the others are still waited for" "$(grep -c '^kubectl rollout status .*coop0' "$work/log")" 1; }
applysh "a tenant namespace the deploy account may not read fails no apply" applied "$work/render.yaml" \
    RENDER_DIGEST="$want" STUB_APPLIED="$work/render.yaml" STUB_TENANTS_FORBIDDEN=1 &&
  { [[ "$out" == *"pods in tac-seatrials-00000001:"*"Forbidden"* ]] && ok "it shows the refusal" || fail "forbidden: [$out]"; }
applysh "refuses a render other than the one diff showed" refused "$work/other.yaml" RENDER_DIGEST="$want" &&
  { check "nothing installed" "$(grep -c '^helm ' "$work/log")" 0
    [[ "$out" == *"$want"* && "$out" == *diff* ]] && ok "the refusal says which render diff showed" || fail "refusal: [$out]"; }
applysh "refuses with no render digest" refused "$work/render.yaml" &&
  check "nothing installed without a digest" "$(grep -c '^helm ' "$work/log")" 0
applysh "refuses another kube context" refused "$work/render.yaml" RENDER_DIGEST="$want" STUB_CONTEXT=gke_prod &&
  check "nothing installed in another context" "$(grep -c '^helm ' "$work/log")" 0
applysh "refuses without the operator's image" refused "$work/render.yaml" RENDER_DIGEST="$want" STUB_NO_IMAGE=1 &&
  { check "nothing installed without the image" "$(grep -c '^helm ' "$work/log")" 0
    [[ "$out" == *"images job"* ]] && ok "the refusal names the images job" || fail "no image: [$out]"; }
applysh "refuses while a service's image is not built" refused "$work/render.yaml" RENDER_DIGEST="$want" STUB_UNBUILT=1 &&
  check "nothing installed without every service's image" "$(grep -c '^helm ' "$work/log")" 0
applysh "fails when the operator does not come up" refused "$work/render.yaml" RENDER_DIGEST="$want" STUB_HELM_FAILS=1 &&
  { [[ "$out" == *"operator| waiting for tenant namespace"* ]] && ok "it shows the operator's log" || fail "helm failed: [$out]"; }
applysh "fails when the operator applies another render" refused "$work/render.yaml" RENDER_DIGEST="$want" \
    STUB_APPLIED="$work/other.yaml" &&
  { [[ "$out" == *"has not applied render $want"* && "$out" == *"$other"* && "$out" == *"operator| "* ]] &&
      ok "it says which render the operator's release is, and shows the operator's log" || fail "other render: [$out]"; }
applysh "fails when the operator never applies" refused "$work/render.yaml" RENDER_DIGEST="$want" &&
  { [[ "$out" == *"has not applied render $want"*"not deployed"* ]] && ok "it says the release is not deployed" ||
      fail "never applied: [$out]"; }
[[ "$out" == *"operator| waiting for tenant namespace"* && "$out" != *"token exchange failed"* && "$out" != *"identity not ready"* && "$out" != *"registry creds"* ]] &&
  ok "the operator's log is shown without the lines it repeats while it waits" || fail "the log's repeated lines: [$out]"
[[ "$out" == *"release schematic: revision 3 pending-upgrade 2026-11-27T11:01:00Z"* ]] &&
  ok "it lists the release's revisions with their status" || fail "the release's revisions: [$out]"
applysh "an older revision of this render is not this apply" refused "$work/render.yaml" RENDER_DIGEST="$want" \
  STUB_APPLIED="$work/other.yaml" STUB_OLDER="$work/render.yaml"
cp "$tree/deploy/bootstrap/operator.yaml" "$work/operator.yaml.keep"
printf 'tenants: []\n' > "$tree/deploy/bootstrap/operator.yaml"
applysh "refuses a config with no deployment" refused "$work/render.yaml" RENDER_DIGEST="$want" &&
  check "nothing installed with no deployment" "$(grep -c '^helm ' "$work/log")" 0
cp "$work/operator.yaml.keep" "$tree/deploy/bootstrap/operator.yaml"

# ---- deploy/operator-post-render.sh, on a render shaped as the operator chart's (helm/, deployment set).
chart_render() { # optional bundle init container name; omit for uni-config
  cat <<EOF
apiVersion: v1
kind: ServiceAccount
metadata:
  name: operator
  namespace: tac-seatrials
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: schematic-operator
  namespace: tac-seatrials
spec:
  template:
    spec:
      serviceAccountName: operator
EOF
  if [ "$#" -gt 0 ]; then
    cat <<EOF
      volumes:
      - name: config-bundle
        secret:
          secretName: schematic-operator-bundle
      initContainers:
      - name: $1
        image: busybox:latest
EOF
  fi
  cat <<EOF
      containers:
      - name: schematic-operator
        image: $image
EOF
}
post_refuses() { # description, expected object and optional container name in stderr
  local err
  if err=$("$tree/deploy/operator-post-render.sh" 2>&1 >/dev/null); then
    fail "$1: render passed"
  elif [[ "$err" == *"$2"* && "$err" == *"${3:-}"* ]]; then
    ok "$1"
  else
    fail "$1: unexpected stderr [$err]"
  fi
}
pinned=$(sed -n 's/^operator_init_image: *//p' "$here/../images/pins.yaml")
check "operator_init_image is busybox, pinned by digest" \
  "$(sed -n 's/^docker\.io\/library\/busybox:[0-9.]*@\(sha256:[0-9a-f]\{64\}\)$/pinned/p' <<<"$pinned")" pinned
post=$(chart_render extract-config | "$tree/deploy/operator-post-render.sh" 2>&1)
status=$?
check "post-render passes the chart's render" "$status" 0
check "the init container runs the pinned image" \
  "$(yq 'select(.kind == "Deployment") | .spec.template.spec.initContainers[0].image' <<<"$post")" "$pinned"
check "the operator's own image is left as it is" \
  "$(yq 'select(.kind == "Deployment") | .spec.template.spec.containers[0].image' <<<"$post")" "$image"
check "the chart's objects are kept, the Role and its binding added, in the platform namespace" \
  "$(yq -N '.kind + "/" + .metadata.namespace + "/" + .metadata.name' <<<"$post" | xargs)" \
  "ServiceAccount/tac-seatrials/operator Deployment/tac-seatrials/schematic-operator Role/tac-seatrials/schematic-operator RoleBinding/tac-seatrials/schematic-operator"
check "the binding is the operator's account, to that Role" \
  "$(yq 'select(.kind == "RoleBinding") | .roleRef.name + " " + .subjects[0].kind + " " + .subjects[0].namespace + "/" + .subjects[0].name' <<<"$post")" \
  "schematic-operator ServiceAccount tac-seatrials/operator"
check "the Role grants nothing cluster-wide and no wildcard" \
  "$(yq ea '[select(.kind == "Role") | .rules[] | (.apiGroups[], .resources[], .verbs[]) | select(test("^([*]|namespaces|nodes)$"))] | length' <<<"$post")" 0
post_refuses "post-render refuses a bundled chart with no init container to pin" extract-config < <(chart_render renamed)

chart_render > "$work/uni.yaml"
chart_render extract-config > "$work/bundle.yaml"
post=$("$tree/deploy/operator-post-render.sh" < "$work/uni.yaml")
check "post-render passes the uni-config chart" "$?" 0
check "uni-config keeps the chart objects and adds the platform Role and RoleBinding" \
  "$(yq -N '.kind + "/" + .metadata.namespace + "/" + .metadata.name' <<<"$post" | xargs)" \
  "ServiceAccount/tac-seatrials/operator Deployment/tac-seatrials/schematic-operator Role/tac-seatrials/schematic-operator RoleBinding/tac-seatrials/schematic-operator"
check "the uni-config Deployment is unchanged" \
  "$(yq 'select(.kind == "Deployment")' <<<"$post")" "$(yq 'select(.kind == "Deployment")' "$work/uni.yaml")"
post_refuses "uni-config refuses a tagged operator image" Deployment/schematic-operator operator-main < <(
  sed -e 's/- name: schematic-operator/- name: operator-main/' -e "s|$image|registry/operator:0.1|" "$work/uni.yaml")

pod='.spec.template.spec'
deployment='select(.kind == "Deployment")'
post_refuses "the bundle refuses an extra tagged init container" Deployment/schematic-operator prepare < <(
  yq "($deployment | $pod.initContainers) += [{\"name\": \"prepare\", \"image\": \"busybox:1.36\"}]" "$work/bundle.yaml")
post_refuses "the bundle refuses duplicate extract-config containers" extract-config < <(
  yq "($deployment | $pod.initContainers) |= . + ." "$work/bundle.yaml")
post=$(yq "del($deployment | $pod.volumes)" "$work/bundle.yaml" | "$tree/deploy/operator-post-render.sh")
check "extract-config is pinned even without a bundle volume" \
  "$(yq "$deployment | $pod.initContainers[0].image" <<<"$post")" "$pinned"

for kind in Job CronJob; do
  template='{"template": {"spec": {"containers": [{"name": "worker", "image": strenv(WORKER_IMAGE)}]}}}'
  if [ "$kind" = CronJob ]; then template="{\"jobTemplate\": {\"spec\": $template}}"; fi
  for worker_image in busybox:1.36 "$pinned"; do
    { cat "$work/bundle.yaml"; echo ---
      KIND="$kind" WORKER_IMAGE="$worker_image" yq -n \
        "{\"apiVersion\": \"batch/v1\", \"kind\": strenv(KIND), \"metadata\": {\"name\": \"cleanup\"}, \"spec\": $template}"
    } > "$work/with-job.yaml"
    if [ "$worker_image" = "$pinned" ]; then
      "$tree/deploy/operator-post-render.sh" < "$work/with-job.yaml" > /dev/null
      check "post-render accepts a pinned $kind" "$?" 0
    else
      post_refuses "post-render refuses a tagged $kind" "$kind/cleanup" worker < "$work/with-job.yaml"
    fi
  done
done
post_refuses "post-render refuses an ephemeral container with no image" Pod/debugger debug-shell < <(
  cat "$work/bundle.yaml"; echo ---
  echo '{kind: Pod, metadata: {name: debugger}, spec: {ephemeralContainers: [{name: debug-shell}]}}')
post_refuses "post-render requires the schematic-operator Deployment" Deployment schematic-operator < <(
  sed 's/^  name: schematic-operator$/  name: other/' "$work/bundle.yaml")
post_refuses "post-render refuses two schematic-operator Deployments" Deployment schematic-operator < <(
  cat "$work/bundle.yaml"; echo ---; yq "$deployment" "$work/uni.yaml")

if [ "$failures" -gt 0 ]; then
  echo "$failures failed"; exit 1
fi
echo "all passed"
