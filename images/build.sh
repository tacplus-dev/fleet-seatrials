#!/usr/bin/env bash
# Copyright (c) 2026 Jody Scott
# SPDX-License-Identifier: Apache-2.0
#
# Builds the fleet's images on Cloud Build, one per service in fleet.lock, from
# the exact commits the lock names, against this checkout's build/proto.
#
#   images/build.sh build-image        # the build image, whatever the registry holds
#   images/build.sh all                # every service in fleet.lock
#   images/build.sh kernel gateway     # some services
#   images/build.sh changed            # only the services whose fingerprint has no image yet
#                                      # (and, the build image new, one of each language)
#   images/build.sh fingerprint        # print each service's fingerprint and whether it is built
#   images/build.sh operator           # the fleet's operator image (`all` and `changed` build it too)
#   images/build.sh operator-ref       # print the operator image of this checkout, by digest; fail if unbuilt
#   images/build.sh build-image-ref    # print the build image of this checkout, by digest; fail if unbuilt
#   images/build.sh digests            # print the operator's images.yaml: each service's image by digest
#   WAIT=1 images/build.sh changed     # and wait for every build submitted; fail if one fails
#   IMAGES_FAILED_DIR=d WAIT=1 ...     # and write each failed build's log to d/<service>.log (#112)
#
# Service builds are submitted asynchronously and run in parallel. With WAIT=1
# (the deploy pipeline's images stage) the script then waits for each one and
# fails, naming the service, unless every one succeeds, so nothing deploys
# against an image that does not exist.
#
# Each image is built for the platforms in images/pins.yaml (`platforms:
# [arm64]`; `[arm64, amd64]` builds both): one image per platform, tagged
# fp-<hash>-<arch>, and the tags below name one multi-arch index over them.
# A service's image depends on its own repo and on everything it generates
# from. The compiler says what that is: `tacplus fleet build` writes each
# service's inputs_digest into fleet.lock, a hash over the descriptors of the
# service's scope (its contract, its `depends` and what they reach, the sys
# protos; the whole tree for grpc-servers/grpc-clients/states: all). Its
# FINGERPRINT is the hash of the compiler's MAJOR.MINOR, its own commit, that
# digest and the platforms it is built for (Jody, 2026-10-25: "Tacplus should
# tell us so we can skip rebuilds when they are not necessary"). A dependency's commit that changes
# no descriptor in the scope leaves it alone. The image carries it as the tag
# fp-<hash>; `changed` builds a service only when the registry has no image
# with its current fingerprint.
#
# The image the service builds run in, ci/tacplus-build, is tagged the same
# way: fp-<hash> over the tacplus and launcher commits and tacplus's stamp
# (images/pins.yaml) and the content of tacplus-build.Dockerfile and
# tacplus-build.cloudbuild.yaml.
# It is tacplus's build image of the fleet's line with the fleet's tacplus,
# built in it from tacplus's source at tacplus_commit: tacplus publishes no
# tacplus image since 2.4 (tacplus-dev/tacplus#193; #65), and its build image
# runs a pinned release, where the fleet pins a commit.
# Every command that builds a service first builds it (as `build-image` does) when
# the registry has no build image with its current fingerprint, and the
# services run in that tag: tagged by the tacplus commit alone, an image built
# before the Dockerfile gained the launcher was reused forever (#33).
#
# Each service's repo is cloned here at the locked commit and submitted as the
# build source, with build/proto copied in at .fleet/proto; Cloud Build clones
# nothing (the repos are private). Images land at
#   <registry>/schematic/<service>:<fleet commit>  and  :local  and  :fp-<hash>
#
# The operator's image is built the same way (#76): the operator library at
# images/pins.yaml's operator_commit, generated against build/proto as
# deploy/build-operator.sh builds bin/schematic-operator, so the operator in
# cluster renders exactly what that binary renders. It has no published image
# a fleet could run (tacplus-dev/operator#6), and none would know this fleet's
# services. Its fingerprint is over the compiler's and the operator's commits,
# build/proto's content and the platforms; it lands at
# <registry>/schematic/operator, and deploy/apply.sh runs it by digest.
#
# A service fleet.lock pins at a main release (`pinned: true`, #82: the releases
# job relocks the fleet at each green main release, ci/releases.sh) is never
# built here: its image is the release's, by digest. `all`, `changed` and its
# name copy it, once, from the release registry into <registry>/schematic/<service>
# (tagged main-<12 hex>), the same digest, after checking that it has every
# platform in images/pins.yaml; `digests` names it by that digest.
set -euo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
registry=${REGISTRY:-us-central1-docker.pkg.dev/tacplus-dev/seatrials}
tacplus_repo=https://github.com/tacplus-dev/tacplus.git
tacplus_commit=$(sed -n 's/^tacplus_commit: *//p' "$here/images/pins.yaml")
tacplus_version=$(sed -n 's/^tacplus_version: *//p' "$here/images/pins.yaml")
launcher_commit=$(sed -n 's/^launcher_commit: *//p' "$here/images/pins.yaml")
operator_commit=$(sed -n 's/^operator_commit: *//p' "$here/images/pins.yaml")
fleet_commit=$(git -C "$here" rev-parse --short=12 HEAD)
# Every submit stages its source and writes its logs in this bucket. Staged in
# the project's default bucket, gcloud first lists the project's buckets to
# check it owns it, which needs storage.buckets.list on the project; the
# synchronous submits stream their logs, and the default logs bucket needs
# project Viewer. The deploy account has neither (docs/deploy-pipeline.md).
# Every build runs as seatrials-build, which pushes to the registry and writes
# the bucket: the deploy account may act as that account only, and the default
# Cloud Build account has no rights in tacplus-dev (tacplus-dev/cloud#20).
build_bucket=gs://tacplus-dev-seatrials-build
build_sa=projects/tacplus-dev/serviceAccounts/seatrials-build@tacplus-dev.iam.gserviceaccount.com
staging=(--gcs-source-staging-dir "$build_bucket/source" --gcs-log-dir "$build_bucket/logs" --service-account "$build_sa")
# platforms: [arm64, amd64] -> "amd64 arm64", sorted, so the order in pins.yaml
# changes neither the build nor its fingerprint.
platforms=$(sed -n 's/^platforms: *\[\(.*\)\] *$/\1/p' "$here/images/pins.yaml" | tr ', ' '\n\n' | sed '/^$/d' | sort -u | xargs)
for p in $platforms; do
  case "$p" in amd64|arm64) ;; *) echo "images/pins.yaml: unknown platform $p (amd64, arm64)" >&2; exit 1 ;; esac
