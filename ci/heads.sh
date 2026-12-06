#!/usr/bin/env bash
# Copyright (c) 2026 Jody Scott
# SPDX-License-Identifier: Apache-2.0
#
# The heads run (#112; tacplus-dev/roadmap decisions/release-cycle-2026-12-01.md,
# rule 6): a pipeline schedule builds every component's head together, deploys
# it to seatrials with this pipeline and runs the functional suite, and each
# failing case becomes an issue on the component that owns it. A component's
# head (ci/releases.sh heads) is its main release when its release build has
# recorded one (release-<repo>/main/record), well formed; else its main head,
# read from GitHub (git ls-remote ... refs/heads/main). That is main's head,
# not a main proven green: the project looper judges that now, and the records
# (tacplus-dev/looper#389) cannot be waited on. The fleet needs no record to
# build a head: it builds tacplus (ci/tools.sh), every image (images: source)
# and the operator itself from their commits. tacplus's head, by commit, is the
# compiler every service and the operator are generated and built with; each
# service's, by commit (and, from a record, its image digest), is what `tacplus
# fleet build` locks it at (releases.yaml, tacplus-dev/tacplus#981; an entry
# with no image needs a tacplus that admits one under images: source). The
# operator, which publishes no release, is at its main head. The build image is
# built from tacplus's head and recorded by digest.
#
#   ci/heads.sh resolve   the heads into $HEADS_DIR (tools, before ci_github: the records need the job
#                         token): $HEADS_DIR/heads, one line a component (`tacplus <commit> <stamp> [-]`,
#                         `operator <commit>`, `<service> <commit> <image or ->`, `-` a main head with no
#                         record), and the overlay, images/pins.yaml (tacplus's commit and stamp, the
#                         operator's commit) and releases.yaml, put in the checkout; its log in
#                         $HEADS_DIR/resolve.log
#   ci/heads.sh lock      once bin/tacplus is built (ci/tools.sh): tacplus fleet build with that
#                         releases.yaml, its fleet.lock and build/proto into the overlay; lock.log
#   ci/heads.sh apply     the overlay into the checkout: every later job of the heads run (ci_heads)
#   ci/heads.sh report    the day's line and report.json (below) into $HEADS_DIR, from what the run left
#   ci/heads.sh publish   the report and the line into this project's generic package seatrials-heads,
#                         versions <date> and latest, with the job token, in a header file
#
# The report says, for each case of the suite (E2E_RESULTS, deploy/e2e.sh), and for each stage the run
# did not get past (heads/resolve, heads/lock, build/<service> from the images job's failed builds in
# $HEADS_DIR/images, heads/deploy when the suite did not run), whether it passed, failed or waits, on its
# owner (deploy/e2e.yaml's owner; a build's, the service's repository; the run's own stages, this
# repository). report.json holds the line, the counts, the heads (each with its `from`: `main release`, its
# record, or `main head`, main on GitHub; `tag` for a service the heads do not name), the cases, the owners with open
# failures, `file` (an issue a failure, on its owner: its title, labels and body, with the case, the
# heads and the log) and `close` (the title of each case that passed, whose issue on its owner closes).
# The looper files them (tacplus-dev/looper#342, item 4): an open issue of that title gets a comment, a
# closed or missing one a new issue. The line, last in the job's log:
#
#   seatrials heads <date>: <n> passed, <n> failed, <n> waiting; heads: <n> main heads, <n> main releases; open failures: <owner> (<n>), ...
#
# Integration red holds nothing: the report passes whatever the suite says, and no merge, here or in a
# component, waits on this pipeline.
#
#   HEADS_DIR       where the heads run keeps its files (default $CI_PROJECT_DIR/heads)
#   E2E_RESULTS     the suite's results (report; default $HEADS_DIR/e2e.json)
#   TACPLUS_REPO, OPERATOR_REPO   their repositories (default GitHub's)
set -euo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
heads_dir=${HEADS_DIR:-${CI_PROJECT_DIR:-$(dirname "$here")}/heads}
overlay=$heads_dir/overlay
tacplus_repo=${TACPLUS_REPO:-https://github.com/tacplus-dev/tacplus.git}
operator_repo=${OPERATOR_REPO:-https://github.com/tacplus-dev/operator.git}
fleet_repo=tacplus-dev/fleet-seatrials
package=seatrials-heads
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

usage() { echo "usage: ci/heads.sh resolve | lock | apply | report | publish" >&2; exit 2; }

# owner_of URL: a repository's owner/repo, https://github.com/tacplus-dev/pigeon.git's tacplus-dev/pigeon.
owner_of() { local r=${1%/}; r=${r%.git}; r=${r#*://}; r=${r#*/}; echo "$r"; }

# lock_services FILE: "<service> <repo> <commit> <version>" a line, a fleet.lock's services in order.
lock_services() {
  awk '
    /^    - name: / { if (n) print n, r, c, v; n = $3; r = c = v = "" }
    n && $1 == "repo:" { r = $2 } n && $1 == "commit:" { c = $2 } n && $1 == "version:" { v = $2 }
    /^[a-z]/ && n { print n, r, c, v; n = "" }
    END { if (n) print n, r, c, v }' "$1"
}

resolve() {
  local tacplus tacplus_from operator tag version g s c i
  mkdir -p "$overlay/images"
  "$here/ci/releases.sh" heads > "$tmp/records" || { echo "the heads cannot be read (ci/releases.sh heads)" >&2; return 1; }
  read -r _ tacplus tacplus_from < <(grep '^tacplus ' "$tmp/records") || true
  # tacplus's stamp: its newest release tag at that commit, as a build of main past it.
  g=$tmp/tacplus
  git init -q "$g" && git -C "$g" -c credential.helper= fetch -q --filter=tree:0 --tags "$tacplus_repo" "$tacplus" ||
    { echo "cannot fetch tacplus at ${tacplus:0:12} from $tacplus_repo" >&2; return 1; }
  tag=$(git -C "$g" describe --tags --abbrev=0 --match 'v[0-9]*' "$tacplus") ||
    { echo "tacplus ${tacplus:0:12} has no release tag behind it to stamp it with" >&2; return 1; }
  version=$tag-seatrials-heads
  operator=$(git -c credential.helper= ls-remote "$operator_repo" refs/heads/main | awk '{ print $1 }')
  [[ "$operator" =~ ^[0-9a-f]{40}$ ]] || { echo "cannot read the operator's main head ($operator_repo)" >&2; return 1; }
  if [ "$tacplus_from" = - ]; then
    echo "tacplus: its main head ${tacplus:0:12} (no release record), stamped $version"
  else
    echo "tacplus: its main release ${tacplus:0:12}, stamped $version"
  fi
  echo "operator: its main head ${operator:0:12}"
  sed -e "s/^tacplus_commit: .*/tacplus_commit: $tacplus/" -e "s/^tacplus_version: .*/tacplus_version: $version/" \
    -e "s/^operator_commit: .*/operator_commit: $operator/" "$here/images/pins.yaml" > "$overlay/images/pins.yaml"
  # A service at its main head has no release image: its entry is its commit alone (images: source builds it).
  { echo "# The heads run's (ci/heads.sh, #112): each service's main release, from its record, or its main head."
    echo "releases:"
    while read -r s c i; do
      [ "$s" != tacplus ] || continue
      printf '  - name: %s\n    commit: %s\n' "$s" "$c"
      [ "$i" = - ] || printf '    image: %s\n' "$i"
    done < "$tmp/records"; } > "$overlay/releases.yaml"
  grep -q '^  - name:' "$overlay/releases.yaml" || sed -i 's/^releases:$/releases: []/' "$overlay/releases.yaml"
  while read -r s c i; do
    case $s:$c:$i in
      tacplus:*) ;;
      *:-) echo "$s: its main head ${c:0:12} (no release record)" ;;
      *) echo "$s: its main release main-${c:0:12}" ;;
    esac
  done < "$tmp/records"
  { echo "tacplus $tacplus $version${tacplus_from:+ $tacplus_from}"; echo "operator $operator"; grep -v '^tacplus ' "$tmp/records"; } > "$heads_dir/heads"
  apply_overlay
}

lock() {
  [ -f "$here/releases.yaml" ] || { echo "no releases.yaml: run ci/heads.sh resolve first" >&2; return 1; }
  ( cd "$here" && "${TACPLUS:-$here/bin/tacplus}" fleet build ) || { echo "tacplus fleet build of the heads failed" >&2; return 1; }
  rm -rf "$overlay/build/proto" && mkdir -p "$overlay/build" &&
    cp "$here/fleet.lock" "$overlay/fleet.lock" && cp -R "$here/build/proto" "$overlay/build/proto"
  echo "the heads are locked: $(lock_services "$here/fleet.lock" | awk '{ printf "%s %s ", $1, $4 }')"
}

apply_overlay() {
  [ -f "$overlay/images/pins.yaml" ] || { echo "no heads to deploy in $overlay: the tools job resolves them" >&2; return 1; }
  if [ -d "$overlay/build/proto" ]; then rm -rf "$here/build/proto"; fi
  cp -R "$overlay/." "$here/"
  echo "the heads (tacplus $(sed -n 's/^tacplus_commit: *//p' "$here/images/pins.yaml" | cut -c1-12), operator $(sed -n 's/^operator_commit: *//p' "$here/images/pins.yaml" | cut -c1-12)) are this checkout's"
}

# tail_of FILE: its last 200 lines, within 30000 characters (an issue holds 65536).
tail_of() { tail -n 200 "$1" | tail -c 30000; }

report() {
  local results=${E2E_RESULTS:-$heads_dir/e2e.json} date=${REPORT_DATE:-$(date -u +%F)} lockfile cases stage="" s r c v svc
  : > "$tmp/cases"
  # case NAME WHAT OWNER STATUS OUTPUT-FILE: a stage of the run's own, as the suite's cases are; the line
  # counts the suite's cases, and a stage only when it failed.
  case_() { jq -cn --arg name "$1" --arg what "$2" --arg owner "$3" --arg status "$4" --rawfile output "$5" \
    '{$name, $what, $owner, $status, output: ($output | rtrimstr("\n")), reason: "", stage: true}' >> "$tmp/cases"; }
  printf '' > "$tmp/none"
  lockfile=$here/fleet.lock
  [ ! -f "$overlay/fleet.lock" ] || lockfile=$overlay/fleet.lock

  # The heads: tacplus, the operator, then each service as locked (or, before the lock, as resolved).
  : > "$tmp/heads.jsonl"
  if [ -f "$heads_dir/heads" ]; then
    # Each head's `from`: "main release" (its record), "main head" (main on GitHub, no record taken) or "tag".
    read -r _ c v src < <(grep '^tacplus ' "$heads_dir/heads") || true
    jq -cn --arg commit "$c" --arg version "$v" --arg image "$(cat "$heads_dir/build-image" 2>/dev/null || true)" \
      --arg from "$([ "${src:-}" = - ] && echo "main head" || echo "main release")" \
      '{tacplus: {$commit, $version, build_image: $image, $from}}' >> "$tmp/heads.jsonl"
    jq -cn --arg commit "$(awk '$1 == "operator" { print $2 }' "$heads_dir/heads")" \
      '{operator: {$commit, from: "main head"}}' >> "$tmp/heads.jsonl"
    while read -r svc r c v; do
      local rec from=tag image=""
      rec=$(awk -v s="$svc" '$1 == s' "$heads_dir/heads")
      if [ -n "$rec" ] && [ "$(cut -d' ' -f2 <<<"$rec")" != - ]; then
        from="main release" image=$(cut -d' ' -f3 <<<"$rec")
        [ "$image" != - ] || { from="main head" image=""; }
        [ -f "$overlay/fleet.lock" ] || { c=$(cut -d' ' -f2 <<<"$rec"); v=""; }
      fi
      jq -cn --arg name "$svc" --arg repo "$(owner_of "$r")" --arg commit "$c" --arg version "$v" --arg from "$from" --arg image "$image" \
        '{service: {$name, $repo, $commit, $version, $from, $image}}' >> "$tmp/heads.jsonl"
    done < <(lock_services "$lockfile")
  fi

  # The run's own stages, each a case of this repository's, and each service's build its own.
  if [ ! -f "$heads_dir/heads" ]; then
    stage=heads/resolve
    case_ heads/resolve "the heads are read: tacplus's, the operator's and every service's, main release or main head" "$fleet_repo" failed \
      "$([ -f "$heads_dir/resolve.log" ] && echo "$heads_dir/resolve.log" || echo "$tmp/none")"
  else
    case_ heads/resolve "the heads are read: tacplus's, the operator's and every service's, main release or main head" "$fleet_repo" passed "$tmp/none"
    if [ ! -f "$overlay/fleet.lock" ]; then
      stage=heads/lock
      tail_of "$heads_dir/lock.log" > "$tmp/lock.log" 2>/dev/null || true
      case_ heads/lock "tacplus fleet build locks the heads together (their contracts, depends and floors)" "$fleet_repo" failed "$tmp/lock.log"
    else
      case_ heads/lock "tacplus fleet build locks the heads together (their contracts, depends and floors)" "$fleet_repo" passed "$tmp/none"
      # A service's build is judged once the images job ran (a failed build's log in images/), or the suite did.
      if [ -d "$heads_dir/images" ] || [ -f "$results" ]; then
        while read -r svc r _ _; do
          if [ -f "$heads_dir/images/$svc.log" ]; then
            tail_of "$heads_dir/images/$svc.log" > "$tmp/build.log"
            case_ "build/$svc" "$svc's image builds from its head, in the build image of tacplus's main release" "$(owner_of "$r")" failed "$tmp/build.log"
          else
            case_ "build/$svc" "$svc's image builds from its head, in the build image of tacplus's main release" "$(owner_of "$r")" passed "$tmp/none"
          fi
        done < <(lock_services "$lockfile"; echo "operator https://github.com/tacplus-dev/operator.git - -")
        [ -z "$(ls -A "$heads_dir/images" 2>/dev/null)" ] || stage=build
      fi
      if [ -f "$results" ]; then
        case_ heads/deploy "the heads deploy to seatrials and the functional suite runs" "$fleet_repo" passed "$tmp/none"
      elif [ -z "$stage" ]; then
        stage=heads/deploy
        echo "The heads did not deploy, or the suite did not run: see the pipeline ${CI_PIPELINE_URL:-}." > "$tmp/deploy.log"
        case_ heads/deploy "the heads deploy to seatrials and the functional suite runs" "$fleet_repo" failed "$tmp/deploy.log"
      fi
    fi
  fi
  if [ -f "$results" ]; then
    jq -c '.[] | .output |= (split("\n") | .[-200:] | join("\n") | .[-30000:])' "$results" >> "$tmp/cases"
  fi

  jq -s \
    --arg date "$date" --arg pipeline "${CI_PIPELINE_URL:-}" --arg fleet "${FLEET_COMMIT:-}" --arg stage "$stage" \
    --arg fleet_repo "$fleet_repo" --slurpfile heads <(jq -s . "$tmp/heads.jsonl") '
    ($heads[0]) as $h
    | ($h | map(.tacplus // empty) | .[0]) as $tacplus
    | ($h | map(.operator // empty) | .[0]) as $operator
    | ($h | map(.service // empty)) as $services
    | (map(select(.status == "failed"))) as $failed
    | {passed: map(select(.status == "passed" and (.stage | not))) | length, failed: ($failed | length),
       waiting: map(select(.status == "waiting")) | length} as $counts
    | ($failed | group_by(.owner) | map({owner: .[0].owner, failed: map(.name)})
        | sort_by(-(.failed | length), .owner)) as $owners
    | def title: "seatrials heads: \(.name) fails";
      def short: .[:12];
      def from(repo):
        if .from == "main release" then "its main release (release-\(repo)/main/record)"
        elif .from == "main head" then "its main head (no release record)"
        else "its tag: no main release" end;
      def heads_table:
        if $tacplus == null then "The heads could not be read: the run stopped before them.\n"
        else "| Component | Head | From |\n| --- | --- | --- |\n"
          + "| tacplus | `\($tacplus.commit | short)` \($tacplus.version)"
          + (if $tacplus.build_image != "" then ", `\($tacplus.build_image)`" else "" end) + " | \($tacplus | from("tacplus")) |\n"
          + "| operator | `\($operator.commit | short)` | its main head |\n"
          + ($services | map("| \(.name) | `\(.commit | short)`" + (if .version != "" then " \(.version)" else "" end) + " | "
              + from(.repo | split("/")[1]) + " |\n") | join(""))
        end;
      # Where the heads came from, for the line: "heads: 13 main heads, 1 main release".
      def heads_from:
        if $tacplus == null then ""
        else [$tacplus, $operator] + $services | group_by(.from) | map("\(length) \(.[0].from)\(if length > 1 then "s" else "" end)")
          | "; heads: " + join(", ") end;
      def body:
        "The functional suite'"'"'s case `\(.name)` fails on fleet-seatrials'"'"' heads run of \($date): \(.what).\n\n"
        + "The heads run (tacplus-dev/fleet-seatrials#112; its docs/deploy-pipeline.md, The heads run) builds every "
        + "component'"'"'s head together each day, deploys it to seatrials and runs the functional suite. It comments here "
        + "while the case fails, and closes this issue on the first run where it passes. If the cause is another "
        + "component'"'"'s, move the issue there.\n\n"
        + "Pipeline: \(if $pipeline != "" then $pipeline else "(unknown)" end)"
        + (if $fleet != "" then " (fleet-seatrials `\($fleet | short)`)" else "" end) + "\n\n"
        + "#### The heads\n\n" + heads_table + "\n"
        + "#### The log\n\n~~~~\n\(if .output != "" then .output else "(no output)" end)\n~~~~\n";
    {date: $date, pipeline: $pipeline, fleet_commit: $fleet,
     line: ("seatrials heads \($date): \($counts.passed) passed, \($counts.failed) failed, \($counts.waiting) waiting"
       + (if $stage != "" then " (the suite did not run: \(if $stage == "build" then "build" else $stage end))" else "" end)
       + heads_from
       + "; open failures: "
       + (if ($owners | length) == 0 then "none" else ($owners | map("\(.owner) (\(.failed | length))") | join(", ")) end)),
     counts: $counts,
     heads: {tacplus: $tacplus, operator: $operator, services: $services},
     owners: $owners,
     cases: .,
     file: ($failed | map({repo: .owner, title: title, labels: ["bug"], case: .name, body: body})),
     close: (map(select(.status == "passed")) | map({repo: .owner, title: title, case: .name,
       comment: "`\(.name)` passes on the heads run of \($date): \(if $pipeline != "" then $pipeline else "(unknown)" end)."}))}
    ' "$tmp/cases" > "$heads_dir/report.json"
  jq -r .line "$heads_dir/report.json" > "$heads_dir/line"
  jq -r '.file[] | "filed on \(.repo): \(.title)"' "$heads_dir/report.json"
  jq -r '.close[] | "closes on \(.repo): \(.title)"' "$heads_dir/report.json"
  cat "$heads_dir/line"
}

publish() {
  local date code v f
  date=$(jq -r .date "$heads_dir/report.json") || { echo "no report to publish: ci/heads.sh report writes it" >&2; return 1; }
  : "${CI_JOB_TOKEN:?no CI_JOB_TOKEN to publish with}" "${CI_API_V4_URL:?}" "${CI_PROJECT_ID:?}"
  ( umask 077; printf 'JOB-TOKEN: %s\n' "$CI_JOB_TOKEN" > "$tmp/auth" )
  for v in "$date" latest; do
    for f in report.json line; do
      code=$(curl -sS -o "$tmp/answer" -w '%{http_code}' -H @"$tmp/auth" --upload-file "$heads_dir/$f" \
        "$CI_API_V4_URL/projects/$CI_PROJECT_ID/packages/generic/$package/$v/$f") || code=${code:-none}
      [[ "$code" == 2?? ]] || { echo "cannot publish $package/$v/$f: HTTP $code $(head -c 300 "$tmp/answer" 2>/dev/null)" >&2; return 1; }
    done
  done
  echo "published: $package/$date and $package/latest (report.json, line)"
}

case "${1:-}" in
  # Their output in the job's log and in <command>.log, for the report.
  resolve|lock) mkdir -p "$heads_dir"; "$1" 2>&1 | tee "$heads_dir/$1.log"; exit "${PIPESTATUS[0]}" ;;
  apply) apply_overlay ;;
  report) mkdir -p "$heads_dir"; report ;;
  publish) publish ;;
  *) usage ;;
esac
