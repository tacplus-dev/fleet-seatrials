#!/usr/bin/env bash
# Copyright (c) 2026 Jody Scott
# SPDX-License-Identifier: Apache-2.0
#
# Tests ci/security.sh (#36) on throwaway repositories: a planted secret fails
# the job, an expired exception fails it, and a clean tree passes; a HIGH or
# CRITICAL finding with a fix in what ships (the tree's lock files, the operator's
# init image, #76) fails unless an unexpired exception accepts it, one with no fix
# does not; one in tooling (a pinned binary, the CI image, #72, and the test IdP's
# images, #116, scanned for their nodes' platform) is reported, never failing; a
# malformed exception and a tool that cannot run fail, except Trivy on a tooling
# image, whose error is reported and passes (#79), while on a shipped image it
# fails; the JSON report is written either way. gitleaks is the real one, with
# this repository's configuration. OSV-Scanner, govulncheck and Trivy are
# stand-ins on PATH that answer what each case sets in $stub (their real runs
# need the network and change with each day's databases). Needs git, gitleaks,
# jq and yq.
#
#   ci/security_test.sh
set -uo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
failed=0
fail() { echo "FAIL $*"; failed=1; }

# The stand-ins: each writes $stub/<tool>.json (or nothing found) where the
# real tool writes its JSON report, and exits $stub/<tool>.rc (default 0);
# each call's arguments are a line of $stub/<tool>.args. A call whose
# arguments end in what $stub/<tool>.fail-on holds fails instead, as Trivy
# does when its scan of a large image runs out of time.
stub=$work/stub
mkdir -p "$work/path" "$stub"
for tool in osv-scanner govulncheck trivy; do
  cat > "$work/path/$tool" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "$stub/$tool.args"
if [ -f "$stub/$tool.fail-on" ] && [[ "\$*" == *" \$(cat "$stub/$tool.fail-on")" ]]; then
  echo "FATAL Fatal error: run error: image scan error: scan error: unable to initialize a scan service: failed to analyze usr/bin/swift-package: semaphore acquire: context deadline exceeded" >&2
  exit 1