done
[ -n "$platforms" ] || { echo "images/pins.yaml: platforms is missing or empty: e.g. platforms: [arm64]" >&2; exit 1; }
[ -n "$tacplus_version" ] || { echo "images/pins.yaml: tacplus_version is missing: the stamp tacplus is built with" >&2; exit 1; }
[ -d "$here/build/proto" ] || { echo "build/proto missing: run tacplus fleet build first" >&2; exit 1; }

lock_field() { # service field -> value, from fleet.lock's flat per-service block
  awk -v svc="$1" -v field="$2" '
    /^    - name: / { cur = $3 }
    cur == svc && $1 == field":" { print $2; exit }
  ' "$here/fleet.lock"
}
services() { awk '/^    - name: / { printf "%s ", $3 }' "$here/fleet.lock"; }
# pinned SERVICE: 0 when fleet.lock pins it at a main release, its image the release's.
pinned() { [ "$(lock_field "$1" pinned)" = true ]; }

# fingerprint SERVICE -> sha256 (12 hex) over the compiler MAJOR.MINOR, the
# service's own commit, its inputs_digest and the platforms, one per line.
fingerprint() {
  local minor digest
  minor=$(sed -n 's/^tacplus: *"\{0,1\}\([0-9.]*\)"\{0,1\}$/\1/p' "$here/fleet.lock")
  digest=$(lock_field "$1" inputs_digest)
  [ -n "$digest" ] || { echo "fleet.lock has no inputs_digest for $1: rerun tacplus fleet build" >&2; exit 1; }
  printf 'tacplus %s\nself %s\ninputs %s\nplatforms %s\n' "$minor" "$(lock_field "$1" commit)" "$digest" "$platforms" | shasum -a 256 | cut -c1-12
}

