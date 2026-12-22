#!/usr/bin/env bash
# Copyright (c) 2026 Jody Scott
# SPDX-License-Identifier: Apache-2.0
# Requires Linux with tmpfs at /dev/shm and GNU stat for UniConfig expansion.
#
# Tests deploy/apply.sh against stub kubectl, helm, git, operator and
# images/build.sh: it applies only the render diff showed (#34), and only
# through the operator in cluster (#76): it installs the operator's chart in the
# platform namespace, by the image's digest, with the config directory as the
# chart's bundle, never runs the CLI's own apply, reaches a tenant namespace
# only to list its pods (#85), and passes only once the operator's release is
# that render. With UNI_CONFIG_DIGEST (#28) it applies the document
# deploy/uniconfig.sh hands over as the Secret uni-config before Helm, with no
# config.* value, and creates nothing on another digest or a chart whose operator
# is in another namespace, or whose one container named schematic-operator does
# not run the operator image, started as the supported chart starts it (no
# command, its three literal args: a shell wrapper, a $(VAR) path or any other
# list is refused), and read that Secret's key at the path its
# --uni-config argument names, from the supported chart's one literal volume
# (one item, key and path uni-config; a further key, a mode, a defaultMode or
# no items is refused), in the chart's render as an install and as an
# upgrade alike, or that renders a Secret uni-config of its own, in a List or
# not, with an empty namespace or its name, and shows none
# of kubectl's own stderr on that Secret, failed or not, none of helm's own
# output on the chart (a render that fails included), and none of the
# operator's log once it has that
# Secret (a chart that does not come up, a release that is not the render in
# time); and as helm's post-renderer it refuses the render helm makes for the
# release when that lacks the mount or holds such a Secret: in helm's server
# dry run, before the Secret, and again in the install, after it (that order
# is open, not atomic); it runs none of the chart's hooks (helm shows its
# post-renderer none), refuses a chart with one, refuses a mount
# path that is not canonical (/./ and the like), and takes its post-renderer
# mode from an argument, so an inherited UNI_CONFIG_RENDER_REFUSAL selects
# nothing; the inputs are synthetic and nothing leaves this machine. And
# deploy/operator-post-render.sh: the chart's init container pinned, the
# operator's Role in the platform namespace added. Needs bash, jq, yq, gzip
# and GNU tar.
#
# And the fresh install (#157): apply.sh changes nothing without the kernel
# installation marker as the operator writes it, established
# (deploy/kernel-installation.sh), on either path; and deploy/install-source.sh
# hands that install the document diff recorded, as one immutable Secret it
# only ever creates, printing its identity and nothing of its content.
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
cp "$here/apply.sh" "$here/namespaces.sh" "$here/operator-post-render.sh" "$here/operator-role.yaml" "$here/uniconfig.sh" "$tree/deploy/"
cp "$here/kernel-installation.sh" "$here/install-source.sh" "$tree/deploy/"
cp "$here/../images/pins.yaml" "$tree/images/"
printf 'deployment: seatrials\ntenants: [alpha]\ntenant_ids: {alpha: 741kqltx}\n' > "$tree/deploy/bootstrap/operator.yaml"
echo 'pki: SEKRIT' > "$tree/deploy/bootstrap/crypto.yaml"
echo 'cluster_id: fixture-cluster' > "$tree/deploy/bootstrap/services/kernel.yaml"
echo 'oauth: {}' > "$tree/deploy/bootstrap/tenants/alpha/oauth.yaml"
echo 'generated' > "$tree/deploy/bootstrap/configs/kernel.yaml"

cat > "$tree/bin/schematic-operator" <<'EOF'
#!/usr/bin/env bash
echo "operator $*" >> "$STUB_LOG"
dir=
if [ "$1" = --dir ]; then dir=$2; shift 2; fi
case "$*" in
  generate) ;;
  init-opa)
    mkdir -p "$dir/services/opa/tenants"
    echo 'synthetic' > "$dir/services/opa/tenants/namespace.rego" ;;
  # It renders with the config directory's images.yaml, logged.
  "apply --dry-run") echo "images.yaml: $(tr '\n' ' ' < "$SCHEMATIC_OPERATOR_DIR/images.yaml" 2>&1)" >> "$STUB_LOG"; cat "$STUB_MANIFEST" ;;
  "--uni-config - apply --dry-run")
    echo "render input sha256:$(sha256sum | cut -d' ' -f1)" >> "$STUB_LOG"
    if [ -n "${STUB_RENDER_FAIL:-}" ]; then
      echo "expansion $(mktemp "$TMPDIR/expansion.XXXXXXXX")" >> "$STUB_LOG"
    fi
    [ -z "${STUB_RENDER_FAIL:-}" ] || { echo SEKRIT >&2; cat "$STUB_MANIFEST"; exit 1; }
    cat "$STUB_MANIFEST" ;;
  # The uni-config, as deploy/uniconfig_test.sh's stub: the settings and images of the directory it is given, with
  # the two secrets named in the environment; every document validates; the digest covers only the public record.
  "uni-config assemble --crypto-from-env "*" --secret-from-env oauth_apple_signin_key_p8="*)
    crypto=$4 apple=${6#*=}
    echo "settings:"; sed 's/^/  /' "$dir/operator.yaml"
    echo "images:"; sed 's/^/  /' "$dir/images.yaml"
    echo "secrets:"; echo "  crypto: ${!crypto}"; echo "  oauth_apple_signin_key_p8: ${!apple}" ;;
  "validate -") cat > /dev/null ;;
  "uni-config digest -") echo "sha256:$(sed '/^secrets:/,$d' | sha256sum | cut -d' ' -f1)" ;;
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
# file) in $STUB_STATE, unless STUB_HELM_FAILS. `template` is the chart's
# render, shaped as the operator#17 candidate's (f5c1e9d): the Deployment in
# the release namespace, its operator container (the image it is given) with
# no command and the args --dir=/config/uni-config, --home=/tmp,
# --uni-config=/etc/schematic/uni-config/uni-config, mounting the Secret
# uni-config at /etc/schematic/uni-config, from a volume of exactly one item
# (key uni-config, path uni-config) and no mode. STUB_CHART_NO_ITEMS is that
# volume with no items, STUB_CHART_EXTRA_ITEM a second item of that key and
# path, STUB_CHART_ITEM_MODE the first item's mode, STUB_CHART_DEFAULT_MODE the
# volume's defaultMode, STUB_CHART_SECOND_VOLUME a second, unmounted volume of
# the Secret that asks for a key missing. STUB_CHART_COMMAND is a container
# with a command: shell, a /bin/sh -c wrapper whose last entry, the shell's $0,
# is the option, and no args; entrypoint, a command beside the supported args.
# STUB_CHART_EXTRA_ARG is a fourth argument, STUB_CHART_ENV (NAME=VALUE) an env
# var of the container. Or, with STUB_CHART_NO_UNI, a chart
# from before it did; with STUB_CHART_SIDECAR_UNI, one where only a sidecar of
# another image mounts it; with STUB_CHART_HELPER_UNI, one where only a helper
# of the operator's image does. STUB_CHART_OPERATOR_IMAGE is another image for
# the container named schematic-operator. STUB_CHART_NAMESPACE is the Deployment's
# namespace (STUB_CHART_NO_NAMESPACE: it names none), STUB_CHART_ARG the path
# the argument names, STUB_CHART_ITEMS_KEY another key for the volume's one
# item (at doc.yaml, or STUB_CHART_ITEMS_PATH), STUB_CHART_SUBPATH the
# mount's subPath, STUB_CHART_EXTRA_MOUNT the path a further volume (extra, an
# emptyDir) is mounted at beside the Secret's mount. STUB_CHART_UNI_ONLY_ON
# (install or upgrade) is a chart that mounts the Secret only in that render,
# as one whose mount is inside {{ if .Release.IsInstall }}: the render is an
# upgrade's when it is given --is-upgrade=true. STUB_CHART_SECRET is a chart
# that also renders a Secret uni-config of its own, with dummy stringData, in
# the release namespace: at the top level (1), at the top level with its
# namespace the empty string (empty), or as the one item of a v1 List
# appended to the render (list). STUB_TEMPLATE_FAILS is a `template` that
# renders nothing, says SYNTHETIC_HELM_DIAGNOSTIC on stderr and exits 1.
# On an install
# it says when a file under STUB_SCAN (apply.sh's temporary directory) holds a
# secret, and, as a real helm, says something on stdout and stderr, failed or
# not: SYNTHETIC_HELM_NOTES and SYNTHETIC_HELM_DIAGNOSTIC, harmless sentinels
# for what it might quote. When it is given --post-renderer-args (apply.sh as
# its own post-renderer) it pipes the chart's render through the post-renderer
# with those arguments first, as helm does, keeps the result in STUB_POST, and
# fails, with nothing stored, when the post-renderer does. As Helm 3, it keeps
# the chart's hooks from the post-renderer: `template` prints them after the
# rest, and an install that is no dry run and is not given --no-hooks runs
# them, which here is a line "helm hook ran" in the log and the word hook in
# STUB_SECRET, a simulated write over the Secret. STUB_CHART_HOOK is a chart
# with a hook ConfigMap in every render; STUB_ACTUAL_HOOK_SECRET one whose
# hook is a Secret uni-config that only helm's render for the release holds
# (behind a lookup), which neither `template` nor the post-renderer sees.
# That render is the one helm makes for
# the release, in the server dry run (--dry-run=server: post-rendered, nothing
# kept or stored; STUB_DRY_FAILS fails it after that, with the diagnostic) and
# in the install alike: with STUB_ACTUAL_NO_MOUNT it lacks the mount, unlike
# `template`'s two (a chart whose render depends on the cluster, which `helm
# template` cannot see), and with STUB_ACTUAL_SECRET (1 or list) it alone
# holds the chart's own Secret. STUB_REAL_NO_MOUNT is the install's render
# alone lacking the mount, after a dry run that had it (the cluster changed
# between the two).
cat > "$work/bin/helm" <<'EOF'
#!/usr/bin/env bash
printf 'helm' >> "$STUB_LOG"; printf ' [%s]' "$@" >> "$STUB_LOG"; echo >> "$STUB_LOG"
image= ns= prev= post= kind=install dry= nohooks= postargs=()
for a in "$@"; do
  case "$a" in operator.image=*) image=${a#operator.image=} ;; --is-upgrade=true) kind=upgrade ;; --dry-run=server) dry=1 ;;
    --no-hooks) nohooks=1 ;; esac
  [ "$prev" != --namespace ] || ns=$a
  [ "$prev" != --post-renderer ] || post=$a
  [ "$prev" != --post-renderer-args ] || postargs+=("$a")
  prev=$a
