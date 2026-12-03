#!/usr/bin/env bash
# Copyright (c) 2026 Jody Scott
# SPDX-License-Identifier: Apache-2.0
#
# The security job (#36; tacplus-dev/looper#49's floor, which tacplus-dev/build's
# checks never reach here): this pipeline applies with seatrials' live deploy
# secrets, so its own supply chain is checked on every pipeline.
#
#   OSV-Scanner   the tree's dependency manifests and lock files, at HEAD
#   govulncheck   -mode=binary, every pinned tool binary the pipeline runs (bin/, ci/tools.sh)
#   gitleaks      the history and the tree at HEAD, with .gitleaks.toml and .gitleaksignore
#   Trivy         the CI image the jobs run in (every `image:` of ci/*.gitlab-ci.yml), for this platform,
#                 the test IdP's images (#41: every container of test-idp/*.yaml), for the architecture
#                 its nodeSelector picks, Cloud Build's builder images (#117: every substitution of
#                 images/*.cloudbuild.yaml pinned by digest, _BINFMT and _BUILDKIT), for its amd64
#                 workers, and the operator chart's init container (images/pins.yaml
#                 operator_init_image, #76), for each of images/pins.yaml's platforms
#
# The policy, looper-scan's (tacplus-dev/looper#225, #72): a land fails only on what ships. Each
# finding has a scope, set by the scan that found it:
#
#   shipped   OSV-Scanner on the tree, gitleaks, and Trivy on the image this repository ships into the
#             fleet (the operator's init image); an image both shipped and tooling is shipped
#   tooling   govulncheck on bin/, Trivy on the CI images, on Cloud Build's builder images (#117), and
#             on the test IdP's images (#116: test tooling, not what tacplus-dev releases; tacplus-dev/roadmap
#             decisions/security-gates-ship-only-2026-11-23.md, release-cycle-2026-12-01.md rule 7):
#             reported, and filed by the nightly scan, never failing
#
# Any shipped secret fails, and so does a shipped HIGH or CRITICAL finding with a
# fixed version, unless an unexpired entry of security-exceptions.yaml accepts it
# (by its id or an alias; an entry accepts a tooling finding too). An entry has
# exactly id, reason, decided_by and expires (YYYY-MM-DD); one that has expired,
# or says less or more, fails, and so does a tool that cannot run, on a tooling
# target too, except Trivy on a tooling image (a CI image, a builder image, the test IdP's): a scan
# of it that errors out (#79) is reported, never failing, while a shipped image
# that cannot be scanned still fails. The JSON report, every finding with its scope and whether
# it fails or is accepted, is $SECURITY_OUT/report.json (the job's artifact; raw/ has each tool's own).
#
#   ci/security.sh [REPO]   # needs git, jq, yq and the pinned scanners (ci/tools.sh builds them into bin/)
#
# SECURITY_OUT (default REPO/security), SECURITY_BIN (default REPO/bin) and
# SECURITY_IMAGES (default the CI images above, one per line; the builder and deployed ones are scanned either way)
# override what it reads and writes.
set -uo pipefail
repo=$(cd "${1:-$(dirname "$0")/..}" && pwd)
out=${SECURITY_OUT:-$repo/security}
bin=${SECURITY_BIN:-$repo/bin}
rm -rf "$out" && mkdir -p "$out/raw" "$out/norm" || exit 1
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
started=$(date -u +%Y-%m-%dT%H:%M:%SZ)
today=${started%%T*}
commit=$(git -C "$repo" rev-parse HEAD) || exit 1
problems=()
problem() { problems+=("$1"); echo "security: $1" >&2; }
# A problem in tooling: reported (the summary, the report and the verdict name it), never failing.
reported=()
report() { reported+=("$1"); echo "security: $1 (tooling: reported, never failing)" >&2; }
need() { command -v "$1" >/dev/null || { problem "$1: not installed (ci/tools.sh)"; return 1; }; }
for t in git jq yq; do command -v "$t" >/dev/null || { echo "security: $t is not installed" >&2; exit 1; }; done

# The committed tree at HEAD (an uncommitted file, such as the git-ignored
# deploy/bootstrap/crypto.yaml, is never scanned or reported).
tree=$work/tree
mkdir -p "$tree" && git -C "$repo" archive HEAD | tar -x -C "$tree" || exit 1