# build_fingerprint -> sha256 (12 hex) over the build image's inputs: the
# tacplus and launcher commits, tacplus's stamp and the files it is built from,
# one per line.
build_fingerprint() {
  printf 'tacplus %s %s\nlauncher %s\ndockerfile %s\ncloudbuild %s\n' "$tacplus_commit" "$tacplus_version" "$launcher_commit" \
    "$(shasum -a 256 < "$here/images/tacplus-build.Dockerfile" | cut -c1-64)" \
    "$(shasum -a 256 < "$here/images/tacplus-build.cloudbuild.yaml" | cut -c1-64)" | shasum -a 256 | cut -c1-12
}

# operator_fingerprint -> sha256 (12 hex) over what the operator image is
# built from: the tacplus commit and stamp, the operator commit, build/proto
# (every file's path and content) and the platforms, one per line.
operator_fingerprint() {
  printf 'tacplus %s %s\noperator %s\nproto %s\nplatforms %s\n' "$tacplus_commit" "$tacplus_version" "$operator_commit" \
    "$(cd "$here/build/proto" && find . -type f -print0 | LC_ALL=C sort -z | xargs -0 shasum -a 256 | shasum -a 256 | cut -c1-64)" \
    "$platforms" | shasum -a 256 | cut -c1-12
}

# built IMAGE FINGERPRINT -> 0 when the registry already holds an image built
# from exactly these inputs. grep reads every tag: with -q it stops at the
# first match, and under pipefail the list's writer, cut off, fails the check.
built() {
  gcloud artifacts docker tags list "$1" --format 'value(tag)' 2>/dev/null | grep -x "fp-$2" > /dev/null
}

# build_build_image: the build image the service steps run in: toolchains +
# this tacplus + the Java launcher, each built from its pinned source placed
# beside the Dockerfile (Cloud Build clones nothing: the repos are private).
build_build_image() {
  rm -rf "$here/images/tacplus" "$here/images/launcher"
  git clone -q "$tacplus_repo" "$here/images/tacplus" && git -C "$here/images/tacplus" checkout -q "$tacplus_commit"
  git clone -q https://github.com/tacplus-dev/launcher.git "$here/images/launcher" \
    && git -C "$here/images/launcher" checkout -q "$launcher_commit"
  rm -rf "$here/images/tacplus/.git" "$here/images/launcher/.git"
  gcloud builds submit "$here/images" --config "$here/images/tacplus-build.cloudbuild.yaml" "${staging[@]}" \
    --substitutions "_REGISTRY=$registry,_TACPLUS_COMMIT=$tacplus_commit,_TACPLUS_VERSION=$tacplus_version,_FINGERPRINT=$build_fp" --quiet
  rm -rf "$here/images/tacplus" "$here/images/launcher"
}

# ensure_build_image: builds the build image unless the registry has one with its
# fingerprint, before any service build is submitted; new_build_image=1 when it
# did.
new_build_image=0
ensure_build_image() {
  if built "$build_image" "$build_fp"; then echo "== tacplus-build unchanged ($build_fp)"; else build_build_image; new_build_image=1; fi
}

# language and go main package, read from the service checkout itself.
service_facts() { # dir name -> "lang main"
  local dir=$1 lang main="."
  lang=$(sed -n 's/^language: *//p' "$dir/tacplus.yaml")
  if [ "$lang" = go ] && [ -d "$dir/cmd/$2" ]; then main="./cmd/$2"; fi
  echo "$lang $main"
}

# service_lang SERVICE -> its language, from its checkout at the locked commit.
service_lang() {
  local src lang
  src=$(mktemp -d)
  git clone -q "$(lock_field "$1" repo)" "$src" && git -C "$src" checkout -q "$(lock_field "$1" commit)"
  lang=$(service_facts "$src" "$1"); rm -rf "$src"
  echo "${lang%% *}"
}

