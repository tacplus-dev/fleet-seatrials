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
# Before anything else, with either kind of config, it requires an established
# kernel installation (deploy/kernel-installation.sh, #157):
# an empty or half-installed platform namespace is the fresh installer's alone,
# so this script can upgrade a fleet and never install one.
#
#   RENDER_DIGEST=sha256:<hex> deploy/apply.sh
#   OPERATOR_APPLY_TIMEOUT=900   # seconds to wait for the operator's release to be that render
#
# With UNI_CONFIG_DIGEST set (#28; operator#17 step 5) the
# operator is handed the uni-config instead: the document deploy/uniconfig.sh
# assembles, validates and checks against that digest, held in a shell variable
# and piped to kubectl as the Secret uni-config (key uni-config) in the platform
# namespace, before Helm. It is in no file, argument, log or Helm value, and the
# chart is installed with no config.* value and no operator.localImages. A
# document that does not assemble, validate or match the digest, or a pinned
# chart whose operator Deployment is not in the platform namespace or whose
# one container named schematic-operator does not run the operator image, as the
# supported chart starts it (no command, its three literal args), and
# find that Secret's key at the path its --uni-config argument names (a
# single read-only directory mount, no subPath; another container of the
# image does not count; another mount at that file or between the
# Secret's mount and it hides it), stops the apply before anything is created or
# changed. The chart is held to that in both of its renders, as an install and
# as an upgrade: helm upgrade --install takes either. kubectl's own output on the Secret, its manifest's making and its
# apply, is withheld, as it can quote the document: a failure of either is a
# fixed line here, and no chart is installed. Once the Secret is applied the
# operator's log is withheld too, as it can quote the document it read: a chart
# that does not come up, or a release that is not the render in time, is a fixed
# line, with no kubectl logs. Without UNI_CONFIG_DIGEST nothing of this runs,
# and both failures show the operator's log as before.
#
# Three more, with UNI_CONFIG_DIGEST only. A chart that renders a Secret
# uni-config of its own in the platform namespace, at the top level or inside a
# List, is refused with the rest, before anything is created: Helm would write
# it over the verified document. Helm's own output on the chart, stdout and
# stderr, failed or not, from `helm template`, the dry run and the install
# alike, is withheld as kubectl's is: its failure is a fixed line and the exit
# status. And the render Helm itself makes for this release (which `helm
# template` only predicts) is held to the same predicate, twice: Helm's
# post-renderer is this script, which runs deploy/operator-post-render.sh as
# before and refuses its output when the predicate does not hold. First in a
# server dry run of the very install (helm upgrade --install --dry-run=server,
# Helm 3.13 or later; an older Helm fails it, and the apply with it), before
# anything is created; then in the install itself, where a refusal means Helm
# installs or upgrades nothing, but the Secret is applied by then.
#
# That last order is open, for a separate review: the Secret is written before
# Helm so the operator's pod finds it, so a render that passes the dry run and
# differs in the install moments later (the cluster changed between the two) is
# refused only after the Secret holds the verified document. The Secret and the
# chart are two writes, not one: nothing here makes them atomic. Applying the
# Secret from inside the post-renderer, once the install's own render has
# passed, would close it, and would change who writes the Secret and when; it
# is not done here.
#
# From the review of 2026-12-14, with UNI_CONFIG_DIGEST only, and for the
# supported pinned chart only:
#   - Hooks. Helm 3 keeps a chart's hooks from its post-renderer, so a hook
#     Secret uni-config that only Helm's own render holds (a lookup) is seen by
#     neither `helm template` nor the post-renderer. Both helm upgrade calls
#     here are given --no-hooks, so no hook of the chart runs, and a chart whose
#     `helm template` render shows any hook is refused before anything is
#     created, rather than installed without it. The pinned chart has none. The
#     config directory's path is given no --no-hooks.
#   - Paths. The operator container's mount paths must be canonical (absolute,
#     no //, no . or .. segment, no trailing /): an alias
#     (/etc/schematic/uni-config/./uni-config) is the same place under
#     another name, and a mount there hides the document. Any such path is
#     refused, of any mount of that container. This is the paths' text only: a
#     symbolic link in the image is not seen.
#   - Invocation. The operator container is started as the supported chart
#     starts it, and only so: no command, and the args --dir=/config/uni-config,
#     --home=/tmp, --uni-config=/etc/schematic/uni-config/uni-config, compared
#     as a literal list. No command line is interpreted: a shell wrapper, a
#     further argument, another path or a $(VAR) reference is refused as not
#     that list. The image's entrypoint is taken to be the operator. The chart
#     at the current pin is not of this form, so this path refuses it.
#   - The post-renderer mode is this script's first argument (Helm's
#     --post-renderer-args), not an environment variable: an inherited variable
#     selects nothing, with or without UNI_CONFIG_DIGEST.
#   - Projection. The pod's one volume of the Secret uni-config is the supported
#     chart's, compared as a literal object: secretName uni-config and the one
#     item, key uni-config at path uni-config. A further item (a key the Secret
#     does not hold stops the kubelet mounting the volume), a mode, a
#     defaultMode, optional, no items, or a second volume of that Secret is
#     refused as not that object. What a pod's user could read under another
#     mode is not worked out.
#   - Namespace. An object whose metadata.namespace is the empty string is in
#     the release namespace, as one that names none: a Secret uni-config so
#     rendered is the chart's own in the platform namespace, and refused.
# Not checked, and to be reviewed before this path deploys anything: a release
# already there whose manifest holds the Secret uni-config (an earlier chart's)
# while the pinned chart's does not. Helm would then delete that Secret on the
# upgrade, as a resource gone from the release, after this script wrote the
# document to it. Nothing here reads the release that is there. Who owns the
# Secret across that migration is an open question, as is the order above.
# We submit and project only the uni-config key. Applying the manifest does
# not remove unmanaged keys from an existing Secret.
#
#   UNI_CONFIG_DIGEST=sha256:<hex>   # the digest deploy/uniconfig.sh digest recorded
#   FLEET_APPLE_KEY_P8               # with it: the file variable deploy/uniconfig.sh reads
set -euo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
export SCHEMATIC_OPERATOR_DIR="$here/deploy/bootstrap"
export SCHEMATIC_LOCAL_IMAGES=${REGISTRY:-us-central1-docker.pkg.dev/tacplus-dev/seatrials}
# uni_config_support NS IMAGE: reads a render of the operator's chart on stdin and prints "supported" when it has
# the operator (IMAGE) read the uni-config from the Secret uni-config this script applies in NS, or why it does not.
#   - It renders no Secret uni-config in NS itself (no namespace of its own, or an empty one, is the release
#     namespace, NS): Helm would apply it after this script's, and the operator would read bytes never checked
#     against the digest.
#   - Its one Deployment schematic-operator is in NS, where that Secret is (again, none or an empty one is NS):
#     a pod elsewhere cannot mount it.
#   - Its pod has exactly one container named schematic-operator, as the chart names the operator's, and that
#     container runs the operator image, started as the supported chart starts it (the operator#17 candidate
#     f5c1e9d) and in no other way: no command (the image's entrypoint), and exactly the args
#     --dir=/config/uni-config, --home=/tmp, --uni-config=/etc/schematic/uni-config/uni-config. The comparison
#     is of the literal list: no command line is interpreted here, so a shell wrapper whose $0 is the option,
#     a further argument, or a $(VAR) for the kubelet to expand from the container's env is not that list and
#     is refused. The pod has one volume of the Secret uni-config, and it is the supported chart's, literally:
#     secretName uni-config and the one item, key uni-config at path uni-config, with nothing else. A further
#     item (a key the Secret applied here does not hold, so a volume the kubelet cannot mount), a mode or
#     defaultMode (a file the operator's user may not read), optional, no items at all, or a second volume of
#     that Secret is not that volume and is refused. The operator mounts that volume once, read-only,
#     at /etc/schematic/uni-config, as a directory. A subPath file mount misses Secret updates.
#     No other mount of that container is at that file, at that mount's path or on a directory between the
#     two: an emptyDir mounted at the file hides the document the Secret's mount put there.
#     The operator is that container by name, not whichever runs the image: a mount in another container (a
#     sidecar, or a helper of the operator's image beside a schematic-operator of another image or with no
#     mount), or the key at a path the argument does not name, is an operator starting on no config.
# Each of these reads the objects Helm would apply, not the render's documents alone: a List's items are objects
# of the render like any (Helm applies each), so a Secret uni-config inside a List, or a List inside that, is the
# chart's own Secret all the same. An item of a typed list (SecretList) that names no kind is of the list's.
# Two more. No object of the render is a Helm hook (helm.sh/hook): the helm upgrade calls of this path run none,
# and Helm shows its post-renderer none, so a chart with one is not this path's. And every mount path of the
# operator container is canonical, as the literal --uni-config path is: paths are compared as text, so an alias
# (a //, a . or .. segment, a trailing /) would be another name for a place a mount hides.
# A render this cannot read fails or prints nothing: only the word "supported" passes.
uni_config_support() {
  yq -o=json -I=0 '.' | jq -rs --arg ns "$1" --arg image "$2" '
    def flat: if type == "object" and ((.kind // "") | type == "string" and endswith("List")) and (.items | type == "array")
      then (.kind | rtrimstr("List")) as $k | .items[] |
        (if type == "object" and $k != "" and (has("kind") | not) then .kind = $k else . end) | flat
      else . end;
    [.[] | flat] |
    # over($o; $m; $arg): the mount $o is at the mount $m, at the file $arg or on a directory between them, so
    # it hides the file. Whole path segments: a sibling (uni-config-extra beside uni-config) is not over it.
    def over($o; $m; $arg):
      ("\($o.mountPath)/" | startswith("\($m.mountPath)/")) and ("\($arg)/" | startswith("\($o.mountPath)/"));
    # canonical: an absolute path with no empty, . or .. segment and no trailing /, the one text for its place.
    def canonical: type == "string" and test("^(/[^/]+)+$") and (split("/") | all(. != "." and . != ".."));
    # nsof: the namespace Helm applies an object in. None, or an empty one, is the release namespace, $ns.
    def nsof: (.metadata.namespace // "") | if . == "" then $ns else . end;
    if any(.[]; .kind == "Secret" and .metadata.name == "uni-config" and nsof == $ns) then
      "renders a Secret uni-config of its own in \($ns), which Helm would write over the verified document"
    elif any(.[]; .metadata.annotations["helm.sh/hook"] != null) then
      "renders a Helm hook, which this path does not run and Helm does not show its post-renderer"
    else
    [.[] | select(.kind == "Deployment" and .metadata.name == "schematic-operator")] |
    if length != 1 then "does not render one Deployment schematic-operator"
    elif (.[0] | nsof) != $ns then
      "deploys the operator in the namespace \(.[0].metadata.namespace), not in \($ns) where the Secret uni-config is"
    else .[0].spec.template.spec as $pod |
      # Every volume of the pod that names the Secret uni-config, mounted or not: the kubelet sets up each.
      [$pod.volumes[]? | select(.secret.secretName == "uni-config" or
        any(.projected.sources[]?; .secret.name == "uni-config"))] as $vols |
      [$pod.containers[]? | select(.name == "schematic-operator")] |
      if length != 1 then "does not have one container schematic-operator in the operator Deployment"
      elif .[0].image != $image then "does not run the operator image in its container schematic-operator"
      else .[0] as $c | ($c.volumeMounts // []) as $mounts | "/etc/schematic/uni-config/uni-config" as $arg |
        if ($c | has("command")) or
           $c.args != ["--dir=/config/uni-config", "--home=/tmp", "--uni-config=\($arg)"] then
          "does not start its container schematic-operator as the supported chart does: no command, and the" +
          " args --dir=/config/uni-config --home=/tmp --uni-config=\($arg), literally"
        elif [$mounts[].mountPath] | all(canonical) | not then
          "names a mount path in the operator container that is not canonical" +
          " (a //, a . or .. segment, a trailing /): an alias of a place a mount can hide"
        elif ($vols | length) != 1 or ($vols[0] | del(.name)) !=
               {secret: {secretName: "uni-config", items: [{key: "uni-config", path: "uni-config"}]}} then
          "does not project the Secret uni-config as the supported chart does: one volume of that Secret, its one" +
          " item the key uni-config at the path uni-config, and nothing else (no further key, mode, defaultMode" +
          " or optional)"
        elif [$mounts[] | select(.name == $vols[0].name)] ==
               [{name: $vols[0].name, mountPath: "/etc/schematic/uni-config", readOnly: true}] and
             (any($mounts[]; .name != $vols[0].name and over(.; {mountPath: "/etc/schematic/uni-config"}; $arg)) | not)
        then "supported"
        else "does not mount the key uni-config of the Secret uni-config in the operator container at the path" +
          " its --uni-config argument names, with no other mount over it"
        end
      end
    end
    end'
}
# As Helm's post-renderer, for the uni-config only: `apply.sh uni-config-post-render NS IMAGE REFUSAL_FILE`, the
# arguments this script gives its own helm calls below (--post-renderer-args; no interface, and no environment
# variable selects it: one inherited by the config directory's path once skipped its install).
# deploy/operator-post-render.sh as ever, and its output, the render Helm is about to apply for this release (its
# hooks aside: Helm shows a post-renderer none, and those calls run none), held to that predicate. A refusal
# leaves its reason (fixed words and the chart's namespace, no document: the render holds none) in the file
# named, and Helm applies nothing of the chart.
if [ "${1:-}" = uni-config-post-render ]; then
  render=$("$here/deploy/operator-post-render.sh")
  support=$(printf '%s\n' "$render" | uni_config_support "$2" "$3") || support=
  [ "$support" = supported ] ||
    { echo "${support:-could not be checked for its uni-config mount}" > "$4"; exit 1; }
  printf '%s\n' "$render"
  exit 0
fi
: "${RENDER_DIGEST:?no RENDER_DIGEST: apply only the render deploy/diff.sh showed (docs/deploy-pipeline.md)}"
# Set but empty is a digest lost on the way here, not a request for the config directory's path.
[ -z "${UNI_CONFIG_DIGEST+set}" ] || [ -n "$UNI_CONFIG_DIGEST" ] ||
  { echo "refused: UNI_CONFIG_DIGEST is set but empty: apply only the uni-config deploy/uniconfig.sh digest recorded" >&2; exit 1; }
timeout=${OPERATOR_APPLY_TIMEOUT:-900} interval=${OPERATOR_APPLY_INTERVAL:-10}
ctx=$(kubectl config current-context)
want_ctx=gke_${GCP_PROJECT:-tacplus-dev}_${ZONE:-us-central1-a}_${CLUSTER:-dev}
[ "$ctx" = "$want_ctx" ] || { echo "kube context is $ctx, not $want_ctx, the cluster seatrials deploys to" >&2; exit 1; }
cd "$here"
ns=$(deploy/namespaces.sh platform)
deploy/kernel-installation.sh established "$ns"
deployment=$(yq '.deployment // ""' deploy/bootstrap/operator.yaml)
[ -n "$deployment" ] || { echo "deploy/bootstrap/operator.yaml names no deployment: the operator is installed only in a deployment's namespace" >&2; exit 1; }
[ -n "${UNI_CONFIG_DIGEST:-}" ] || bin/schematic-operator generate
# By digest, as deploy/diff.sh renders: each service's image of the lock's fingerprint (images/build.sh digests),
# so a new image changes its pod template and the pods roll (#73, #99). The chart's operator renders with it too.
images/build.sh digests > deploy/bootstrap/images.yaml
check_render() {
  if [ "$digest" != "$RENDER_DIGEST" ]; then
    echo "refused: this render is $digest, not $RENDER_DIGEST, the one diff showed; run the pipeline again" >&2
    exit 1
  fi
}
if [ -z "${UNI_CONFIG_DIGEST:-}" ]; then
  digest=sha256:$(bin/schematic-operator apply --dry-run | sha256sum | cut -d' ' -f1)
  check_render
fi
image=$(images/build.sh operator-ref) || { echo "refused: no operator image for this commit (the images job builds it)" >&2; exit 1; }

tmp=$(mktemp -d)
private=
trap 'rm -rf "$tmp" "$private"' EXIT
commit=$(sed -n 's/^operator_commit: *//p' images/pins.yaml)
git clone -q https://github.com/tacplus-dev/operator.git "$tmp/operator" && git -C "$tmp/operator" checkout -q "$commit"
# install_chart POST_RENDERER [VALUE...]: the operator's chart at the pin as the release schematic-operator, through
# that post-renderer, with these further values.
install_chart() {
  local post=$1
  shift
  helm upgrade --install schematic-operator "$tmp/operator/helm" --namespace "$ns" --wait --timeout 5m \
    --post-renderer "$post" \
    --set-string operator.deployment="$deployment" --set-string operator.image="$image" \
    --set-string operator.imagePullSecret= "$@"
}
if [ -n "${UNI_CONFIG_DIGEST:-}" ]; then
  # The uni-config (#28). The document holds secrets: a shell variable and pipes only (printf is a builtin, so it
  # is no process's argument; no here-string, which bash may keep in a temporary file), and never traced.
  set +x
  # First, with nothing created yet: the pinned chart, rendered with the values it is installed with below, as an
  # install and as an upgrade, must have the operator read the document from the Secret applied below, and render
  # no such Secret itself, in a List or not, and no hook (uni_config_support, above; `helm template` prints a
  # chart's hooks with the rest, so it is given no --no-hooks). A render that fails is refused too.
  # chart_support true|false: that one predicate on the chart's render as an upgrade (true) or as an install.
  chart_support() {
    helm template schematic-operator "$tmp/operator/helm" --namespace "$ns" --is-upgrade="$1" \
    --set-string operator.deployment="$deployment" --set-string operator.image="$image" \
    --set-string operator.imagePullSecret= | uni_config_support "$ns" "$image"
  }
  # Both renders, before any write: `helm upgrade --install` below installs a release that is not there and
  # upgrades one that is, and a chart can render the two differently (.Release.IsInstall, .Release.IsUpgrade).
  # A chart that mounts the Secret in one only would have it applied and then an operator rolled out without it.
  # Helm's stderr on either render (and yq's and jq's on what it rendered) is withheld, as its output is below:
  # a render that fails is the fixed line.
  for render in install upgrade; do
    support=$(chart_support "$([ "$render" = upgrade ] && echo true || echo false)" 2>/dev/null) || support=
    [ "$support" = supported ] ||
      { echo "refused: the operator chart at $commit, rendered as an $render," \
          "${support:-could not be checked for its uni-config mount}; nothing was created or changed" >&2; exit 1; }
  done
  # `helm template` only predicts the render (it cannot see the cluster: lookup, the release that is there). So,
  # still with nothing created, the render Helm itself makes for this release: a server dry run of the very
  # install below, with this script as its post-renderer (the block at the top), which holds that render to the
  # same predicate. A dry run creates and changes nothing. Its output is withheld as the install's is.
  # uni: what both helm calls of this path are given beside the chart's values. The post-renderer's mode and its
  # three arguments, explicitly; and --no-hooks, since Helm shows a post-renderer no hook: a hook only Helm's own
  # render holds (a Secret uni-config behind a lookup) would pass every check here and then be run. None runs.
  uni=(--post-renderer-args uni-config-post-render --post-renderer-args "$ns" --post-renderer-args "$image"
    --post-renderer-args "$tmp/render.refusal" --no-hooks)
  install_chart "$here/deploy/apply.sh" "${uni[@]}" --dry-run=server >/dev/null 2>&1 ||
    { if [ -s "$tmp/render.refusal" ]; then
        echo "refused: the operator chart at $commit, as Helm renders it for this release (a server dry run)," \
          "$(cat "$tmp/render.refusal"); nothing was created or changed" >&2
      else
        echo "refused: Helm's server dry run of the operator chart at $commit failed (its output is withheld);" \
          "nothing was created or changed" >&2
      fi
      exit 1; }
  # The whole document before any kubectl: one that does not assemble, validate or match the digest is no Secret,
  # not an empty one. deploy/uniconfig.sh says why, without the operator's output.
  doc=$(OPERATOR="$here/bin/schematic-operator" UNI_CONFIG_DIGEST="$UNI_CONFIG_DIGEST" deploy/uniconfig.sh document) &&
    [ -n "$doc" ] || { echo "refused: no uni-config $UNI_CONFIG_DIGEST to apply; nothing was created or changed" >&2; exit 1; }
  # Render exactly the document that will be submitted. As in diff, operator expansion is private and in memory.
  private=$(mktemp -d /dev/shm/uniconfig.XXXXXXXX)
  digest=sha256:$(printf '%s\n' "$doc" | TMPDIR="$private" bin/schematic-operator --uni-config - apply --dry-run 2>/dev/null |
    sha256sum | cut -d' ' -f1) ||
    { echo "refused: the verified uni-config did not render (operator output withheld)" >&2; exit 1; }
  check_render
  # kubectl's own stderr is never shown, from either call, failed or not: a diagnostic or a trace of it can quote
  # what it was given (a failed apply prints the Secret's patch, the document in base64). Only the fixed lines below.
  secret=$(printf '%s\n' "$doc" | kubectl create secret generic uni-config -n "$ns" \
    --from-file=uni-config=/dev/stdin --dry-run=client -o yaml 2>/dev/null) && [ -n "$secret" ] ||
    { echo "refused: kubectl did not make the Secret uni-config's manifest (its output is withheld);" \
        "nothing was created or changed" >&2; exit 1; }
  unset doc
  echo "applying uni-config $UNI_CONFIG_DIGEST and render $digest through the operator ($image) in $ns"
  printf '%s\n' "$secret" | kubectl apply -f - >/dev/null 2>&1 ||
    { echo "the Secret uni-config was not applied in $ns (kubectl's output is withheld: it can quote the Secret);" \
        "the operator's chart is not installed" >&2; exit 1; }
  unset secret
  # No config.settings, config.crypto, config.images or config.bundle, and no operator.localImages: the operator
  # refuses to start beside any config.* value, and the registry is the document's local_images.
  # The dry run above was this install's render a moment ago, not now: this script is the post-renderer here
  # too, and Helm applies nothing of a chart it refuses. Such a refusal comes after the Secret was applied (the
  # verified document, but a write all the same): the two are not one write, and that order is open (the header).
  # Helm's own output is never shown, failed or not: its diagnostics are not this script's to vouch for once the
  # Secret is applied, and the operator's log can quote the document, so it is not read. Fixed lines only.
  install_chart "$here/deploy/apply.sh" "${uni[@]}" >/dev/null 2>&1 ||
    { if [ -s "$tmp/render.refusal" ]; then
        echo "refused: the operator chart at $commit, as Helm rendered it for this release, $(cat "$tmp/render.refusal");" \
          "the Secret uni-config is applied in $ns, the chart is not installed or upgraded" >&2
      else
        echo "the operator did not come up in $ns on the uni-config (Helm's output and the operator's log are" \
          "withheld: they can quote the Secret uni-config)" >&2
      fi
      exit 1; }
else
  # The config directory but what the chart mounts on its own (operator.yaml,
  # crypto.yaml, images.yaml) and what the operator generates there (configs/), as
  # the chart's config.bundle: a base64 tar.gz, the same bytes for the same files.
  find deploy/bootstrap -mindepth 1 -maxdepth 1 ! -name operator.yaml ! -name crypto.yaml ! -name images.yaml ! -name configs \
    -printf '%f\n' | LC_ALL=C sort > "$tmp/bundle.list"
  tar --format=ustar --sort=name --mtime=@0 --owner=0 --group=0 --numeric-owner -C deploy/bootstrap -cf - -T "$tmp/bundle.list" |
    gzip -n | base64 -w0 > "$tmp/bundle.b64"

  echo "applying render $digest through the operator ($image) in $ns"
  install_chart "$here/deploy/operator-post-render.sh" --set-string operator.localImages="$SCHEMATIC_LOCAL_IMAGES" \
    --set-file config.settings=deploy/bootstrap/operator.yaml --set-file config.crypto=deploy/bootstrap/crypto.yaml \
    --set-file config.images=deploy/bootstrap/images.yaml --set-file config.bundle="$tmp/bundle.b64" ||
    { echo "the operator did not come up in $ns:" >&2
      kubectl logs -n "$ns" deployment/schematic-operator --all-containers --tail=80 2>&1 | sed 's/^/operator| /' >&2
      exit 1; }
fi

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
    # With the uni-config the log is not read, into a file or onto this output: the operator holds the Secret
    # uni-config and its log can quote the document. A fixed line instead; the revisions above are labels only.
    [ -z "${UNI_CONFIG_DIGEST:-}" ] ||
      { echo "the operator's log is withheld: it can quote the Secret uni-config" >&2; exit 1; }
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