# A finding, normalized as looper-scan's: {tool, kind (sca|secret), id,
# aliases, severity, fix, where, title, scope (shipped|tooling)}.
JQ_LIB='
def bucket: if . == null then "UNKNOWN" elif . >= 9 then "CRITICAL" elif . >= 7 then "HIGH"
  elif . >= 4 then "MEDIUM" elif . > 0 then "LOW" else "UNKNOWN" end;
def finding($tool; $kind; $id; $aliases; $sev; $fix; $where; $title):
  {tool: $tool, kind: $kind, id: $id, aliases: ($aliases // [] | map(select(. != $id)) | unique),
   severity: $sev, fix: $fix, where: $where, title: ($title // "" | tostring | .[0:300]), scope: $scope};
'
norm() { # name scope jq-program raw [jq args...]
  local name=$1 scope=$2 prog=$3 raw=$4; shift 4
  jq -s --arg scope "$scope" "$@" "$JQ_LIB $prog" "$raw" > "$out/norm/$name.json" || problem "$name: its report could not be read"
}

# OSV-Scanner: the manifests and lock files of the tree (exit 1: found some; 128: no manifest).
if need osv-scanner; then
  rc=0
  osv-scanner scan source -r --no-call-analysis=all --format json --output-file "$out/raw/osv-scanner.json" "$tree" \
    >/dev/null 2>"$out/raw/osv-scanner.log" || rc=$?
  case $rc in
    0|1) norm osv-scanner shipped '
           [.[0].results[]? | (.source.path | ltrimstr($root + "/")) as $where | .packages[]? | .package as $p
            | (.vulnerabilities // []) as $vs | .groups[]? | . as $g
            | ([$vs[] | select(.id as $i | $g.ids | index($i)) | .affected[]?.ranges[]?.events[]? | .fixed // empty] | length > 0) as $fix
            | finding("osv-scanner"; "sca"; $g.ids[0]; ($g.aliases + $g.ids);
                      ($g.max_severity | if . == null or . == "" then null else tonumber end | bucket);
                      $fix; ($p.name + "@" + ($p.version // "") + " (" + $where + ")");
                      ([$vs[] | select(.id == $g.ids[0]) | .summary // empty][0]))]' \
           "$out/raw/osv-scanner.json" --arg root "$tree" ;;
    128) echo '[]' > "$out/norm/osv-scanner.json" ;;
    *) problem "osv-scanner exited $rc: $(grep -m1 -i error "$out/raw/osv-scanner.log")" ;;
  esac
fi

# govulncheck: each pinned binary, the vulnerable symbols it holds.
binaries=()
while IFS= read -r b; do binaries+=("$b"); done < <(find "$bin" -maxdepth 1 -type f -perm -u+x 2>/dev/null | LC_ALL=C sort)
((${#binaries[@]})) || problem "no pinned tool binaries in ${bin#"$repo"/}/ to check (ci/tools.sh builds them)"
if need govulncheck; then
  for b in "${binaries[@]}"; do
    name=${b##*/}
    if ! govulncheck -mode=binary -format json "$b" > "$out/raw/govulncheck-$name.json" 2>"$out/raw/govulncheck-$name.log"; then
      problem "govulncheck: ${b#"$repo"/}: $(grep -m1 . "$out/raw/govulncheck-$name.log")"; continue
    fi
    norm "govulncheck-$name" tooling '
      ([.[] | .osv // empty | {(.id): .}] | add // {}) as $osv
      | [.[] | .finding // empty | select(.trace[0].function != null)] | unique_by(.osv)
      | map(.trace[0] as $t
        | finding("govulncheck"; "sca"; .osv; ($osv[.osv].aliases // []); "HIGH"; ((.fixed_version // "") != "");
                  ($where + " (" + ($t.module // "") + "@" + ($t.version // "") + ", " + ($t.package // "") + "." + ($t.function // "") + ")");
                  $osv[.osv].summary))' \
      "$out/raw/govulncheck-$name.json" --arg where "${b#"$repo"/}"
  done
fi

# gitleaks: the history (each commit's additions) and the tree at HEAD.
if need gitleaks; then
  for scan in history tree; do
    rc=0
    if [ "$scan" = history ]; then
      gitleaks git --no-banner --redact --exit-code 0 --config "$repo/.gitleaks.toml" -f json -r "$out/raw/gitleaks-$scan.json" "$repo" \
        >/dev/null 2>"$out/raw/gitleaks-$scan.log" || rc=$?
    else
      gitleaks dir --no-banner --redact --exit-code 0 --config "$repo/.gitleaks.toml" -f json -r "$out/raw/gitleaks-$scan.json" "$tree" \
        >/dev/null 2>"$out/raw/gitleaks-$scan.log" || rc=$?
    fi
    [ "$rc" = 0 ] || { problem "gitleaks ($scan) exited $rc: $(tail -1 "$out/raw/gitleaks-$scan.log")"; continue; }
    norm "gitleaks-$scan" shipped '
      [.[0][]? | (.File | ltrimstr($root + "/")) as $f
       | (if $scan == "history" then .Fingerprint else $f + ":" + .RuleID + ":" + (.StartLine | tostring) end) as $id
       | finding("gitleaks"; "secret"; $id; [.RuleID]; "CRITICAL"; true;
                 (if $scan == "history" then "commit " + .Commit[0:12] + ": " else "HEAD: " end) + $f + ":" + (.StartLine | tostring);
                 .Description)]' \
      "$out/raw/gitleaks-$scan.json" --arg root "$tree" --arg scan "$scan"
  done
fi

# Trivy: the CI image, as this platform's jobs run it, and the images this
# repository deploys itself (#41), each as its nodes run it.
images=()
if [ -n "${SECURITY_IMAGES+set}" ]; then
  while IFS= read -r i; do [ -z "$i" ] || images+=("$i"); done <<<"$SECURITY_IMAGES"
else
  while IFS= read -r i; do [ -z "$i" ] || images+=("$i"); done < <(
    yq -N '.. | select(tag == "!!map" and has("image")) | .image | select(tag == "!!str")' "$tree"/ci/*.gitlab-ci.yml | LC_ALL=C sort -u)
fi
((${#images[@]})) || problem "no CI image to check in ci/*.gitlab-ci.yml"
case $(uname -m) in aarch64|arm64) platform=linux/arm64 ;; *) platform=linux/amd64 ;; esac
# Each image's scope, and what it is, for a scan's error: "the CI image", "the test IdP's image"
# (tooling) or "the deployed image" (shipped).
platforms=() scopes=() kinds=()
for i in "${images[@]+"${images[@]}"}"; do platforms+=("$platform") scopes+=(tooling) kinds+=("the CI image"); done
# shipped IMAGE PLATFORM: an image this repository ships; one it already lists as tooling becomes shipped.
shipped() {
  local k
  for k in "${!images[@]}"; do
    [ "${images[k]} ${platforms[k]}" != "$1 $2" ] || { scopes[k]=shipped kinds[k]="the deployed image"; return; }
  done
  images+=("$1") platforms+=("$2") scopes+=(shipped) kinds+=("the deployed image")
}
# tooling IMAGE PLATFORM KIND: an image the CI runs but tacplus-dev does not release (the test IdP's,
# #116; Cloud Build's builder images, #117); one already listed keeps its scope.
tooling() {
  local k
  for k in "${!images[@]}"; do
    [ "${images[k]} ${platforms[k]}" != "$1 $2" ] || return 0
  done
  images+=("$1") platforms+=("$2") scopes+=(tooling) kinds+=("$3")
}
# The test IdP's: every container of test-idp/*.yaml (its Keycloak and haproxy), for the
# architecture its pod's nodeSelector picks, else this platform's.
deployed=("$tree"/test-idp/*.yaml)
if [ -e "${deployed[0]}" ]; then
  if yq -N '.. | select(tag == "!!map" and has("containers")) | (.nodeSelector["kubernetes.io/arch"] // "") as $a
            | (.containers + (.initContainers // []))[] | .image + " " + $a' "${deployed[@]}" > "$work/deployed" 2>"$work/deployed.err"; then
    while read -r i a; do
      [ -n "$i" ] || continue
      tooling "$i" "linux/${a:-${platform#linux/}}" "the test IdP's image"
    done < <(LC_ALL=C sort -u "$work/deployed")
  else
    problem "test-idp/*.yaml: its images could not be read: $(grep -m1 . "$work/deployed.err")"
  fi
fi
# Cloud Build's builder images (#117): every substitution of images/*.cloudbuild.yaml pinned by
# digest (service.cloudbuild.yaml's _BINFMT and _BUILDKIT), for the platform its workers run them on:
# options.machineType is an E2, amd64.
builders=("$tree"/images/*.cloudbuild.yaml)
if [ -e "${builders[0]}" ]; then
  if yq -N '.substitutions // {} | .[] | select(tag == "!!str" and test("@sha256:[0-9a-f]+$"))' "${builders[@]}" \
       > "$work/builders" 2>"$work/builders.err"; then
    while IFS= read -r i; do
      [ -z "$i" ] || tooling "$i" linux/amd64 "Cloud Build's builder image"
    done < <(LC_ALL=C sort -u "$work/builders")
  else
    problem "images/*.cloudbuild.yaml: its builder images could not be read: $(grep -m1 . "$work/builders.err")"
  fi
fi
# The operator chart's init container (deploy/operator-post-render.sh pins it, #76), on the platforms the
# fleet runs on.
if [ -f "$tree/images/pins.yaml" ]; then
  i=$(sed -n 's/^operator_init_image: *//p' "$tree/images/pins.yaml")
  for a in $(sed -n 's/^platforms: *\[\(.*\)\] *$/\1/p' "$tree/images/pins.yaml" | tr ',' ' '); do
    [ -z "$i" ] || shipped "$i" "linux/$a"
  done
fi
if need trivy; then
  n=0
  for i in "${images[@]}"; do
    n=$((n + 1)); rc=0
    # --timeout: the CI image is large (Swift, JDK, .NET); Trivy's default 5m ran out on it (#79).
    trivy image -q --scanners vuln --timeout 20m --platform "${platforms[n - 1]}" --format json -o "$out/raw/trivy-$n.json" "$i" \
      2>"$out/raw/trivy-$n.log" || rc=$?
    if [ "$rc" != 0 ]; then
      if [ "${scopes[n - 1]}" = tooling ]; then report "trivy: ${kinds[n - 1]} $i could not be scanned: exited $rc: $(tail -1 "$out/raw/trivy-$n.log")"
      else problem "trivy: ${kinds[n - 1]} $i could not be scanned: exited $rc: $(tail -1 "$out/raw/trivy-$n.log")"; fi
      continue
    fi
    norm "trivy-$n" "${scopes[n - 1]}" '
      [.[0].Results[]? | .Target as $t | (.Vulnerabilities // [])[]
       | finding("trivy"; "sca"; .VulnerabilityID; []; (.Severity // "UNKNOWN"); ((.FixedVersion // "") != "");
                 (.PkgName + "@" + (.InstalledVersion // "") + " (" + $image + ": " + $t + ")"); .Title)]' \
      "$out/raw/trivy-$n.json" --arg image "$i"
  done
fi

# The exceptions: exactly id, reason, decided_by and expires (YYYY-MM-DD), each unexpired.
exceptions='[]'
if [ -f "$tree/security-exceptions.yaml" ]; then
  if ! exceptions=$(yq -o=json '.' "$tree/security-exceptions.yaml" 2>"$work/exc.err" |
                    jq -c 'if type == "object" and (keys == ["exceptions"]) and (.exceptions | type == "array" or . == null)
                           then .exceptions // [] else error("it is not a list exceptions:") end' 2>>"$work/exc.err"); then
    problem "security-exceptions.yaml: $(grep -m1 . "$work/exc.err")"; exceptions='[]'
  fi
fi
while IFS= read -r e; do [ -z "$e" ] || problem "$e"; done < <(jq -r --arg today "$today" '.[] |
  if type != "object" then "security-exceptions.yaml: an entry that is not id, reason, decided_by and expires"
  elif (keys - ["id", "reason", "decided_by", "expires"]) != [] then
    "exception \(.id // "?"): \(keys - ["id", "reason", "decided_by", "expires"] | join(", ")): an entry has only id, reason, decided_by and expires"
  elif ([.id, .reason, .decided_by] | map(type == "string" and . != "") | all | not) then
    "exception \(.id // "?"): it needs an id, a reason and who decided (decided_by)"
  elif ((.expires | tostring) | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}$") | not) then
    "exception \(.id): expires \(.expires | tostring | @json) is not a date YYYY-MM-DD"
  elif (.expires | tostring) < $today then "exception \(.id) expired on \(.expires) (\(.decided_by): \(.reason))"
  else empty end' <<<"$exceptions")

# The policy, and the report.
norms=("$out"/norm/*.json)
[ -e "${norms[0]}" ] || norms=(/dev/null)
jq -s --argjson exc "$exceptions" --arg today "$today" '
  [.[][]] | sort_by(.scope) | unique_by([.tool, .id, .where]) | map(
    . as $f
    | ([$exc[] | select(type == "object" and (.expires | tostring) >= $today
                        and (.id as $x | $f.id == $x or any($f.aliases[]; . == $x)))][0]) as $e
    | . + {excepted: ($e.id // null),
           blocking: (.scope == "shipped" and $e == null
                      and (.kind == "secret" or ((.severity == "HIGH" or .severity == "CRITICAL") and .fix)))})
  | sort_by(if .blocking then 0 else 1 end, .scope, {"CRITICAL": 0, "HIGH": 1, "MEDIUM": 2, "LOW": 3}[.severity] // 4, .tool, .id, .where)' \
  "${norms[@]}" > "$work/findings.json" || { problem "the findings could not be read together"; echo '[]' > "$work/findings.json"; }

blocking=$(jq '[.[] | select(.blocking)] | length' "$work/findings.json")
if ((${#problems[@]})); then verdict="fail: ${problems[0]}$( ((${#problems[@]} > 1)) && echo " (and $((${#problems[@]} - 1)) more)")"
elif ((blocking)); then verdict="fail: $blocking finding(s) the policy fails: $(jq -r '[.[] | select(.blocking) | .id][0:3] | join(", ")' "$work/findings.json")"
elif ((${#reported[@]})); then verdict="pass, reporting: ${reported[0]}$( ((${#reported[@]} > 1)) && echo " (and $((${#reported[@]} - 1)) more)")"
else verdict=pass; fi

version() { "$@" 2>/dev/null | grep -m1 . || true; }
jq -n --arg commit "$commit" --arg started "$started" --arg verdict "$verdict" --arg platform "$platform" \
  --slurpfile findings "$work/findings.json" \
  --argjson problems "$(printf '%s\n' "${problems[@]+"${problems[@]}"}" | jq -R . | jq -sc 'map(select(. != ""))')" \
  --argjson reported "$(printf '%s\n' "${reported[@]+"${reported[@]}"}" | jq -R . | jq -sc 'map(select(. != ""))')" \
  --argjson images "$(printf '%s\n' "${images[@]+"${images[@]}"}" | jq -R . | jq -sc 'map(select(. != ""))')" \
  --argjson binaries "$(for b in "${binaries[@]+"${binaries[@]}"}"; do echo "${b#"$repo"/}"; done | jq -R . | jq -sc .)" \
  --arg osv "$(version osv-scanner --version)" --arg govulncheck "$(version govulncheck -version)" \
  --arg gitleaks "$(version gitleaks version)" --arg trivy "$(version trivy version)" '
  {commit: $commit, started: $started, verdict: $verdict, problems: $problems, reported: $reported,
   tools: {"osv-scanner": $osv, govulncheck: $govulncheck, gitleaks: $gitleaks, trivy: $trivy},
   images: $images, platform: $platform, binaries: $binaries, findings: $findings[0]}' > "$out/report.json"

# The summary: what fails, the tooling's (#72, #116), what is accepted, and why.
jq -r '[.findings[] | select(.scope == "tooling" and .excepted == null)] as $tooling
  | "\(.findings | length) finding(s): \([.findings[] | select(.blocking)] | length) failing the policy, \($tooling | length) tooling (reported, never failing), \([.findings[] | select(.excepted)] | length) accepted by security-exceptions.yaml; checked \(.binaries | length) binaries and \(.images | join(", ")) (\(.platform))",
       (.problems[] | "problem: \(.)"),
       (.reported[] | "reported, never failing (tooling): \(.)"),
       (.findings[] | select(.blocking) | "FAIL \(.severity) \(.tool) \(.id): \(.where)\(if .title != "" then ": " + .title else "" end)"),
       (if $tooling != [] then "Tooling (reported, never failing):" else empty end),
       ($tooling[] | "tooling \(.severity) \(.tool) \(.id): \(.where)\(if .title != "" then ": " + .title else "" end)"),
       (.findings[] | select(.excepted) | "accepted \(.excepted): \(.tool) \(.id) \(.where)")' "$out/report.json"
if [ "$verdict" = pass ]; then echo "security verdict: pass ($commit)"; exit 0; fi
if [ "${verdict%%,*}" = pass ]; then echo "security verdict: pass ($commit), reporting: ${verdict#pass, reporting: }"; exit 0; fi
echo "security verdict: FAIL: ${verdict#fail: } (${out#"$repo"/}/report.json)"
exit 1