# submit NAME SRC LANG COMMIT FINGERPRINT SUBSTITUTIONS: SRC, a checkout with build/proto at .fleet/proto,
# submitted as NAME's build (service.cloudbuild.yaml), its id noted for wait_builds; SRC is removed.
submit() {
  local name=$1 src=$2 lang=$3 commit=$4 fp=$5 id
  echo "== $name ($lang) @ ${commit:0:12}"
  echo "$lang" >> "$languages"
  # What is built is the checkout as cloned, less its .git. Without a .gcloudignore gcloud leaves out what the
  # checkout's .gitignore names, and the operator's names `cavalier-operator` (its old binaries): its
  # cmd/cavalier-operator was never uploaded, and the build ended "stat /workspace/cmd/cavalier-operator:
  # directory not found" (deploy pipeline 3120764140, 2026-11-26).
  printf '.git\n' > "$src/.gcloudignore"
  id=$(gcloud builds submit "$src" --config "$here/images/service.cloudbuild.yaml" "${staging[@]}" --async --quiet --format 'value(id)' \
    --substitutions "_REGISTRY=$registry,_SERVICE=$name,_LANG=$lang,$6,_COMMIT=$commit,_FLEET_COMMIT=$fleet_commit,_FINGERPRINT=$fp,_PLATFORMS=$platforms,_TACPLUS_IMAGE=$build_image:fp-$build_fp")
  echo "$id"
  echo "$name $id" >> "$submitted"
  rm -rf "$src"
}

build_service() {
  local name=$1 repo commit src
  repo=$(lock_field "$name" repo); commit=$(lock_field "$name" commit)
  src=$(mktemp -d)
  git clone -q "$repo" "$src" && git -C "$src" checkout -q "$commit"
  mkdir -p "$src/.fleet" && cp -R "$here/build/proto" "$src/.fleet/proto"
  read -r lang main <<<"$(service_facts "$src" "$name")"
  submit "$name" "$src" "$lang" "$commit" "$(fingerprint "$name")" "_MAIN=$main"
}

# build_operator: the operator's image, its binary built as deploy/build-operator.sh builds it (generated
# against build/proto, then pkg/bootstrap's go generate), from cmd/cavalier-operator, into the operator's own
# Dockerfile (bin/operator).
build_operator() {
  local src
  src=$(mktemp -d)
  git clone -q https://github.com/tacplus-dev/operator.git "$src" && git -C "$src" checkout -q "$operator_commit"
  mkdir -p "$src/.fleet" && cp -R "$here/build/proto" "$src/.fleet/proto"
  submit operator "$src" go "$operator_commit" "$(operator_fingerprint)" "_MAIN=./cmd/cavalier-operator,_GO_GENERATE=./pkg/bootstrap"
}

# image_ref WHAT IMAGE FINGERPRINT BUILDER: IMAGE's tag fp-FINGERPRINT by digest, <IMAGE>@<digest>; fails,
# saying so and that BUILDER builds it, when the registry has none.
image_ref() {
  local digest
  digest=$(gcloud artifacts docker images describe "$2:fp-$3" --format 'value(image_summary.digest)' 2>&1) &&
    [[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]] ||
    { echo "no $1 image fp-$3 in $2 ($4 builds it): $digest" >&2; exit 1; }
  echo "$2@$digest"
}