fi
out=
while [ \$# -gt 0 ]; do case \$1 in --output-file|-o) out=\$2; shift ;; esac; shift; done
rc=\$(cat "$stub/$tool.rc" 2>/dev/null || echo 0)
[ "\$rc" = 0 ] || { echo "$tool: made to fail" >&2; exit "\$rc"; }
report=\$(cat "$stub/$tool.json" 2>/dev/null || echo '$( [ "$tool" = govulncheck ] && echo '{"config": {}}' || echo '{}')')
if [ -n "\$out" ]; then echo "\$report" > "\$out"; else echo "\$report"; fi
EOF
  chmod +x "$work/path/$tool"
done
export PATH=$work/path:$PATH

# A private key made up here, never committed to this repository.
key() {
  echo "-----BEGIN EC PRIVATE KEY-----"
  head -c 120 /dev/urandom | base64 -w 64
  echo "-----END EC PRIVATE KEY-----"
}
# repo NAME: a repository with this one's gitleaks configuration, one pinned
# tool binary in bin/ and a first commit.
repo() {
  local r=$work/$1
  git init -q "$r"
  git -C "$r" config user.email test@example.invalid
  git -C "$r" config user.name test
  cp "$here/.gitleaks.toml" "$r/"
  mkdir -p "$r/ci" "$r/bin"
  printf 'default:\n  image: registry.example.invalid/ci:1\n' > "$r/ci/deploy.gitlab-ci.yml"
  printf '#!/bin/sh\n' > "$r/bin/tool" && chmod +x "$r/bin/tool"
  echo "# seatrials" > "$r/README.md"
  git -C "$r" add -A && git -C "$r" commit -qm init
  echo "$r"
}
# exceptions REPO ID EXPIRES [EXTRA-LINE]: a security-exceptions.yaml accepting ID until EXPIRES, committed.
exceptions() {
  { echo "exceptions:"
    echo "  - id: $2"
    echo "    reason: \"made up for the test\""
    echo "    decided_by: \"test\""
    echo "    expires: $3"
    [ -z "${4:-}" ] || echo "    $4"
  } > "$1/security-exceptions.yaml"
  git -C "$1" add -A && git -C "$1" commit -qm exceptions
}
# stubs: every stand-in answers nothing found again.
stubs() { rm -f "$stub"/*; }
# A HIGH vulnerability with a fixed version, as each tool reports one.
osv_high() { # fixed?
  jq -n --arg fixed "$1" '{results: [{source: {path: "/src/client/go.mod"}, packages: [{
    package: {name: "golang.org/x/net", version: "0.60.0"},
    vulnerabilities: [{id: "GO-2026-0001", summary: "made up", affected: [{ranges: [{events: [{introduced: "0"}, (if $fixed != "" then {fixed: $fixed} else empty end)]}]}]}],
    groups: [{ids: ["GO-2026-0001"], aliases: ["CVE-2026-0001"], max_severity: "7.5"}]}]}]}'
}
trivy_critical() {
  jq -n '{Results: [{Target: "registry.example.invalid/ci:1 (debian 13)", Vulnerabilities: [
    {VulnerabilityID: "CVE-2026-0002", PkgName: "libssl3", InstalledVersion: "3.0.0", FixedVersion: "3.0.1", Severity: "CRITICAL", Title: "made up"}]}]}'
}
govulncheck_found() {
  echo '{"config": {"db": "https://vuln.go.dev"}}'
  echo '{"osv": {"id": "GO-2026-0003", "aliases": ["CVE-2026-0003"], "summary": "made up"}}'
  echo '{"finding": {"osv": "GO-2026-0003", "fixed_version": "v1.2.3", "trace": [{"module": "example.com/m", "version": "v1.2.2", "package": "example.com/m/p", "function": "F"}]}}'
}

# report NAME JQ: the last scan's report.json satisfies JQ.
report() {
  jq -e "$2" "$work/out/report.json" >/dev/null 2>&1 && echo "ok   $1" ||
    fail "$1: $(jq -c .findings "$work/out/report.json" 2>&1)"
}
# scan NAME WANT REPO [GREP]: ci/security.sh on REPO exits 0 (WANT pass) or
# not (fail), writes its JSON report either way, and says GREP if given.
scan() {
  local out status
  out=$(SECURITY_OUT="$work/out" "$here/ci/security.sh" "$3" 2>&1); status=$?
  case "$2" in
    pass) [ "$status" -eq 0 ] || { fail "$1: status=$status: $out"; return; } ;;
    fail) [ "$status" -ne 0 ] || { fail "$1: status=0: $out"; return; } ;;
  esac
  jq -e --arg want "$2" '.verdict | startswith($want)' "$work/out/report.json" >/dev/null 2>&1 ||
    { fail "$1: no report.json with the verdict $2: $out"; return; }
  [ -z "${4:-}" ] || grep -q -- "$4" <<<"$out" || { fail "$1: does not say \"$4\": $out"; return; }
  echo "ok   $1"
}

stubs
r=$(repo clean)
scan "a clean tree passes" pass "$r" "security verdict: pass"
jq -e '.findings == [] and (.tools | has("osv-scanner") and has("govulncheck") and has("gitleaks") and has("trivy"))
       and .images == ["registry.example.invalid/ci:1"] and .binaries == ["bin/tool"]' "$work/out/report.json" >/dev/null &&
  echo "ok   the report names the tools, the CI image and the binaries scanned" ||
  fail "the report: $(cat "$work/out/report.json")"

r=$(repo secret)
mkdir -p "$r/deploy/bootstrap"
key > "$r/deploy/bootstrap/kernel.yaml"
git -C "$r" add -A && git -C "$r" commit -qm key
scan "a planted secret fails" fail "$r" "private-key"
report "a secret is shipped, and blocking" '.findings | length > 0 and all(.scope == "shipped" and .blocking)'
git -C "$r" rm -q deploy/bootstrap/kernel.yaml && git -C "$r" commit -qm "remove the key"
scan "a secret removed from the tree but in the history still fails" fail "$r" "private-key"

r=$(repo vulnerable)
osv_high 0.62.0 > "$stub/osv-scanner.json"
scan "a HIGH dependency vulnerability with a fix fails" fail "$r" "GO-2026-0001"
report "a lockfile's finding is shipped, and blocking" '.findings == [.findings[] | select(.scope == "shipped" and .blocking)] and (.findings | length) == 1'
exceptions "$r" CVE-2026-0001 2999-01-01
scan "an unexpired exception accepts it, by an alias" pass "$r"
exceptions "$r" GO-2026-0001 2020-01-01
scan "an expired exception fails" fail "$r" "expired on 2020-01-01"
exceptions "$r" GO-2026-0001 2999-01-01 "owner: \"someone\""
scan "an exception with a field beyond id, reason, decided_by and expires fails" fail "$r" "owner"
exceptions "$r" GO-2026-0001 "next month"
scan "an exception whose expiry is not YYYY-MM-DD fails" fail "$r" "not a date"
osv_high "" > "$stub/osv-scanner.json"
exceptions "$r" GO-2026-0009 2999-01-01
scan "a HIGH vulnerability with no fix does not fail" pass "$r"

stubs
r=$(repo image)
trivy_critical > "$stub/trivy.json"
scan "a CRITICAL in the CI image with a fix is tooling: reported, never failing" pass "$r" "Tooling (reported, never failing)"
report "the CI image's finding is tooling, not blocking" '.findings | length == 1 and all(.scope == "tooling" and (.blocking | not) and .id == "CVE-2026-0002")'
scan "the summary lists it, and counts it" pass "$r" "1 tooling (reported, never failing)"
scan "the summary lists the finding" pass "$r" "tooling CRITICAL trivy CVE-2026-0002: libssl3@3.0.0 (registry.example.invalid/ci:1"
exceptions "$r" CVE-2026-0002 2999-01-01
scan "an exception still accepts a tooling finding" pass "$r" "accepted CVE-2026-0002: trivy CVE-2026-0002"
report "the accepted tooling finding is excepted" '.findings | length == 1 and all(.scope == "tooling" and .excepted == "CVE-2026-0002")'
exceptions "$r" CVE-2026-0002 2020-01-01
scan "an expired exception still fails, though it names only a tooling finding" fail "$r" "expired on 2020-01-01"

stubs
r=$(repo deployed)
mkdir -p "$r/test-idp"
cat > "$r/test-idp/idp.yaml" <<'EOF'
apiVersion: v1
kind: Namespace
metadata: { name: test-idp }
---
apiVersion: apps/v1
kind: StatefulSet
metadata: { name: idp }
spec:
  template:
    spec:
      nodeSelector: { kubernetes.io/arch: s390x }
      containers:
        - name: idp
          image: registry.example.invalid/idp:1@sha256:0000
EOF
git -C "$r" add -A && git -C "$r" commit -qm idp
trivy_critical > "$stub/trivy.json"
# The test IdP is test tooling, not what tacplus-dev releases (#116): its images'
# findings are reported, never failing.
scan "a CRITICAL with a fix in the test IdP's image is tooling: reported, never failing" pass "$r" "tooling CRITICAL trivy CVE-2026-0002: libssl3@3.0.0 (registry.example.invalid/idp:1@sha256:0000"
report "the test IdP's image's finding is tooling, not blocking, as the CI image's" '
  ([.findings[] | select(.where | contains("(registry.example.invalid/idp:1")) | [.scope, .blocking]] == [["tooling", false]])
  and ([.findings[] | select(.where | contains("(registry.example.invalid/ci:1:")) | [.scope, .blocking]] == [["tooling", false]])'
jq -e '.images == ["registry.example.invalid/ci:1", "registry.example.invalid/idp:1@sha256:0000"]' "$work/out/report.json" >/dev/null &&
  echo "ok   the report names the test IdP's image beside the CI image" ||
  fail "the test IdP's image's report: $(jq -c .images "$work/out/report.json")"
grep -q -- "--platform linux/s390x .*registry.example.invalid/idp:1@sha256:0000" "$stub/trivy.args" &&
  echo "ok   the test IdP's image is scanned for its nodes' platform, not the runner's" ||
  fail "the test IdP's image's platform: $(cat "$stub/trivy.args")"
exceptions "$r" CVE-2026-0002 2999-01-01
scan "an exception accepts it in the test IdP's image too" pass "$r" "accepted CVE-2026-0002: trivy CVE-2026-0002 libssl3@3.0.0 (registry.example.invalid/idp:1"
grep -q -- "--timeout 20m" "$stub/trivy.args" &&
  echo "ok   Trivy has 20 minutes for an image" ||
  fail "Trivy's timeout: $(cat "$stub/trivy.args")"

# A Trivy scan that errors out (#79): on the CI image or the test IdP's, tooling,
# it is reported and the verdict passes, naming it; on a shipped image it fails
# (the operator's init image, below).
stubs
echo registry.example.invalid/ci:1 > "$stub/trivy.fail-on"
scan "a Trivy error on the CI image passes, naming it" pass "$r" "reporting: trivy: the CI image registry.example.invalid/ci:1 could not be scanned: exited 1: .*context deadline exceeded"
jq -e '.problems == [] and (.reported | length == 1) and (.verdict | test("^pass, reporting: trivy: the CI image .*context deadline exceeded"))' \
  "$work/out/report.json" >/dev/null &&
  echo "ok   the report lists the CI image's scan error as reported, not a problem" ||
  fail "the CI image's scan error in the report: $(jq -c '{verdict, problems, reported}' "$work/out/report.json")"
echo registry.example.invalid/idp:1@sha256:0000 > "$stub/trivy.fail-on"
scan "a Trivy error on the test IdP's image passes, naming it" pass "$r" "reporting: trivy: the test IdP's image registry.example.invalid/idp:1@sha256:0000 could not be scanned: exited 1: .*context deadline exceeded"

# Cloud Build's builder images (#117): every substitution of images/*.cloudbuild.yaml
# pinned by digest (_BUILDKIT, _BINFMT), tooling, scanned for Cloud Build's amd64 workers.
stubs
r=$(repo cloudbuild)
mkdir -p "$r/images"
cat > "$r/images/service.cloudbuild.yaml" <<'EOF'
substitutions:
  _REGISTRY: registry.example.invalid/seatrials
  _TACPLUS_IMAGE: registry.example.invalid/seatrials/ci/tacplus-build:seatrials
  _BINFMT: registry.example.invalid/binfmt:qemu-1@sha256:0003
  _BUILDKIT: registry.example.invalid/buildkit:v1@sha256:0004
steps:
  - name: gcr.io/cloud-builders/docker
EOF
git -C "$r" add -A && git -C "$r" commit -qm cloudbuild
trivy_critical > "$stub/trivy.json"
scan "a CRITICAL with a fix in a Cloud Build builder image is tooling: reported, never failing" pass "$r" "tooling CRITICAL trivy CVE-2026-0002: libssl3@3.0.0 (registry.example.invalid/buildkit:v1@sha256:0004"
report "the builder images' findings are tooling, not blocking" '
  [.findings[] | select(.where | test("\\(registry.example.invalid/(binfmt|buildkit):")) | [.scope, .blocking]] == [["tooling", false], ["tooling", false]]'
jq -e '.images == ["registry.example.invalid/ci:1", "registry.example.invalid/binfmt:qemu-1@sha256:0003", "registry.example.invalid/buildkit:v1@sha256:0004"]' \
  "$work/out/report.json" >/dev/null &&
  grep -q -- "--platform linux/amd64 .*registry.example.invalid/binfmt:qemu-1@sha256:0003" "$stub/trivy.args" &&
  grep -q -- "--platform linux/amd64 .*registry.example.invalid/buildkit:v1@sha256:0004" "$stub/trivy.args" &&
  echo "ok   _BINFMT and _BUILDKIT are scanned, for Cloud Build's amd64 workers; the unpinned substitutions are not" ||
  fail "the builder images: $(jq -c .images "$work/out/report.json") $(cat "$stub/trivy.args")"
stubs
echo registry.example.invalid/buildkit:v1@sha256:0004 > "$stub/trivy.fail-on"
scan "a Trivy error on a Cloud Build builder image passes, naming it" pass "$r" "reporting: trivy: Cloud Build's builder image registry.example.invalid/buildkit:v1@sha256:0004 could not be scanned"

stubs
r=$(repo operator-init)
mkdir -p "$r/images"
printf 'operator_init_image: registry.example.invalid/busybox:1@sha256:0001\nplatforms: [arm64]\n' > "$r/images/pins.yaml"
git -C "$r" add -A && git -C "$r" commit -qm pins
scan "the operator's init image is scanned" pass "$r"
jq -e '.images == ["registry.example.invalid/ci:1", "registry.example.invalid/busybox:1@sha256:0001"]' "$work/out/report.json" >/dev/null &&
  grep -q -- "--platform linux/arm64 .*registry.example.invalid/busybox:1@sha256:0001" "$stub/trivy.args" &&
  echo "ok   the operator chart's init image (#76) is scanned, for the fleet's platforms" ||
  fail "the operator's init image: $(jq -c .images "$work/out/report.json") $(cat "$stub/trivy.args")"
trivy_critical > "$stub/trivy.json"
scan "a CRITICAL with a fix in the operator's init image fails" fail "$r" "FAIL CRITICAL trivy CVE-2026-0002: libssl3@3.0.0 (registry.example.invalid/busybox:1@sha256:0001"
report "the operator's init image's finding is shipped and blocking, the CI image's copy tooling" '
  ([.findings[] | select(.where | contains("(registry.example.invalid/busybox:1")) | [.scope, .blocking]] == [["shipped", true]])
  and ([.findings[] | select(.where | contains("(registry.example.invalid/ci:1:")) | [.scope, .blocking]] == [["tooling", false]])'
stubs
echo registry.example.invalid/busybox:1@sha256:0001 > "$stub/trivy.fail-on"
scan "a Trivy error on the operator's init image fails" fail "$r" "trivy: the deployed image registry.example.invalid/busybox:1@sha256:0001 could not be scanned: exited 1: .*context deadline exceeded"

stubs
r=$(repo both)
mkdir -p "$r/images" "$r/test-idp"
plat=$(case $(uname -m) in aarch64|arm64) echo arm64 ;; *) echo amd64 ;; esac)
printf 'operator_init_image: registry.example.invalid/ci:1\nplatforms: [%s]\n' "$plat" > "$r/images/pins.yaml"
printf 'kind: Pod\nspec:\n  containers:\n    - name: x\n      image: registry.example.invalid/ci:1\n' > "$r/test-idp/x.yaml"
git -C "$r" add -A && git -C "$r" commit -qm both
trivy_critical > "$stub/trivy.json"
scan "an image both the CI image (and the test IdP's) and deployed is shipped: it fails" fail "$r" "FAIL CRITICAL trivy CVE-2026-0002"
report "it is scanned once, its finding shipped" '.images == ["registry.example.invalid/ci:1"] and ([.findings[] | .scope] == ["shipped"])'
echo registry.example.invalid/ci:1 > "$stub/trivy.fail-on"
scan "a Trivy error on an image both the CI image and deployed fails" fail "$r" "trivy: the deployed image registry.example.invalid/ci:1 could not be scanned"

stubs
r=$(repo binary)
govulncheck_found > "$stub/govulncheck.json"
scan "a vulnerability govulncheck finds in a pinned binary, with a fix, is tooling: it passes" pass "$r" "tooling HIGH govulncheck GO-2026-0003: bin/tool"
report "the binary's finding is tooling, not blocking" '.findings | length == 1 and all(.scope == "tooling" and (.blocking | not))'

stubs
r=$(repo broken)
echo 2 > "$stub/osv-scanner.rc"
scan "a tool that cannot run fails" fail "$r" "osv-scanner exited 2"

stubs
[ "$failed" = 0 ] && echo "security tests passed" || { echo "security tests failed"; exit 1; }