done
hooks() {
  [ -z "${STUB_CHART_HOOK:-}" ] ||
    printf -- '---\napiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: hooked\n  annotations:\n    helm.sh/hook: pre-install,pre-upgrade\n'
  [ "$kind" != actual ] || [ -z "${STUB_ACTUAL_HOOK_SECRET:-}" ] ||
    printf -- '---\napiVersion: v1\nkind: Secret\nmetadata:\n  name: uni-config\n  namespace: %s\n  annotations:\n    helm.sh/hook: pre-install,pre-upgrade\nstringData:\n  uni-config: dummy\n' "$ns"
}
args() {
  if [ "${STUB_CHART_COMMAND:-}" = shell ]; then
    printf '        command:\n        - /bin/sh\n        - -c\n        - exec /app/schematic-operator\n        - --uni-config=/etc/schematic/uni-config/uni-config\n'
    return 0
  fi
  [ "${STUB_CHART_COMMAND:-}" != entrypoint ] || printf '        command:\n        - /app/schematic-operator\n'
  printf '        args:\n        - --dir=/config/uni-config\n        - --home=/tmp\n        - --uni-config=%s\n' \
    "${STUB_CHART_ARG:-/etc/schematic/uni-config/uni-config}"
  [ -z "${STUB_CHART_EXTRA_ARG:-}" ] || printf '        - %s\n' "$STUB_CHART_EXTRA_ARG"
  [ -z "${STUB_CHART_ENV:-}" ] ||
    printf '        env:\n        - name: %s\n          value: %s\n' "${STUB_CHART_ENV%%=*}" "${STUB_CHART_ENV#*=}"
}
mount() {
  [ "${STUB_CHART_UNI_ONLY_ON:-$kind}" = "$kind" ] || return 0
  [ "$kind" != actual ] || [ -z "${STUB_ACTUAL_NO_MOUNT:-}" ] || return 0
  [ "$kind" != actual ] || [ -n "$dry" ] || [ -z "${STUB_REAL_NO_MOUNT:-}" ] || return 0
  printf '        volumeMounts:\n        - name: uni-config\n          mountPath: %s\n          readOnly: true\n' "${STUB_CHART_MOUNT_PATH:-/etc/schematic/uni-config}"
  [ -z "${STUB_CHART_SUBPATH:-}" ] || printf '          subPath: %s\n' "$STUB_CHART_SUBPATH"
  [ -z "${STUB_CHART_EXTRA_MOUNT:-}" ] || printf '        - name: extra\n          mountPath: %s\n' "$STUB_CHART_EXTRA_MOUNT"
}
chart() {
  local own=${STUB_CHART_SECRET:-}
  [ "$kind" != actual ] || own=${own:-${STUB_ACTUAL_SECRET:-}}
  printf 'apiVersion: v1\nkind: ServiceAccount\nmetadata:\n  name: operator\n---\n'
  [ "$own" != 1 ] ||
    printf 'apiVersion: v1\nkind: Secret\nmetadata:\n  name: uni-config\n  namespace: %s\nstringData:\n  uni-config: dummy\n---\n' "$ns"
  [ "$own" != empty ] ||
    printf 'apiVersion: v1\nkind: Secret\nmetadata:\n  name: uni-config\n  namespace: ""\nstringData:\n  uni-config: dummy\n---\n'
  printf 'apiVersion: apps/v1\nkind: Deployment\nmetadata:\n  name: schematic-operator\n'
  [ -n "${STUB_CHART_NO_NAMESPACE:-}" ] || printf '  namespace: %s\n' "${STUB_CHART_NAMESPACE:-$ns}"
  printf 'spec:\n  template:\n    spec:\n'
  printf '      containers:\n      - name: schematic-operator\n        image: %s\n' "${STUB_CHART_OPERATOR_IMAGE:-$image}"
  [ -n "${STUB_CHART_NO_UNI:-}" ] || args
  [ -n "${STUB_CHART_NO_UNI:-}${STUB_CHART_SIDECAR_UNI:-}${STUB_CHART_HELPER_UNI:-}" ] || mount
  if [ -n "${STUB_CHART_SIDECAR_UNI:-}" ]; then
    printf '      - name: sidecar\n        image: registry.invalid/sidecar@sha256:%064d\n' 0; args; mount
  fi
  if [ -n "${STUB_CHART_HELPER_UNI:-}" ]; then
    printf '      - name: helper\n        image: %s\n' "$image"; args; mount
  fi
  if [ -z "${STUB_CHART_NO_UNI:-}" ]; then
    printf '      volumes:\n      - name: uni-config\n        secret:\n          secretName: uni-config\n'
    [ -z "${STUB_CHART_DEFAULT_MODE:-}" ] || printf '          defaultMode: %s\n' "$STUB_CHART_DEFAULT_MODE"
    if [ -z "${STUB_CHART_NO_ITEMS:-}" ]; then
      local path=${STUB_CHART_ITEMS_PATH:-${STUB_CHART_ITEMS_KEY:+doc.yaml}}
      printf '          items:\n          - key: %s\n            path: %s\n' "${STUB_CHART_ITEMS_KEY:-uni-config}" "${path:-uni-config}"
      [ -z "${STUB_CHART_ITEM_MODE:-}" ] || printf '            mode: %s\n' "$STUB_CHART_ITEM_MODE"
      [ -z "${STUB_CHART_EXTRA_ITEM:-}" ] ||
        printf '          - key: %s\n            path: %s\n' "$STUB_CHART_EXTRA_ITEM" "$STUB_CHART_EXTRA_ITEM"
    fi
    [ -z "${STUB_CHART_SECOND_VOLUME:-}" ] ||
      printf '      - name: second\n        secret:\n          secretName: uni-config\n          items:\n          - key: missing\n            path: missing\n'
    [ -z "${STUB_CHART_EXTRA_MOUNT:-}" ] || printf '      - name: extra\n        emptyDir: {}\n'
  fi
  [ "$own" != list ] ||
    printf -- '---\napiVersion: v1\nkind: List\nitems:\n- apiVersion: v1\n  kind: Secret\n  metadata:\n    name: uni-config\n    namespace: %s\n  stringData:\n    uni-config: dummy\n' "$ns"
}
if [ "$1" = template ]; then
  [ -z "${STUB_TEMPLATE_FAILS:-}" ] || { echo "Error: template: SYNTHETIC_HELM_DIAGNOSTIC" >&2; exit 1; }
  chart; hooks; exit 0
fi
[ "$1 $2" = "upgrade --install" ] || { echo "unexpected helm $*" >&2; exit 3; }
[ -z "${STUB_SCAN:-}" ] || ! grep -rqs SEKRIT "$STUB_SCAN" || echo "a secret is in a file under $STUB_SCAN" >> "$STUB_LOG"
for a in "$@"; do case "$a" in config.bundle=*) cp "${a#config.bundle=}" "$STUB_BUNDLE" ;; esac; done
echo "SYNTHETIC_HELM_NOTES"
if [ "${#postargs[@]}" -gt 0 ]; then
  kind=actual
  posted=$STUB_POST
  [ -z "$dry" ] || posted=/dev/null
  chart | "$post" "${postargs[@]}" > "$posted" ||
    { [ -n "$dry" ] || rm -f "$STUB_POST"
      echo "Error: error while running post render on files: SYNTHETIC_HELM_DIAGNOSTIC" >&2; exit 1; }
fi
if [ -n "$dry" ]; then
  [ -z "${STUB_DRY_FAILS:-}" ] || { echo "Error: dry run: SYNTHETIC_HELM_DIAGNOSTIC" >&2; exit 1; }
  exit 0
fi
[ -n "$nohooks" ] || [ -z "$(hooks)" ] || { echo "helm hook ran" >> "$STUB_LOG"; echo hook > "$STUB_SECRET"; }
[ -z "${STUB_HELM_FAILS:-}" ] || { echo "Error: context deadline exceeded SYNTHETIC_HELM_DIAGNOSTIC" >&2; exit 1; }
release() { jq -n --rawfile m "$1" '{name: "schematic", manifest: $m}' | gzip | base64 -w0; }
[ -z "${STUB_APPLIED:-}" ] || { release "$STUB_APPLIED" > "$STUB_STATE"; release "$STUB_OLDER" > "$STUB_STATE.old"; }
EOF
# kubectl: the context, helm's release secrets (the stored release, encoded as
# helm stores it: base64 of its gzipped JSON, base64 again as Secret data), the
# operator's logs, the pods. And the Secret uni-config: its manifest from the
# document on stdin, and of what is applied only the object, its keys, the
# document's digest and how many secrets it holds, in $STUB_SECRET. With
# STUB_CREATE_FAILS or STUB_APPLY_FAILS that call discards its stdin, says
# SYNTHETIC_DIAGNOSTIC on stderr (a harmless sentinel for what a real kubectl
# might quote) and fails, having made nothing; with STUB_KUBECTL_TRACE both
# calls say SYNTHETIC_TRACE on stderr and carry on. The operator's log begins
# with SYNTHETIC_OPERATOR_DIAGNOSTIC, a sentinel for what an operator that has
# read the document might log.
# The marker is the ConfigMap in the file STUB_MARKER, none when it is empty,
# and the refusal of a kubectl that cannot read it when there is no such file.
# `create -n NS -f - -o json` is the API server's create of the installer's source:
# it keeps the manifest in STUB_SOURCE and answers with the stored object, as
# STUB_ANSWER (a jq filter) alters it. STUB_SOURCE_EXISTS refuses it, and
# STUB_SOURCE_LOST stores it but loses the answer.
cat > "$work/bin/kubectl" <<'EOF'
#!/usr/bin/env bash
echo "kubectl $*" >> "$STUB_LOG"
case "$*" in
  "get configmap kernel-installation -n tac-seatrials --ignore-not-found -o json")
    cat "$STUB_MARKER" 2>/dev/null || { echo "SYNTHETIC_DIAGNOSTIC forbidden" >&2; exit 1; } ;;
  "get secret -n tac-seatrials -l owner=helm,name=schematic,status=deployed -o name")
    [ -z "${STUB_RELEASE_FORBIDDEN:-}" ] || { echo "SYNTHETIC_DIAGNOSTIC forbidden" >&2; exit 1; }
    [ -n "${STUB_NO_RELEASE:-}" ] || echo secret/sh.helm.release.v1.schematic.v1 ;;
  "create secret generic uni-config-install -n tac-seatrials --type=Opaque --from-file=uni-config=/dev/stdin --dry-run=client -o json")
    [ -z "${STUB_CREATE_FAILS:-}" ] || { cat > /dev/null; echo "SYNTHETIC_DIAGNOSTIC create" >&2; exit 1; }
    jq -Rs '{apiVersion: "v1", kind: "Secret", metadata: {name: "uni-config-install", namespace: "tac-seatrials"}, type: "Opaque", data: {"uni-config": @base64}}' ;;
  "create -n tac-seatrials -f - -o json")
    [ -z "${STUB_SOURCE_EXISTS:-}" ] || { cat > /dev/null; echo "SYNTHETIC_DIAGNOSTIC AlreadyExists" >&2; exit 1; }
    cat > "$STUB_SOURCE"
    [ -z "${STUB_SOURCE_LOST:-}" ] || { cat "$STUB_SOURCE" >&2; exit 1; }
    jq '.metadata += {uid: "11111111-2222-4333-8444-555555555555", resourceVersion: "4242"} | '"${STUB_ANSWER:-.}" "$STUB_SOURCE" ;;
  "config current-context") echo "${STUB_CONTEXT:-gke_tacplus-dev_us-central1-a_dev}" ;;
  "create secret generic uni-config -n tac-seatrials --from-file=uni-config=/dev/stdin --dry-run=client -o yaml")
    [ -z "${STUB_KUBECTL_TRACE:-}" ] || echo "+ SYNTHETIC_TRACE create" >&2
    [ -z "${STUB_CREATE_FAILS:-}" ] || { cat > /dev/null; echo "SYNTHETIC_DIAGNOSTIC create" >&2; exit 1; }
    jq -Rs '{apiVersion: "v1", kind: "Secret", metadata: {name: "uni-config", namespace: "tac-seatrials"}, data: {"uni-config": @base64}}' ;;
  "apply -f -")
    [ -z "${STUB_KUBECTL_TRACE:-}" ] || echo "+ SYNTHETIC_TRACE apply" >&2
    [ -z "${STUB_APPLY_FAILS:-}" ] || { cat > /dev/null; echo "SYNTHETIC_DIAGNOSTIC apply" >&2; exit 1; }
    manifest=$(cat)
    doc=$(jq -r '.data["uni-config"] | @base64d' <<<"$manifest")
    echo "$(jq -r '.kind + "/" + .metadata.namespace + "/" + .metadata.name + " " + (.data | keys | join(","))' <<<"$manifest")" \
      "sha256:$(printf '%s\n' "$doc" | sha256sum | cut -d' ' -f1) $(grep -c SEKRIT <<<"$doc")" > "$STUB_SECRET" ;;
  "get secret -n tac-seatrials -l owner=helm,name=schematic,status=deployed -o json")
    if [ -s "$STUB_STATE" ]; then
      # Revision 10 is the operator's apply; 9, listed after it, is an older render.
      jq -n --arg r "$(base64 -w0 < "$STUB_STATE")" --arg o "$(base64 -w0 < "$STUB_STATE.old")" \
        '{items: [{metadata: {labels: {version: "10"}}, data: {release: $r}}, {metadata: {labels: {version: "9"}}, data: {release: $o}}]}'
    else echo '{"items": []}'; fi ;;
  "get secret -n tac-seatrials -l owner=helm,name=schematic -o json")
    echo '{"items": [{"metadata": {"labels": {"version": "3", "status": "pending-upgrade"}, "creationTimestamp": "2026-11-27T11:01:00Z"}}]}' ;;
  "logs -n tac-seatrials deployment/schematic-operator "*) echo "SYNTHETIC_OPERATOR_DIAGNOSTIC"
    echo "waiting for tenant namespace tac-seatrials-741kqltx"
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