# operator_ref: the operator image of this checkout's fingerprint, <registry>/schematic/operator@<digest>.
operator_ref() { image_ref operator "$registry/schematic/operator" "$(operator_fingerprint)" "images/build.sh operator"; }
# digests: the operator's images.yaml (an operator Config carrying only image_digests) on stdout: each service of
# the lock by the digest of its image of this fingerprint, fp-<hash>. The operator then renders each one as
# <registry>/schematic/<service>@<digest>, so a new image changes its pod template and the pods roll; by :local
# alone the template never changes, and deploy AE (#99) ran gateway 0.2.0 on a lock of 0.3.1 (#73). Never :local,
# which names whatever any build pushed last. Fails, naming each service the registry has no such image of.
digests() {
  local s fp digest missing=0
  echo "image_digests:"
  for s in $(services); do
    if pinned "$s"; then
      digest=$(lock_field "$s" image); digest=${digest##*@}
      gcloud artifacts docker images describe "$registry/schematic/$s@$digest" --format 'value(image_summary.digest)' >/dev/null 2>&1 ||
        { echo "no $s image $digest, its main release, in $registry/schematic/$s (images/build.sh changed copies it)" >&2; missing=1; continue; }
      echo "  $s: $digest"; continue
    fi
    fp=$(fingerprint "$s")
    digest=$(gcloud artifacts docker images describe "$registry/schematic/$s:fp-$fp" --format 'value(image_summary.digest)' 2>&1) &&
      [[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]] ||
      { echo "no $s image fp-$fp in $registry/schematic/$s (images/build.sh changed builds it): $digest" >&2; missing=1; continue; }
    echo "  $s: $digest"
  done
  [ "$missing" = 0 ] || exit 1
}

# release_arches NAME DIGEST: the linux architectures of the image NAME@DIGEST, one a line, read from its
# registry with the account's token (an index's platforms, or a single image's config).
release_arches() {
  local host=${1%%/*} path=${1#*/} m config
  ( umask 077; printf 'Authorization: Bearer %s\n' "$(gcloud auth print-access-token)" > "$auth" ) || return 1
  m=$(curl -fsSL -H @"$auth" -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json' \
    "https://$host/v2/$path/manifests/$2") || return 1
  if jq -e '.manifests' <<<"$m" >/dev/null; then
    jq -r '.manifests[] | select(.platform.os == "linux") | .platform.architecture' <<<"$m"
  else
    config=$(jq -er '.config.digest' <<<"$m") || return 1
    curl -fsSL -H @"$auth" "https://$host/v2/$path/blobs/$config" | jq -r '.architecture'
  fi
}

# copy_release SERVICE: its main release image (fleet.lock's image, by digest) into <registry>/schematic/<service>,
# the same digest, unless it is there already; refuses an image missing one of the fleet's platforms.
copy_release() {
  local s=$1 image name digest arches p
  image=$(lock_field "$s" image)
  digest=${image##*@} name=${image%%@*}; name=${name%:*}
  [[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]] || { echo "$s: fleet.lock pins it at $image, not by digest" >&2; exit 1; }
  if gcloud artifacts docker images describe "$registry/schematic/$s@$digest" --format 'value(image_summary.digest)' >/dev/null 2>&1; then
    echo "== $s unchanged ($(lock_field "$s" version), main release)"; return 0
  fi
  arches=$(release_arches "$name" "$digest") ||
    { echo "$s: cannot read the main release image $name@$digest (the deploy account reads the release registry: tacplus-dev/cloud#115)" >&2; exit 1; }
  for p in $platforms; do
    grep -qx "$p" <<<"$arches" ||
      { echo "$s: the main release image $name@$digest has no $p image (it has: $(xargs <<<"$arches")): the fleet runs $platforms" >&2; exit 1; }
  done
  echo "== $s ($(lock_field "$s" version), main release): copied by digest from $name"
  gcloud container images add-tag "$name@$digest" "$registry/schematic/$s:$(lock_field "$s" version)" --quiet >/dev/null &&
    gcloud artifacts docker images describe "$registry/schematic/$s@$digest" --format 'value(image_summary.digest)' >/dev/null ||
    { echo "$s: cannot copy $name@$digest into $registry/schematic/$s" >&2; exit 1; }
}

# failed_log NAME ID: the last 80 lines of a failed build's log, each under the
# service's name, so its cause is in the job's trace (#67): the deploy pipeline
# has no Console. gcloud reads it from the build bucket, where the deploy
# account may read; when it cannot, it says why.
failed_log() {
  local log
  log=$(gcloud builds log "$2" 2>&1) || log="cannot read the log of $2: $log"
  echo "== $1: the last ${LOG_LINES:-80} lines of its log"
  tail -n "${LOG_LINES:-80}" <<<"$log" | sed "s/^/$1| /"
}

# wait_builds: with WAIT=1, waits for every build submitted by this run; fails
# unless all succeed, printing each failed build's log.
wait_builds() {
  [ "${WAIT:-}" = 1 ] && [ -s "$submitted" ] || return 0
  local name id status failed=0
  while read -r name id; do
    while :; do
      status=$(gcloud builds describe "$id" --format 'value(status)')
      case "$status" in QUEUED|PENDING|WORKING|"") sleep "${WAIT_INTERVAL:-30}" ;; *) break ;; esac
    done
    echo "== $name: $status ($id)"
    [ "$status" = SUCCESS ] && continue
    failed=1
    if [ -n "${IMAGES_FAILED_DIR:-}" ]; then
      mkdir -p "$IMAGES_FAILED_DIR"
      failed_log "$name" "$id" | tee >(sed -e '1d' -e "s/^$name| //" > "$IMAGES_FAILED_DIR/$name.log")
    else
      failed_log "$name" "$id"
    fi
  done < "$submitted"
  [ "$failed" = 0 ] || { echo "image builds failed: see the logs above" >&2; exit 1; }
}
build_image=$registry/ci/tacplus-build
build_fp=$(build_fingerprint)
submitted=$(mktemp)
languages=$(mktemp) # the language of every service build submitted, one per line
auth=$(mktemp)      # the registry's Authorization header, for release_arches
trap 'rm -f "$submitted" "$languages" "$auth"' EXIT

case "${1:-}" in
  build-image) build_build_image ;;
  tacplus) echo "images/build.sh: there is no tacplus image since tacplus 2.4 (#65): images/build.sh build-image builds the build image, with the fleet's tacplus" >&2; exit 2 ;;
  all) ensure_build_image; for s in $(services); do if pinned "$s"; then copy_release "$s"; else build_service "$s"; fi; done; build_operator ;;
  operator) ensure_build_image; build_operator ;;
  operator-ref) operator_ref ;;
  # The build image by digest: what the heads run records as the tacplus it built with (#112).
  build-image-ref) image_ref build "$build_image" "$build_fp" "images/build.sh build-image" ;;
  digests) digests ;;
  fingerprint)
    if built "$build_image" "$build_fp"; then echo "tacplus-build $build_fp built"; else echo "tacplus-build $build_fp NEEDS BUILD"; fi
    for s in $(services); do
      if pinned "$s"; then
        digest=$(lock_field "$s" image); digest=${digest##*@}
        if gcloud artifacts docker images describe "$registry/schematic/$s@$digest" >/dev/null 2>&1; then
          echo "$s $(lock_field "$s" version) copied"; else echo "$s $(lock_field "$s" version) NEEDS COPY"; fi
        continue
      fi
      fp=$(fingerprint "$s")
      if built "$registry/schematic/$s" "$fp"; then echo "$s $fp built"; else echo "$s $fp NEEDS BUILD"; fi
    done
    fp=$(operator_fingerprint)
    if built "$registry/schematic/operator" "$fp"; then echo "operator $fp built"; else echo "operator $fp NEEDS BUILD"; fi ;;
  changed)
    ensure_build_image
    unchanged=()
    for s in $(services); do
      if pinned "$s"; then copy_release "$s"; continue; fi
      fp=$(fingerprint "$s")
      if built "$registry/schematic/$s" "$fp"; then echo "== $s unchanged ($fp)"; unchanged+=("$s"); else build_service "$s"; fi
    done
    fp=$(operator_fingerprint)
    if built "$registry/schematic/operator" "$fp"; then echo "== operator unchanged ($fp)"; else build_operator; fi
    # A new build image is an input of no service's fingerprint, so nothing
    # above was built in it for that. It is proven on each language it builds
    # (#56): the first unchanged service of every language no build above has.
    if [ "$new_build_image" = 1 ]; then
      for s in ${unchanged[@]+"${unchanged[@]}"}; do
        lang=$(service_lang "$s")
        grep -qx "$lang" "$languages" && continue
        echo "== $s ($lang): the build image is new ($build_fp): built in it for $lang"
        build_service "$s"
      done
    fi ;;
  "") echo "usage: images/build.sh build-image | all | changed | fingerprint | operator | operator-ref | build-image-ref | digests | <service>..." >&2; exit 2 ;;
  *) ensure_build_image; for s in "$@"; do if pinned "$s"; then copy_release "$s"; else build_service "$s"; fi; done ;;
esac
wait_builds