# The marker as the operator writes it (its pkg/bootstrap/installation.go markerDocument, validMarkerObject).
marker='{"version":1,"phase":"established","installation_id":"aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee","volume_id":"99999999-8888-4777-8666-555555555555"}'
jq -n --arg m "$marker" '{apiVersion: "v1", kind: "ConfigMap", metadata: {name: "kernel-installation", namespace: "tac-seatrials",
  uid: "12121212-3434-4565-8787-909090909090", resourceVersion: "17"}, data: {"marker.json": $m}}' > "$work/established.json"

# applysh NAME WANT(applied|refused) MANIFEST [ENV=VALUE...]: runs apply.sh; $out, $status, the calls in $work/log.
applysh() {
  local name=$1 want=$2 manifest=$3
  shift 3
  : > "$work/log"; rm -f "$work/state" "$work/state.old" "$work/bundle" "$work/secret" "$work/post"
  out=$(env -u RENDER_DIGEST -u UNI_CONFIG_DIGEST PATH="$work/bin:$PATH" STUB_LOG="$work/log" \
    STUB_MANIFEST="$manifest" STUB_IMAGE="$image" STUB_POST="$work/post" STUB_MARKER="$work/established.json" \
    STUB_STATE="$work/state" STUB_OLDER="$work/other.yaml" STUB_BUNDLE="$work/bundle" STUB_SECRET="$work/secret" \
    OPERATOR_APPLY_TIMEOUT=2 OPERATOR_APPLY_INTERVAL=0 "$@" \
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
    "tac-seatrials tac-seatrials-00000002 tac-seatrials-741kqltx"
  [[ "$out" == *"pods in tac-seatrials-741kqltx:"*"stratum-tac-seatrials-741kqltx-0 1/1 Running"* ]] &&
    ok "each tenant namespace's pods are shown under its name" || fail "the tenant pod table: [$out]"
  check "without UNI_CONFIG_DIGEST nothing of the uni-config runs: no chart render, no assembly, no Secret" \
    "$(grep -cE '^helm \[template\]|^kubectl (create|apply) |uni-config' "$work/log") $([ -e "$work/secret" ] && echo made || echo none)" "0 none"
  check "nor is helm given --no-hooks or --post-renderer-args: the config directory's install is as it was" \
    "$(grep -cE 'no-hooks|post-renderer-args' "$work/log")" 0
  rendered=$(grep -n -m1 '^operator apply --dry-run$' "$work/log" | cut -d: -f1)
  installed=$(grep -n -m1 '^helm ' "$work/log" | cut -d: -f1)
  [ "${rendered:-0}" -gt 0 ] && [ "$rendered" -lt "${installed:-0}" ] && ok "the render is checked before anything is installed" ||
    fail "the render is checked at line [$rendered], the install at [$installed]"
fi
check "each platform workload's rollout is waited for, after the operator applied and before the pod table" \
  "$(grep -E '^kubectl (rollout status|get pods -n tac-seatrials$)' "$work/log" | sed 's/ --timeout=[0-9]*s//' | xargs)" \
  "kubectl rollout status -n tac-seatrials statefulset.apps/kernel kubectl rollout status -n tac-seatrials deployment.apps/coop0 kubectl get pods -n tac-seatrials"
# The post-renderer mode is an argument, never the environment: with only the variable an earlier draft read
# inherited (the review of 2026-12-14: status 1, no helm call), the config directory's path installs as ever. The
# run above, without it, is the paired control. applysh no longer clears the variable, which hid this.
applysh "the config directory's path ignores an inherited UNI_CONFIG_RENDER_REFUSAL" applied "$work/render.yaml" \
    RENDER_DIGEST="$want" STUB_APPLIED="$work/render.yaml" UNI_CONFIG_RENDER_REFUSAL="$work/refusal" &&
  check "helm installs the chart once, through operator-post-render.sh, and nothing is written to that file" \
    "$(grep -c '^helm \[upgrade\]' "$work/log") $(helm_arg --post-renderer) $([ -e "$work/refusal" ] && echo written || echo none)" \
    "1 $tree/deploy/operator-post-render.sh none"
applysh "a workload still rolling out is said, and the suite judges it" applied "$work/render.yaml" \
    RENDER_DIGEST="$want" STUB_APPLIED="$work/render.yaml" STUB_ROLLOUT_STUCK=1 &&
  { [[ "$out" == *"statefulset.apps/kernel has not rolled out"* ]] && ok "it names the workload" || fail "stuck: [$out]"
    check "the others are still waited for" "$(grep -c '^kubectl rollout status .*coop0' "$work/log")" 1; }
applysh "a tenant namespace the deploy account may not read fails no apply" applied "$work/render.yaml" \
    RENDER_DIGEST="$want" STUB_APPLIED="$work/render.yaml" STUB_TENANTS_FORBIDDEN=1 &&
  { [[ "$out" == *"pods in tac-seatrials-741kqltx:"*"Forbidden"* ]] && ok "it shows the refusal" || fail "forbidden: [$out]"; }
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
  { [[ "$out" == *"operator| waiting for tenant namespace"* ]] && ok "it shows the operator's log" || fail "helm failed: [$out]"
    [[ "$out" == *"the operator did not come up in tac-seatrials:"*"operator| SYNTHETIC_OPERATOR_DIAGNOSTIC"* ]] &&
      ok "the config directory's path keeps the log's every line" || fail "helm failed, the directory's diagnostics: [$out]"
    [[ "$out" == *SYNTHETIC_HELM_NOTES*SYNTHETIC_HELM_DIAGNOSTIC* ]] &&
      ok "and helm's own output, as before" || fail "helm failed, the directory's path: helm's output is not shown: [$out]"; }
applysh "fails when the operator applies another render" refused "$work/render.yaml" RENDER_DIGEST="$want" \
    STUB_APPLIED="$work/other.yaml" &&
  { [[ "$out" == *"has not applied render $want"* && "$out" == *"$other"* && "$out" == *"operator| "* ]] &&
      ok "it says which render the operator's release is, and shows the operator's log" || fail "other render: [$out]"; }
applysh "fails when the operator never applies" refused "$work/render.yaml" RENDER_DIGEST="$want" &&
  { [[ "$out" == *"has not applied render $want"*"not deployed"* ]] && ok "it says the release is not deployed" ||
      fail "never applied: [$out]"; }
[[ "$out" == *"operator| waiting for tenant namespace"* && "$out" != *"token exchange failed"* && "$out" != *"identity not ready"* && "$out" != *"registry creds"* ]] &&
  ok "the operator's log is shown without the lines it repeats while it waits" || fail "the log's repeated lines: [$out]"
[[ "$out" == *"operator| SYNTHETIC_OPERATOR_DIAGNOSTIC"* ]] &&
  ok "the config directory's path keeps the log on a timeout" || fail "timeout, the directory's diagnostics: [$out]"
[[ "$out" == *"release schematic: revision 3 pending-upgrade 2026-11-27T11:01:00Z"* ]] &&
  ok "it lists the release's revisions with their status" || fail "the release's revisions: [$out]"
applysh "an older revision of this render is not this apply" refused "$work/render.yaml" RENDER_DIGEST="$want" \
  STUB_APPLIED="$work/other.yaml" STUB_OLDER="$work/render.yaml"
cp "$tree/deploy/bootstrap/operator.yaml" "$work/operator.yaml.keep"
printf 'tenants: []\n' > "$tree/deploy/bootstrap/operator.yaml"
applysh "refuses a config with no deployment" refused "$work/render.yaml" RENDER_DIGEST="$want" &&
  check "nothing installed with no deployment" "$(grep -c '^helm ' "$work/log")" 0
cp "$work/operator.yaml.keep" "$tree/deploy/bootstrap/operator.yaml"

# ---- UNI_CONFIG_DIGEST (#28): the uni-config's document as the Secret uni-config, then the chart with no config.*.
# Synthetic inputs: the tree's crypto file (SEKRIT) and an Apple key, so the document holds two secrets. Its digest
# is deploy/uniconfig.sh's, for the images.yaml the runs above left and the registry apply.sh renders against.
conf=$tree/deploy/bootstrap
cp "$here/bootstrap/operator.yaml" "$conf/"
cp "$here/bootstrap/services/oauth.yaml" "$conf/services/"
cp -R "$here/bootstrap/tenants" "$conf/"
echo 'SEKRIT-APPLE' > "$work/apple.p8"
mkdir "$work/tmp"
unisetup=(FLEET_APPLE_KEY_P8="$work/apple.p8" TMPDIR="$work/tmp" STUB_SCAN="$work/tmp")
synthetic() {
  env -u UNI_CONFIG_DIGEST_OUT -u UNI_CONFIG_CRYPTO PATH="$work/bin:$PATH" STUB_LOG=/dev/null \
  OPERATOR="$tree/bin/schematic-operator" SCHEMATIC_OPERATOR_DIR="$tree/deploy/bootstrap" \
  SCHEMATIC_LOCAL_IMAGES="${REGISTRY:-us-central1-docker.pkg.dev/tacplus-dev/seatrials}" "${unisetup[@]}" \
  "$tree/deploy/uniconfig.sh" "$@" 2>/dev/null
}
unidigest=$(UNI_CONFIG_DIGEST= synthetic digest | sed -n 's/^uni-config //p')
# Compare full bytes at render and submission independently of the public digest.
document_hash=sha256:$(UNI_CONFIG_DIGEST=$unidigest synthetic document | sha256sum | cut -d' ' -f1)
[[ "$unidigest" =~ ^sha256:[0-9a-f]{64}$ ]] && ok "the synthetic uni-config has a digest" || fail "the synthetic uni-config's digest: [$unidigest]"
# installs: how many times helm was asked to install or upgrade the chart for real, its server dry run aside.
installs() { grep '^helm \[upgrade\]' "$work/log" | grep -vcF '[--dry-run=server]'; }
# Nothing of the uni-config reached the cluster or Helm: no Secret manifest made or applied, no install.
untouched() {
  check "$1" "$(grep -cE '^kubectl (create|apply) ' "$work/log") $(installs) $([ -e "$work/secret" ] && echo made || echo none)" "0 0 none"
}

echo '{}' > "$conf/services/kernel.yaml"
applysh "refuses a missing cluster_id" refused "$work/render.yaml" \
    RENDER_DIGEST="$want" STUB_APPLIED="$work/render.yaml" UNI_CONFIG_DIGEST="$unidigest" "${unisetup[@]}" &&
  untouched "no cluster writes without an installation ID"
[[ "$out" == *services.kernel.cluster_id* ]] && ok "apply names the missing field" || fail "apply omitted the missing field"
echo 'cluster_id: fixture-cluster' > "$conf/services/kernel.yaml"

if applysh "applies the uni-config diff validated, through the operator" applied "$work/render.yaml" \
    RENDER_DIGEST="$want" STUB_APPLIED="$work/render.yaml" UNI_CONFIG_DIGEST="$unidigest" "${unisetup[@]}"; then
  upgrade=$(grep '^helm \[upgrade\]' "$work/log" | grep -vF '[--dry-run=server]')
  check "apply renders the verified document once and skips the directory render" \
    "$(grep '^render input ' "$work/log") $(grep -c 'uni-config assemble' "$work/log") $(grep -c '^operator apply --dry-run' "$work/log")" \
    "render input $document_hash 1 0"
  check "the Secret uni-config, key uni-config, in the platform namespace is that document, secrets included" \
    "$(cat "$work/secret" 2>/dev/null)" "Secret/tac-seatrials/uni-config uni-config $document_hash 2"
  check "the chart is checked in both renders and in helm's dry run, then the Secret applied, then the chart installed" \
    "$(grep -E '^helm \[(template|upgrade)\]|^kubectl (create|apply) ' "$work/log" | cut -d' ' -f1-2 | xargs)" \
    "helm [template] helm [template] helm [upgrade] kubectl create kubectl apply helm [upgrade]"
  check "the dry run, before the Secret, is the install itself with --dry-run=server and nothing else" \
    "$(grep '^helm \[upgrade\]' "$work/log" | sed -n '1s/ \[--dry-run=server\]$//p')" "$upgrade"
  check "as an install, then as an upgrade" \
    "$(grep '^helm \[template\]' "$work/log" | grep -o '\[--is-upgrade=[^]]*\]' | xargs)" "[--is-upgrade=false] [--is-upgrade=true]"
  check "each with the values the chart is installed with, and no other" \
    "$(grep '^helm \[template\]' "$work/log" | grep -o '\[--set[^]]*\] \[[^]]*\]' | sort -u | xargs)" \
    "[--set-string] [operator.deployment=seatrials] [--set-string] [operator.image=$image] [--set-string] [operator.imagePullSecret=]"
  check "the chart is installed for the deployment by the image's digest, with no localImages" \
    "$(grep -o '\[--set-string\] \[[^]]*\]' <<<"$upgrade" | sed 's/^\[--set-string\] \[\(.*\)\]$/\1/' | sort | xargs)" \
    "operator.deployment=seatrials operator.image=$image operator.imagePullSecret="
  check "with no config.* value, file or bundle" \
    "$(grep -cE 'set-file|config\.|localImages' <<<"$upgrade") $([ -e "$work/bundle" ] && echo bundle || echo none)" "0 none"
  check "still in the platform namespace, waited for, with apply.sh itself as the post-renderer" \
    "$(grep -o '\[--namespace\] \[[^]]*\]' <<<"$upgrade") $(grep -c '\[--wait\].*\[--post-renderer\] \['"$tree"'/deploy/apply.sh\]' <<<"$upgrade")" \
    "[--namespace] [tac-seatrials] 1"
  check "in its explicit mode, by argument, and with no hook run: the dry run and the install alike" \
    "$(grep '^helm \[upgrade\]' "$work/log" | grep -F "[--post-renderer-args] [uni-config-post-render] [--post-renderer-args] [tac-seatrials] [--post-renderer-args] [$image] [--post-renderer-args] [$work/tmp/" | grep -cF '/render.refusal] [--no-hooks]')" 2
  check "which hands Helm deploy/operator-post-render.sh's output: the chart's objects, the Role and its binding" \
    "$(yq -N '.kind' "$work/post" 2>/dev/null | xargs)" "ServiceAccount Deployment Role RoleBinding"
  [[ "$out" != *SYNTHETIC_* ]] && ok "helm's own output is withheld when it passes" || fail "helm's output is shown: [$out]"
  grep -q SEKRIT "$work/log" && fail "a secret is an argument of kubectl, helm or the operator" ||
    ok "no secret is an argument of kubectl, helm or the operator"
  grep -q '^a secret is in a file' "$work/log" && fail "the document is in a file when the chart is installed" ||
    ok "no file of the apply holds the document"
  [ -z "$(ls -A "$work/tmp")" ] && ok "the apply's temporary files are removed" || fail "left behind: $(ls -A "$work/tmp")"
  [[ "$out" == *"uni-config $unidigest"* && "$out" == *"the operator applied render $want"* ]] &&
    ok "it says which uni-config, and that the operator applied the render" || fail "uni-config applied: not said: [$out]"
fi
applysh "refuses a changed document render" refused "$work/other.yaml" \
    RENDER_DIGEST="$want" STUB_APPLIED="$work/render.yaml" UNI_CONFIG_DIGEST="$unidigest" "${unisetup[@]}" &&
  { untouched "a changed render makes no writes"
    check "the differing render used the verified document" "$(grep '^render input ' "$work/log")" "render input $document_hash"; }
applysh "refuses a failed document render even if the partial output hashes correctly" refused "$work/render.yaml" \
    RENDER_DIGEST="$want" STUB_APPLIED="$work/render.yaml" UNI_CONFIG_DIGEST="$unidigest" STUB_RENDER_FAIL=1 "${unisetup[@]}" &&
  untouched "a failed render makes no writes"
expansion=$(sed -n 's/^expansion //p' "$work/log")
[[ "$expansion" = /dev/shm/*/expansion.* && ! -e "$expansion" ]] &&
  ok "failed render cleans up private expansion" || fail "failed render left expansion behind or used shared storage"
applysh "refuses a uni-config other than the one diff validated" refused "$work/render.yaml" \
    RENDER_DIGEST="$want" STUB_APPLIED="$work/render.yaml" UNI_CONFIG_DIGEST="sha256:$(printf '%064d' 0)" "${unisetup[@]}" &&
  { untouched "a digest mismatch creates no Secret, not an empty one, and installs nothing"
    [[ "$out" == *"this uni-config is $unidigest, not sha256:$(printf '%064d' 0)"* ]] &&
      ok "the refusal says which uni-config diff validated" || fail "mismatch: [$out]"; }
# An assembly input that is not there (the Apple key's file): the chart is supported, so the checks pass, and
# deploy/uniconfig.sh hands over nothing. No Secret, not an empty one, and no install.
applysh "refuses when an assembly input is missing" refused "$work/render.yaml" \
    RENDER_DIGEST="$want" STUB_APPLIED="$work/render.yaml" UNI_CONFIG_DIGEST="$unidigest" "${unisetup[@]}" \
    FLEET_APPLE_KEY_P8="$work/missing.p8" &&
  { untouched "a missing assembly input creates no Secret, not an empty one, and installs nothing"
    check "and the operator is not asked to assemble" "$(grep -c 'uni-config assemble' "$work/log")" 0
    [[ "$out" == *"the uni-config does not assemble"*"refused: no uni-config $unidigest to apply; nothing was created or changed"* ]] &&
      ok "the refusal is the fixed lines" || fail "missing assembly input: [$out]"
    [ -z "$(ls -A "$work/tmp")" ] && ok "the apply's temporary files are removed" || fail "left behind: $(ls -A "$work/tmp")"; }
applysh "refuses a chart whose operator does not mount the Secret uni-config" refused "$work/render.yaml" \
    RENDER_DIGEST="$want" STUB_APPLIED="$work/render.yaml" UNI_CONFIG_DIGEST="$unidigest" STUB_CHART_NO_UNI=1 "${unisetup[@]}" &&
  { untouched "an unsupported chart creates no Secret and installs nothing"
    check "and the document is not even assembled" "$(grep -c 'uni-config assemble' "$work/log")" 0
    [[ "$out" == *"does not start its container schematic-operator as the supported chart does"* ]] &&
      ok "the refusal names the unsupported chart: it has neither the arguments nor the mount" || fail "unsupported chart: [$out]"; }
# The supported invocation is the operator#17 candidate's and no other: no command, and the literal args
# --dir=/config/uni-config --home=/tmp --uni-config=/etc/schematic/uni-config/uni-config. Nothing interprets a
# command line, so each of these, the two probes of the local review first, is refused as not that list; the
# success case above, the stub's default chart, is their paired control.
#   - shell: command [/bin/sh, -c, 'exec /app/schematic-operator', --uni-config=...] with the normal mount and no
#     args: the option is the shell's $0, never the operator's.
#   - expansion: the env CONFIG_FILE=doc.yaml, the items path and the argument's last segment both the literal
#     $(CONFIG_FILE): the kubelet expands the argument and not the projected filename.
#   - a command beside the supported args, a fourth argument, and another literal path the mount does supply.
unsupported_start() { # NAME, then the stub's settings
  local name=$1
  shift
  applysh "refuses a chart whose operator container is not started as the supported chart's: $name" refused "$work/render.yaml" \
      RENDER_DIGEST="$want" STUB_APPLIED="$work/render.yaml" UNI_CONFIG_DIGEST="$unidigest" "$@" "${unisetup[@]}" &&
    { untouched "an unsupported invocation ($name) creates no Secret and installs nothing"
      check "and the document is not even assembled" "$(grep -c 'uni-config assemble' "$work/log")" 0
      [[ "$out" == *"rendered as an install, does not start its container schematic-operator as the supported chart does"*"nothing was created or changed"* ]] &&
        ok "the refusal names the invocation" || fail "unsupported invocation ($name): [$out]"; }
}
unsupported_start "a shell wrapper with the option as its \$0" STUB_CHART_COMMAND=shell
unsupported_start "a \$(VAR) the kubelet expands in the argument and not in the projected filename" \
  STUB_CHART_ENV=CONFIG_FILE=doc.yaml STUB_CHART_ITEMS_KEY=uni-config 'STUB_CHART_ITEMS_PATH=$(CONFIG_FILE)' \
  'STUB_CHART_ARG=/etc/schematic/uni-config/$(CONFIG_FILE)'
unsupported_start "a command beside the supported args" STUB_CHART_COMMAND=entrypoint
unsupported_start "a fourth argument" STUB_CHART_EXTRA_ARG=--uni-config=/tmp/other
unsupported_start "another literal path, which the items do project" STUB_CHART_ITEMS_KEY=uni-config \
  STUB_CHART_ARG=/etc/schematic/uni-config/doc.yaml
unsupported_start "the mount path as the argument, under a subPath" STUB_CHART_ITEMS_KEY=uni-config \
  STUB_CHART_SUBPATH=doc.yaml STUB_CHART_ARG=/etc/schematic/uni-config
unsupported_start "an alias of the supported path" STUB_CHART_ARG=/etc/schematic/uni-config/./uni-config
# A chart that renders a Secret uni-config of its own in the platform namespace: Helm would apply it after the
# verified document, so the operator could read bytes never checked against the digest. Refused before any write.
applysh "refuses a chart that renders a Secret uni-config of its own" refused "$work/render.yaml" \
    RENDER_DIGEST="$want" STUB_APPLIED="$work/render.yaml" UNI_CONFIG_DIGEST="$unidigest" STUB_CHART_SECRET=1 "${unisetup[@]}" &&
  { untouched "a conflicting rendered Secret creates no Secret and installs nothing"
    check "and the document is not even assembled" "$(grep -c 'uni-config assemble' "$work/log")" 0
    [[ "$out" == *"renders a Secret uni-config of its own in tac-seatrials"*"nothing was created or changed"* ]] &&
      ok "the refusal names the chart's own Secret" || fail "conflicting Secret: [$out]"; }
# The same Secret with metadata.namespace the empty string (the review of 2026-12-14: status 0, one simulated
# write): Helm applies it in the release namespace, as one that names none. The case above is its paired control.
applysh "refuses a chart that renders a Secret uni-config of its own with an empty namespace" refused "$work/render.yaml" \
    RENDER_DIGEST="$want" STUB_APPLIED="$work/render.yaml" UNI_CONFIG_DIGEST="$unidigest" STUB_CHART_SECRET=empty "${unisetup[@]}" &&
  { untouched "a conflicting Secret with an empty namespace creates no Secret and installs nothing"
    check "and the document is not even assembled" "$(grep -c 'uni-config assemble' "$work/log")" 0
    [[ "$out" == *"rendered as an install, renders a Secret uni-config of its own in tac-seatrials"*"nothing was created or changed"* ]] &&
      ok "the refusal names the chart's own Secret" || fail "conflicting Secret with an empty namespace: [$out]"; }
# The same Secret as the one item of a v1 List appended to an otherwise supported render (the fixture of the
# local review): Helm applies a List's items, so it is the chart's own Secret all the same.
applysh "refuses a chart that renders a Secret uni-config of its own inside a List" refused "$work/render.yaml" \
    RENDER_DIGEST="$want" STUB_APPLIED="$work/render.yaml" UNI_CONFIG_DIGEST="$unidigest" STUB_CHART_SECRET=list "${unisetup[@]}" &&
  { untouched "a conflicting Secret nested in a List creates no Secret and installs nothing"
    check "and the document is not even assembled" "$(grep -c 'uni-config assemble' "$work/log")" 0
    [[ "$out" == *"rendered as an install, renders a Secret uni-config of its own in tac-seatrials"*"nothing was created or changed"* ]] &&
      ok "the refusal names the chart's own Secret" || fail "conflicting Secret in a List: [$out]"; }
# helm's stderr on a render that fails is withheld, as its output on the install is: the stub's `template` says
# SYNTHETIC_HELM_DIAGNOSTIC there and exits 1 (the fixture of the local review). The fixed line only.
applysh "refuses a chart helm cannot render, without helm's diagnostic" refused "$work/render.yaml" \
    RENDER_DIGEST="$want" STUB_APPLIED="$work/render.yaml" UNI_CONFIG_DIGEST="$unidigest" STUB_TEMPLATE_FAILS=1 "${unisetup[@]}" &&
  { untouched "a render that fails creates no Secret and installs nothing"
    check "and the document is not even assembled" "$(grep -c 'uni-config assemble' "$work/log")" 0
    [[ "$out" != *SYNTHETIC_* ]] && ok "helm's diagnostic of the render is withheld" || fail "a failed render: helm's stderr is shown: [$out]"
    [[ "$out" == *"rendered as an install, could not be checked for its uni-config mount; nothing was created or changed"* ]] &&
      ok "the failure is the fixed line" || fail "a failed render: [$out]"; }
# `helm template` only predicts: the render Helm makes for the release passes through apply.sh as the
# post-renderer, held to the same predicate, first in a server dry run of the install, before the Secret. Here
# both predictions pass and that render does not (no mount; a Secret of the chart's own, top-level or in a List,
# that `template` did not show: the fixture of the local review): nothing is created, the document is not even
# assembled, and the reason is apply.sh's fixed line, not Helm's output.
applysh "refuses, before the Secret, the render Helm makes for the release when it lacks the mount the chart's templates showed" refused "$work/render.yaml" \
    RENDER_DIGEST="$want" STUB_APPLIED="$work/render.yaml" UNI_CONFIG_DIGEST="$unidigest" STUB_ACTUAL_NO_MOUNT=1 "${unisetup[@]}" &&
  { untouched "Helm's own render without the mount creates no Secret and installs nothing"
    check "and the document is not even assembled" "$(grep -c 'uni-config assemble' "$work/log")" 0
    check "both predictions passed, and the dry run was read after them" \
      "$(grep -c '^helm \[template\]' "$work/log") $(grep -cF '[--dry-run=server]' "$work/log")" "2 1"
    [[ "$out" == *"as Helm renders it for this release (a server dry run), does not mount the key uni-config of the Secret uni-config"*"nothing was created or changed"* ]] &&
      ok "the refusal names Helm's own render and the missing mount" || fail "Helm's dry run without the mount: [$out]"
    [[ "$out" != *SYNTHETIC_* ]] && ok "helm's own output on it is withheld" || fail "Helm's dry run without the mount: helm's output is shown: [$out]"
    [ -z "$(ls -A "$work/tmp")" ] && ok "the apply's temporary files are removed" || fail "left behind: $(ls -A "$work/tmp")"; }
for nested in 1 list; do
  applysh "refuses, before the Secret, a Secret uni-config only Helm's render for the release holds ($nested)" refused "$work/render.yaml" \
      RENDER_DIGEST="$want" STUB_APPLIED="$work/render.yaml" UNI_CONFIG_DIGEST="$unidigest" STUB_ACTUAL_SECRET="$nested" "${unisetup[@]}" &&
    { untouched "a conflicting Secret in Helm's own render ($nested) creates no Secret and installs nothing"
      check "and the document is not even assembled" "$(grep -c 'uni-config assemble' "$work/log")" 0
      check "both predictions passed, and the dry run was read after them" \
        "$(grep -c '^helm \[template\]' "$work/log") $(grep -cF '[--dry-run=server]' "$work/log")" "2 1"
      [[ "$out" == *"(a server dry run), renders a Secret uni-config of its own in tac-seatrials"*"nothing was created or changed"* ]] &&
        ok "the refusal names Helm's own render and the chart's own Secret" || fail "conflicting Secret in Helm's dry run ($nested): [$out]"
      [[ "$out" != *SYNTHETIC_* ]] && ok "helm's own output on it is withheld" || fail "conflicting Secret in Helm's dry run ($nested): helm's output is shown: [$out]"; }
done
applysh "refuses when Helm's dry run fails, without helm's diagnostic" refused "$work/render.yaml" \
    RENDER_DIGEST="$want" STUB_APPLIED="$work/render.yaml" UNI_CONFIG_DIGEST="$unidigest" STUB_DRY_FAILS=1 "${unisetup[@]}" &&
  { untouched "a failed dry run creates no Secret and installs nothing"
    check "and the document is not even assembled" "$(grep -c 'uni-config assemble' "$work/log")" 0
    [[ "$out" != *SYNTHETIC_* ]] && ok "helm's output on the dry run is withheld" || fail "a failed dry run: helm's output is shown: [$out]"
    [[ "$out" == *"Helm's server dry run of the operator chart"*"failed (its output is withheld); nothing was created or changed"* ]] &&
      ok "the failure is the fixed line" || fail "a failed dry run: [$out]"; }
# What the dry run cannot close: it was the install's render a moment before, and the install's own can differ
# (the cluster changed between the two). The post-renderer refuses that one too, so Helm applies nothing of the
# chart, but the Secret is applied by then, the verified document: two writes, not one. That order is open, for
# a separate review (deploy/apply.sh's header); this case only pins what happens today.
applysh "refuses the install's own render when it lacks the mount the dry run had, the Secret already applied" refused "$work/render.yaml" \
    RENDER_DIGEST="$want" STUB_APPLIED="$work/render.yaml" UNI_CONFIG_DIGEST="$unidigest" STUB_REAL_NO_MOUNT=1 "${unisetup[@]}" &&
  { check "helm ran, and stored no release: its post-renderer failed it" \
      "$(installs) $([ -e "$work/state" ] && echo stored || echo none) $([ -e "$work/post" ] && echo rendered || echo none)" \
      "1 none none"
    [[ "$out" == *"as Helm rendered it for this release, does not mount the key uni-config of the Secret uni-config"*"the chart is not installed or upgraded"* ]] &&
      ok "the refusal names Helm's own render and the missing mount" || fail "Helm's render without the mount: [$out]"
    [[ "$out" != *SYNTHETIC_* ]] && ok "helm's own output on it is withheld" || fail "Helm's render without the mount: helm's output is shown: [$out]"
    check "the operator's log is not read" "$(grep -c '^kubectl logs ' "$work/log")" 0
    check "the Secret is the verified document" "$(cat "$work/secret" 2>/dev/null)" "Secret/tac-seatrials/uni-config uni-config $document_hash 2"
    [ -z "$(ls -A "$work/tmp")" ] && ok "the apply's temporary files are removed" || fail "left behind: $(ls -A "$work/tmp")"; }
# helm upgrade --install takes either path, so the chart is held to the mount in both renders, by the one
# predicate, before any write. A chart that mounts the Secret only when installed (its mount inside
# {{ if .Release.IsInstall }}) passes as an install; its upgrade would roll out an operator without the document.
applysh "refuses a chart that mounts the Secret uni-config only when installed, not when upgraded" refused "$work/render.yaml" \
    RENDER_DIGEST="$want" STUB_APPLIED="$work/render.yaml" UNI_CONFIG_DIGEST="$unidigest" STUB_CHART_UNI_ONLY_ON=install "${unisetup[@]}" &&
  { untouched "a chart whose upgrade lacks the mount creates no Secret and installs nothing"
    check "and the document is not even assembled" "$(grep -c 'uni-config assemble' "$work/log")" 0
    check "the install render passed first, and the upgrade render was read after it" \
      "$(grep '^helm \[template\]' "$work/log" | grep -o '\[--is-upgrade=[^]]*\]' | xargs)" "[--is-upgrade=false] [--is-upgrade=true]"
    [[ "$out" == *"rendered as an upgrade, does not mount the key uni-config of the Secret uni-config"* ]] &&
      ok "the refusal names the upgrade render and the missing mount" || fail "install-only mount: [$out]"; }
applysh "refuses a chart that mounts the Secret uni-config only when upgraded, not when installed" refused "$work/render.yaml" \
    RENDER_DIGEST="$want" STUB_APPLIED="$work/render.yaml" UNI_CONFIG_DIGEST="$unidigest" STUB_CHART_UNI_ONLY_ON=upgrade "${unisetup[@]}" &&
  { untouched "a chart whose install lacks the mount creates no Secret and installs nothing"
    check "and the document is not even assembled" "$(grep -c 'uni-config assemble' "$work/log")" 0
    [[ "$out" == *"rendered as an install, does not mount the key uni-config of the Secret uni-config"* ]] &&
      ok "the refusal names the install render and the missing mount" || fail "upgrade-only mount: [$out]"; }
applysh "refuses a chart where only a sidecar mounts the Secret uni-config" refused "$work/render.yaml" \
    RENDER_DIGEST="$want" STUB_APPLIED="$work/render.yaml" UNI_CONFIG_DIGEST="$unidigest" STUB_CHART_SIDECAR_UNI=1 "${unisetup[@]}" &&
  { untouched "a sidecar-only mount creates no Secret and installs nothing"
    check "and the document is not even assembled" "$(grep -c 'uni-config assemble' "$work/log")" 0
    [[ "$out" == *"in the operator container"* ]] && ok "the refusal names the operator container" || fail "sidecar-only mount: [$out]"; }
# The operator's image is not enough: a helper of that image mounts the Secret, with the argument, and the
# operator beside it mounts nothing.
applysh "refuses a chart where only a helper of the operator's image mounts the Secret uni-config" refused "$work/render.yaml" \
    RENDER_DIGEST="$want" STUB_APPLIED="$work/render.yaml" UNI_CONFIG_DIGEST="$unidigest" STUB_CHART_HELPER_UNI=1 "${unisetup[@]}" &&
  { untouched "a same-image helper's mount creates no Secret and installs nothing"
    check "and the document is not even assembled" "$(grep -c 'uni-config assemble' "$work/log")" 0
    [[ "$out" == *"in the operator container"* ]] && ok "the refusal names the operator container" || fail "helper-only mount: [$out]"; }
# Nor is the image what makes a container the operator: the container named schematic-operator runs another image
# and mounts nothing, and a helper beside it keeps the operator's image, argument and mount (the fixture of the
# local review). The operator is the named container, and it must run the supplied image.
applysh "refuses a chart whose schematic-operator container runs another image beside a helper of the operator's" refused "$work/render.yaml" \
    RENDER_DIGEST="$want" STUB_APPLIED="$work/render.yaml" UNI_CONFIG_DIGEST="$unidigest" STUB_CHART_HELPER_UNI=1 \
    STUB_CHART_OPERATOR_IMAGE=example.invalid/other:fixture "${unisetup[@]}" &&
  { untouched "a named operator of another image, beside a complete helper, creates no Secret and installs nothing"
    check "and the document is not even assembled" "$(grep -c 'uni-config assemble' "$work/log")" 0
    [[ "$out" == *"does not run the operator image in its container schematic-operator"* ]] &&
      ok "the refusal names the container and its image" || fail "named operator of another image: [$out]"; }
applysh "refuses a chart whose schematic-operator container mounts the Secret but runs another image" refused "$work/render.yaml" \
    RENDER_DIGEST="$want" STUB_APPLIED="$work/render.yaml" UNI_CONFIG_DIGEST="$unidigest" \
    STUB_CHART_OPERATOR_IMAGE=example.invalid/other:fixture "${unisetup[@]}" &&
  { untouched "a named operator of another image creates no Secret and installs nothing"
    check "and the document is not even assembled" "$(grep -c 'uni-config assemble' "$work/log")" 0; }
# The Deployment is where the Secret is: the platform namespace, by name or as the release namespace.
applysh "refuses a chart that deploys the operator in another namespace" refused "$work/render.yaml" \
    RENDER_DIGEST="$want" STUB_APPLIED="$work/render.yaml" UNI_CONFIG_DIGEST="$unidigest" \
    STUB_CHART_NAMESPACE=wrong-synthetic-namespace "${unisetup[@]}" &&
  { untouched "an operator in another namespace creates no Secret and installs nothing"
    check "and the document is not even assembled" "$(grep -c 'uni-config assemble' "$work/log")" 0
    [[ "$out" == *"in the namespace wrong-synthetic-namespace, not in tac-seatrials"* ]] &&
      ok "the refusal names both namespaces" || fail "another namespace: [$out]"; }
applysh "accepts a chart whose Deployment names no namespace: the release's, the platform namespace" applied "$work/render.yaml" \
    RENDER_DIGEST="$want" STUB_APPLIED="$work/render.yaml" UNI_CONFIG_DIGEST="$unidigest" STUB_CHART_NO_NAMESPACE=1 "${unisetup[@]}" &&
  check "and the Secret is that document" "$(cat "$work/secret" 2>/dev/null)" "Secret/tac-seatrials/uni-config uni-config $document_hash 2"
# The mount must hold the document where the operator reads it. The pod's one volume of the Secret is the
# supported chart's (f5c1e9d), as a literal object: secretName uni-config and one item, key uni-config at path
# uni-config, and nothing else. Mount the directory read-only so kubelet can update the file.
# A subPath mount cannot receive those updates. The argument must name the literal supported path.
applysh "refuses a chart whose uni-config volume's items leave out the key uni-config" refused "$work/render.yaml" \
    RENDER_DIGEST="$want" STUB_APPLIED="$work/render.yaml" UNI_CONFIG_DIGEST="$unidigest" STUB_CHART_ITEMS_KEY=other "${unisetup[@]}" &&
  { untouched "a volume without the key creates no Secret and installs nothing"
    check "and the document is not even assembled" "$(grep -c 'uni-config assemble' "$work/log")" 0
    [[ "$out" == *"does not project the Secret uni-config as the supported chart does"* ]] &&
      ok "the refusal names the projection" || fail "items without the key: [$out]"; }
applysh "refuses a chart whose items project the key to a path the unchanged argument does not name" refused "$work/render.yaml" \
    RENDER_DIGEST="$want" STUB_APPLIED="$work/render.yaml" UNI_CONFIG_DIGEST="$unidigest" STUB_CHART_ITEMS_KEY=uni-config "${unisetup[@]}" &&
  { untouched "a key beside the argument's path creates no Secret and installs nothing"
    check "and the document is not even assembled" "$(grep -c 'uni-config assemble' "$work/log")" 0
    [[ "$out" == *"does not project the Secret uni-config as the supported chart does"* ]] &&
      ok "the refusal names the projection" || fail "key at another path: [$out]"; }
# The probes of the review of 2026-12-14, each of which reached one simulated write (status 0, mutation 1) beside
# the supported control, the success case above. The volume is compared as the literal object, so none passes:
#   - a second item, the key missing, beside the right one: the Secret holds only uni-config, so the kubelet
#     cannot mount the volume;
#   - defaultMode 0, or a mode on the item: a file the operator's user may not read. Any override is refused,
#     whatever the pod runs as: no pod's runtime is worked out;
#   - no items (every key under its own name), and a second volume of the Secret, mounted nowhere, that asks
#     for a key missing: neither is the supported chart's one volume.
unsupported_projection() { # NAME, then the stub's settings
  local name=$1
  shift
  applysh "refuses a chart whose uni-config volume is not the supported chart's: $name" refused "$work/render.yaml" \
      RENDER_DIGEST="$want" STUB_APPLIED="$work/render.yaml" UNI_CONFIG_DIGEST="$unidigest" "$@" "${unisetup[@]}" &&
    { untouched "an unsupported projection ($name) creates no Secret and installs nothing"
      check "and the document is not even assembled" "$(grep -c 'uni-config assemble' "$work/log")" 0
      [[ "$out" == *"rendered as an install, does not project the Secret uni-config as the supported chart does"*"nothing was created or changed"* ]] &&
        ok "the refusal names the projection" || fail "unsupported projection ($name): [$out]"; }
}
unsupported_projection "a second item for a key the Secret does not hold" STUB_CHART_EXTRA_ITEM=missing
unsupported_projection "a defaultMode of 0" STUB_CHART_DEFAULT_MODE=0
unsupported_projection "a defaultMode of 0644, an override all the same" STUB_CHART_DEFAULT_MODE=420
unsupported_projection "a mode on the item" STUB_CHART_ITEM_MODE=0
unsupported_projection "no items" STUB_CHART_NO_ITEMS=1
unsupported_projection "a second volume of the Secret" STUB_CHART_SECOND_VOLUME=1
applysh "accepts a chart whose items project the key to the path the argument names" applied "$work/render.yaml" \
    RENDER_DIGEST="$want" STUB_APPLIED="$work/render.yaml" UNI_CONFIG_DIGEST="$unidigest" STUB_CHART_ITEMS_KEY=uni-config \
    STUB_CHART_ITEMS_PATH=uni-config "${unisetup[@]}" &&
  check "and the Secret is that document" "$(cat "$work/secret" 2>/dev/null)" "Secret/tac-seatrials/uni-config uni-config $document_hash 2"
applysh "refuses a file mount at the right path instead of the supported directory mount" refused "$work/render.yaml" \
    RENDER_DIGEST="$want" STUB_APPLIED="$work/render.yaml" UNI_CONFIG_DIGEST="$unidigest" \
    STUB_CHART_MOUNT_PATH=/etc/schematic/uni-config/uni-config STUB_CHART_SUBPATH=uni-config "${unisetup[@]}" &&
  { untouched "a file mount creates no Secret and installs nothing"
    check "and the document is not even assembled" "$(grep -c 'uni-config assemble' "$work/log")" 0; }
applysh "refuses a chart whose mount's subPath is not the key's path" refused "$work/render.yaml" \
    RENDER_DIGEST="$want" STUB_APPLIED="$work/render.yaml" UNI_CONFIG_DIGEST="$unidigest" STUB_CHART_ITEMS_KEY=uni-config \
    STUB_CHART_SUBPATH=uni-config "${unisetup[@]}" &&
  { untouched "a subPath beside the key's path creates no Secret and installs nothing"
    check "and the document is not even assembled" "$(grep -c 'uni-config assemble' "$work/log")" 0; }
applysh "refuses a chart whose subPath puts the file at the mount path while the argument looks inside it" refused "$work/render.yaml" \
    RENDER_DIGEST="$want" STUB_APPLIED="$work/render.yaml" UNI_CONFIG_DIGEST="$unidigest" STUB_CHART_SUBPATH=uni-config "${unisetup[@]}" &&
  { untouched "a subPath file beside the argument's path creates no Secret and installs nothing"
    check "and the document is not even assembled" "$(grep -c 'uni-config assemble' "$work/log")" 0; }
# Nor may another mount of the operator container hide the file: an emptyDir mounted at the document's path, or
# at the Secret's mount path (with the literal argument no directory lies between the two), is what the operator
# would read instead (the fixture of the local review). A sibling path, one that only begins with the file's
# name, hides nothing.
applysh "refuses a chart where another mount at the document's path hides the Secret's file" refused "$work/render.yaml" \
    RENDER_DIGEST="$want" STUB_APPLIED="$work/render.yaml" UNI_CONFIG_DIGEST="$unidigest" \
    STUB_CHART_EXTRA_MOUNT=/etc/schematic/uni-config/uni-config "${unisetup[@]}" &&
  { untouched "a hidden document creates no Secret and installs nothing"
    check "and the document is not even assembled" "$(grep -c 'uni-config assemble' "$work/log")" 0
    [[ "$out" == *"with no other mount over it"* ]] && ok "the refusal names the other mount" || fail "hidden document: [$out]"; }
applysh "refuses a chart where another mount at the Secret's mount path hides the document's directory" refused "$work/render.yaml" \
    RENDER_DIGEST="$want" STUB_APPLIED="$work/render.yaml" UNI_CONFIG_DIGEST="$unidigest" \
    STUB_CHART_EXTRA_MOUNT=/etc/schematic/uni-config "${unisetup[@]}" &&
  { untouched "a hidden directory of the document creates no Secret and installs nothing"
    check "and the document is not even assembled" "$(grep -c 'uni-config assemble' "$work/log")" 0
    [[ "$out" == *"with no other mount over it"* ]] && ok "the refusal names the other mount" || fail "hidden directory: [$out]"; }
applysh "accepts a chart where another mount is a sibling of the document's path" applied "$work/render.yaml" \
    RENDER_DIGEST="$want" STUB_APPLIED="$work/render.yaml" UNI_CONFIG_DIGEST="$unidigest" \
    STUB_CHART_EXTRA_MOUNT=/etc/schematic/uni-config/uni-config-extra "${unisetup[@]}" &&
  check "and the Secret is that document" "$(cat "$work/secret" 2>/dev/null)" "Secret/tac-seatrials/uni-config uni-config $document_hash 2"
# Paths are compared as text, so an alias is refused outright: a further mount at
# /etc/schematic/uni-config/./uni-config is at the document's path under another name, and passed as a sibling
# before (the review of 2026-12-14: status 0, a simulated mutation). The canonical path, refused above as a mount
# over the document, is the paired control. So with //, a .. segment and a trailing /. An alias in the argument
# itself is another invocation, refused above.
for alias in /etc/schematic/uni-config/./uni-config /etc/schematic/uni-config//uni-config \
    /etc/schematic/other/../uni-config/uni-config /etc/schematic/uni-config/uni-config/; do
  applysh "refuses a chart with another mount at an alias of the document's path ($alias)" refused "$work/render.yaml" \
      RENDER_DIGEST="$want" STUB_APPLIED="$work/render.yaml" UNI_CONFIG_DIGEST="$unidigest" \
      STUB_CHART_EXTRA_MOUNT="$alias" "${unisetup[@]}" &&
    { untouched "a mount at an alias ($alias) creates no Secret and installs nothing"
      check "and the document is not even assembled" "$(grep -c 'uni-config assemble' "$work/log")" 0
      [[ "$out" == *"rendered as an install, names a mount path in the operator container that is not canonical"* ]] &&
        ok "the refusal names the path that is not canonical" || fail "alias mount ($alias): [$out]"; }
done
# Hooks. Helm 3 keeps a chart's hooks from its post-renderer, so a hook Secret uni-config that only Helm's own
# render holds passes both predictions and both post-renders. First the control, the stub itself with no
# --no-hooks: the post-renderer (tee, which passes the render on) is not shown the hook, and helm runs it.
: > "$work/log"; rm -f "$work/secret"
PATH="$work/bin:$PATH" STUB_LOG="$work/log" STUB_POST=/dev/null STUB_SECRET="$work/secret" STUB_ACTUAL_HOOK_SECRET=1 \
  "$work/bin/helm" upgrade --install schematic-operator "$work/chart" --namespace tac-seatrials \
  --post-renderer tee --post-renderer-args /dev/null >/dev/null 2>&1
check "control: without --no-hooks the stub's helm runs the hook Secret its post-renderer never saw" \
  "$(grep -c '^helm hook ran$' "$work/log") $(cat "$work/secret" 2>/dev/null)" "1 hook"
applysh "runs no hook: a hook Secret uni-config only Helm's own render holds is never created" applied "$work/render.yaml" \
    RENDER_DIGEST="$want" STUB_APPLIED="$work/render.yaml" UNI_CONFIG_DIGEST="$unidigest" STUB_ACTUAL_HOOK_SECRET=1 "${unisetup[@]}" &&
  { check "no hook ran, in the dry run or the install" "$(grep -c '^helm hook ran$' "$work/log")" 0
    check "and the Secret is the verified document" "$(cat "$work/secret" 2>/dev/null)" "Secret/tac-seatrials/uni-config uni-config $document_hash 2"; }
# A hook the chart's templates show is refused, not installed without it: this path is the supported chart's,
# which has none.
applysh "refuses a chart with a Helm hook" refused "$work/render.yaml" \
    RENDER_DIGEST="$want" STUB_APPLIED="$work/render.yaml" UNI_CONFIG_DIGEST="$unidigest" STUB_CHART_HOOK=1 "${unisetup[@]}" &&
  { untouched "a chart with a hook creates no Secret and installs nothing"
    check "and the document is not even assembled" "$(grep -c 'uni-config assemble' "$work/log")" 0
    [[ "$out" == *"rendered as an install, renders a Helm hook, which this path does not run"*"nothing was created or changed"* ]] &&
      ok "the refusal names the hook" || fail "a chart with a hook: [$out]"; }
# kubectl's own stderr on the Secret is never shown: a real one can quote what it was given (a failed apply prints
# the Secret's patch). The stub's sentinels stand for it; only apply.sh's fixed line is shown, and nothing is installed.
applysh "fails when kubectl does not make the Secret's manifest" refused "$work/render.yaml" \
    RENDER_DIGEST="$want" STUB_APPLIED="$work/render.yaml" UNI_CONFIG_DIGEST="$unidigest" STUB_CREATE_FAILS=1 \
    STUB_KUBECTL_TRACE=1 "${unisetup[@]}" &&
  { check "a failed manifest applies no Secret and installs nothing" \
      "$(grep -c '^kubectl apply ' "$work/log") $(installs) $([ -e "$work/secret" ] && echo made || echo none)" "0 0 none"
    [[ "$out" != *SYNTHETIC_* ]] && ok "kubectl's diagnostic and trace of the manifest are withheld" ||
      fail "a failed manifest: kubectl's stderr is shown: [$out]"
    [[ "$out" == *"kubectl did not make the Secret uni-config's manifest"*"nothing was created or changed"* ]] &&
      ok "the failure is the fixed line" || fail "a failed manifest: [$out]"; }
applysh "fails when kubectl does not apply the Secret" refused "$work/render.yaml" \
    RENDER_DIGEST="$want" STUB_APPLIED="$work/render.yaml" UNI_CONFIG_DIGEST="$unidigest" STUB_APPLY_FAILS=1 \
    STUB_KUBECTL_TRACE=1 "${unisetup[@]}" &&
  { check "a failed Secret apply installs nothing" \
      "$(installs) $([ -e "$work/secret" ] && echo made || echo none)" "0 none"
    [[ "$out" != *SYNTHETIC_* ]] && ok "kubectl's diagnostic and trace of the apply are withheld" ||
      fail "a failed Secret apply: kubectl's stderr is shown: [$out]"
    [[ "$out" == *"the Secret uni-config was not applied in tac-seatrials"*"the operator's chart is not installed"* ]] &&
      ok "the failure is the fixed line" || fail "a failed Secret apply: [$out]"; }
applysh "withholds kubectl's stderr on the Secret when both calls pass" applied "$work/render.yaml" \
    RENDER_DIGEST="$want" STUB_APPLIED="$work/render.yaml" UNI_CONFIG_DIGEST="$unidigest" STUB_KUBECTL_TRACE=1 "${unisetup[@]}" &&
  { [[ "$out" != *SYNTHETIC_* ]] && ok "no trace of either call is shown" || fail "kubectl's trace is shown: [$out]"
    check "and the Secret is that document" "$(cat "$work/secret" 2>/dev/null)" "Secret/tac-seatrials/uni-config uni-config $document_hash 2"; }
# Once the Secret is applied the operator has the document, and its log can quote it: neither failure after that
# reads the log (the stub's begins with SYNTHETIC_OPERATOR_DIAGNOSTIC). A fixed line each, and no kubectl logs.
# Nor is helm's own output shown, stdout or stderr: the stub's failure says SYNTHETIC_HELM_DIAGNOSTIC on stderr
# after SYNTHETIC_HELM_NOTES on stdout, and neither reaches the combined output. Its failure is still the status.
applysh "fails when the operator does not come up on the uni-config" refused "$work/render.yaml" \
    RENDER_DIGEST="$want" STUB_APPLIED="$work/render.yaml" UNI_CONFIG_DIGEST="$unidigest" STUB_HELM_FAILS=1 "${unisetup[@]}" &&
  { check "the operator's log is not read" "$(grep -c '^kubectl logs ' "$work/log")" 0
    [[ "$out" != *SYNTHETIC_OPERATOR* && "$out" != *"operator| "* ]] && ok "none of the operator's log is shown" ||
      fail "helm failed on the uni-config: the operator's log is shown: [$out]"
    [[ "$out" != *SYNTHETIC_HELM* && "$out" != *"context deadline exceeded"* ]] && ok "none of helm's own output is shown" ||
      fail "helm failed on the uni-config: helm's output is shown: [$out]"
    [[ "$out" == *"the operator did not come up in tac-seatrials on the uni-config (Helm's output and the operator's log are withheld"* ]] &&
      ok "the failure is the fixed line" || fail "helm failed on the uni-config: [$out]"
    check "the Secret had been applied before the chart" "$(cat "$work/secret" 2>/dev/null)" \
      "Secret/tac-seatrials/uni-config uni-config $document_hash 2"; }
applysh "fails when the operator never applies the render on the uni-config" refused "$work/render.yaml" \
    RENDER_DIGEST="$want" UNI_CONFIG_DIGEST="$unidigest" "${unisetup[@]}" &&
  { check "the operator's log is not read on a timeout" "$(grep -c '^kubectl logs ' "$work/log")" 0
    [[ "$out" != *SYNTHETIC_* && "$out" != *"operator| "* ]] && ok "none of the operator's log is shown on a timeout" ||
      fail "timeout on the uni-config: the operator's log is shown: [$out]"
    [[ "$out" == *"has not applied render $want"*"not deployed"*"release schematic: revision 3 pending-upgrade"*"the operator's log is withheld"* ]] &&
      ok "it says the release is not deployed, lists its revisions, and that the log is withheld" ||
      fail "timeout on the uni-config: [$out]"
    [ -z "$(ls -A "$work/tmp")" ] && ok "the apply's temporary files are removed" || fail "left behind: $(ls -A "$work/tmp")"; }
applysh "refuses an empty UNI_CONFIG_DIGEST rather than apply the config directory" refused "$work/render.yaml" \
    RENDER_DIGEST="$want" STUB_APPLIED="$work/render.yaml" UNI_CONFIG_DIGEST= "${unisetup[@]}" &&
  check "nothing runs with an empty digest" "$(grep -c . "$work/log")" 0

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

# ---- The fresh install (#157). An empty platform namespace is the installer's alone: apply.sh changes nothing until
# the installation it made is established, its release deployed, whichever way the operator is given its config.
# markers NAME JQ-FILTER: a marker file, the established one as the filter alters it.
markers() { jq "$2" "$work/established.json" > "$work/marker-$1.json"; }
raw() { markers "$1" ".data[\"marker.json\"] = $2"; }
: > "$work/marker-absent.json"
raw initializing '(.data["marker.json"] | sub("established"; "initializing"))'
raw restoring '(.data["marker.json"] | sub("established"; "restoring"))'
raw empty '""'
raw spaced '(.data["marker.json"] | sub(":1,"; ": 1,"))'
raw version '(.data["marker.json"] | sub(":1,"; ":2,"))'
raw extra '(.data["marker.json"] | sub("}$"; ",\"x\":1}"))'
raw trailing '(.data["marker.json"] + "\n")'
raw leading '("x\n" + .data["marker.json"])'
raw zero '(.data["marker.json"] | sub("99999999-8888-4777-8666-555555555555"; "00000000-0000-0000-0000-000000000000"))'
raw uppercase '(.data["marker.json"] | sub("aaaaaaaa"; "AAAAAAAA"))'
markers second-key '.data.other = "x"'
markers no-data 'del(.data)'
markers binary '.binaryData = {x: "eA=="}'
markers deleting '.metadata.deletionTimestamp = "2026-12-22T00:00:00Z"'
markers owned '.metadata.ownerReferences = [{kind: "Pod", name: "x"}]'
markers immutable '.immutable = true'
markers no-uid 'del(.metadata.uid)'
markers elsewhere '.metadata.namespace = "tac-other"'
printf 'not json' > "$work/marker-garbage.json"
refusal="refused: no established kernel installation in tac-seatrials (ConfigMap kernel-installation, release schematic); nothing was created or changed: this pipeline never installs into an empty fleet, run the fresh install first (docs/deploy-pipeline.md, The fresh install)"
unirun=(RENDER_DIGEST="$want" STUB_APPLIED="$work/render.yaml" UNI_CONFIG_DIGEST="$unidigest" "${unisetup[@]}")
dirrun=(RENDER_DIGEST="$want" STUB_APPLIED="$work/render.yaml")
for state in absent initializing restoring empty spaced version extra trailing leading zero uppercase second-key no-data \
    binary deleting owned immutable no-uid elsewhere garbage unreadable; do
  for path in uni dir; do
    [ "$path" = uni ] && run=("${unirun[@]}") || run=("${dirrun[@]}")
    applysh "refuses a marker that is $state ($path)" refused "$work/render.yaml" "${run[@]}" STUB_MARKER="$work/marker-$state.json" &&
      check "with that one line, before any other call ($state, $path)" \
        "$out|$(grep -vcE '^kubectl (config current-context|get configmap kernel-installation -n tac-seatrials --ignore-not-found -o json)$' "$work/log")" \
        "$refusal|0"
  done
done
for path in uni dir; do
  [ "$path" = uni ] && run=("${unirun[@]}") || run=("${dirrun[@]}")
  # The installer promotes the marker before it installs the release: one that stopped between leaves no release.
  for release in STUB_NO_RELEASE STUB_RELEASE_FORBIDDEN; do
    applysh "refuses an established marker with no deployed release ($release, $path)" refused "$work/render.yaml" "${run[@]}" "$release=1" &&
      check "with that one line, having only read ($release, $path)" \
        "$out|$(grep -vcE '^kubectl (config current-context|get (configmap kernel-installation|secret) -n tac-seatrials .*)$' "$work/log")" "$refusal|0"
  done
  applysh "goes on past an established marker ($path)" applied "$work/render.yaml" "${run[@]}"
done

# deploy/install-source.sh: the document diff recorded as the installer's Secret, only ever created.
document64=$(UNI_CONFIG_DIGEST=$unidigest synthetic document | base64 -w0 | cut -c1-40)
# sourcesh NAME WANT(created|refused) [ENV=VALUE...]: runs it with no marker; $out, $status, the calls in $work/log.
sourcesh() {
  local name=$1 want_run=$2
  shift 2
  : > "$work/log"; rm -f "$work/source"
  out=$(env -u UNI_CONFIG_DIGEST_OUT -u UNI_CONFIG_CRYPTO -u FLEET_HEADS PATH="$work/bin:$PATH" STUB_LOG="$work/log" \
    STUB_MANIFEST="$work/render.yaml" STUB_IMAGE="$image" STUB_MARKER="$work/marker-absent.json" STUB_SOURCE="$work/source" \
    RENDER_DIGEST="$want" UNI_CONFIG_DIGEST="$unidigest" "${unisetup[@]}" "$@" "$tree/deploy/install-source.sh" 2>&1)
  status=$?
  if [[ "$out" == *SEKRIT* || "$out" == *SYNTHETIC_* || "$out" == *"$document64"* ]] || grep -qF -e SEKRIT -e "$document64" "$work/log" ||
    grep -rqs SEKRIT "$work/tmp" "$conf/images.yaml"; then
    fail "install-source.sh $name: the document or a tool's output is shown, an argument or in a file"; return 1
  fi
  if grep -qE '^kubectl (apply|delete|replace|patch|edit)|^helm ' "$work/log"; then
    fail "install-source.sh $name: more than a create"; return 1
  fi
  case "$want_run" in
    created) [ "$status" -eq 0 ] ;;
    refused) [ "$status" -ne 0 ] ;;
  esac || { fail "install-source.sh $name: status $status; out=[$out]"; return 1; }
  ok "install-source.sh $name"
}
if sourcesh "creates the installer's source" created; then
  check "it prints the Secret's UID, resourceVersion and stored SHA-256, and nothing else" "$out" \
    "created Secret uni-config-install uid=11111111-2222-4333-8444-555555555555 resourceVersion=4242 sha256=${document_hash#sha256:}"
  check "the Secret is Opaque and immutable, with the one key uni-config" \
    "$(jq -c '[.kind, .metadata.namespace, .metadata.name, .type, .immutable, (.data | keys)]' "$work/source")" \
    '["Secret","tac-seatrials","uni-config-install","Opaque",true,["uni-config"]]'
  check "it holds the document diff recorded, byte for byte" \
    "sha256:$(jq -r '.data["uni-config"]' "$work/source" | base64 -d | sha256sum | cut -d' ' -f1)" "$document_hash"
  check "that document is the one rendered and checked" "$(grep '^render input ' "$work/log")" "render input $document_hash"
  check "it is created once" "$(grep -c '^kubectl create -n tac-seatrials -f - -o json$' "$work/log")" 1
fi
# none NAME [ENV=VALUE...]: refused, with no create sent.
none() {
  local name=$1
  shift
  sourcesh "$name" refused "$@" && check "nothing is created ($name)" "$(grep -c '^kubectl create -n tac-seatrials -f' "$work/log")" 0
}
for state in established initializing garbage unreadable; do
  file=$work/marker-$state.json
  [ "$state" != established ] || file=$work/established.json
  none "refuses a marker that is $state" STUB_MARKER="$file"
  check "it names the marker ($state)" "$out" \
    "refused: ConfigMap kernel-installation in tac-seatrials is there or cannot be read; nothing was created or changed: a fresh install needs a namespace with none (docs/deploy-pipeline.md, The fresh install)"
done
none "refuses another render than diff's" RENDER_DIGEST="$other"
none "refuses another document than diff's" UNI_CONFIG_DIGEST="sha256:$(printf '%064d' 0)"
none "refuses with no render digest" RENDER_DIGEST=
none "refuses with no uni-config digest" UNI_CONFIG_DIGEST=
none "refuses the heads run" FLEET_HEADS=1
none "refuses another kube context" STUB_CONTEXT=gke_prod
none "refuses a document that does not render" STUB_RENDER_FAIL=1
expansion=$(sed -n 's/^expansion //p' "$work/log")
[[ "$expansion" = /dev/shm/*/expansion.* && ! -e "$expansion" ]] &&
  ok "the operator's expansion was in /dev/shm and is removed" || fail "the expansion: [$expansion]"
none "refuses when kubectl makes no manifest" STUB_CREATE_FAILS=1
# Whatever the create's answer leaves in doubt fails, with no second write.
unconfirmed() {
  local name=$1
  shift
  sourcesh "$name" refused "$@" &&
    check "it says the create is unconfirmed, after one try ($name)" "$out|$(grep -c '^kubectl create -n tac-seatrials -f' "$work/log")" \
      "the create of the Secret uni-config-install in tac-seatrials is not confirmed (kubectl's output is withheld): it may exist, from this run or an earlier one; inspect it read-only before anything else, never retry blindly (docs/deploy-pipeline.md, The fresh install)|1"
}
unconfirmed "fails on a Secret already there" STUB_SOURCE_EXISTS=1
unconfirmed "fails on a lost answer" STUB_SOURCE_LOST=1
unconfirmed "fails on an empty answer" STUB_ANSWER=empty
unconfirmed "fails on two answers" STUB_ANSWER='., .'
unconfirmed "fails on other stored bytes" STUB_ANSWER='.data["uni-config"] = "eA=="'
unconfirmed "fails on a mutable Secret" STUB_ANSWER='del(.immutable)'
unconfirmed "fails on another type" STUB_ANSWER='.type = "x"'
unconfirmed "fails on a second key" STUB_ANSWER='.data.x = "eA=="'
unconfirmed "fails on another name" STUB_ANSWER='.metadata.name = "uni-config"'
unconfirmed "fails on another namespace" STUB_ANSWER='.metadata.namespace = "x"'
unconfirmed "fails on no UID" STUB_ANSWER='del(.metadata.uid)'
unconfirmed "fails on no resourceVersion" STUB_ANSWER='del(.metadata.resourceVersion)'
unconfirmed "fails on a Secret being deleted" STUB_ANSWER='.metadata.deletionTimestamp = "2026-12-22T00:00:00Z"'

if [ "$failures" -gt 0 ]; then
  echo "$failures failed"; exit 1
fi
echo "all passed"
