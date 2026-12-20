#!/usr/bin/env bash
# Copyright (c) 2026 Jody Scott
# SPDX-License-Identifier: Apache-2.0
#
# Tests ci/heads.sh, the heads run (#112), against local tacplus and operator
# repositories, a stub ci/releases.sh (the main release records), a stub
# tacplus (fleet build) and a stub package registry (curl):
#   resolve  tacplus's head (its main release, or its main head when it has no
#            record), stamped from its newest tag, the operator's main head and
#            each service's main release or main head into the overlay:
#            images/pins.yaml and releases.yaml (a main head's entry with no
#            image), put in the checkout; heads it cannot read fail it, saying
#            why, in resolve.log
#   lock     tacplus fleet build with that releases.yaml; fleet.lock and
#            build/proto into the overlay; a failure in lock.log
#   apply    the overlay into a checkout (every later job of the heads run)
#   report   the day's line (passed, failed, waiting, where the heads came
#            from, the owners with open failures) and report.json (each head's
#            `from`: main release, main head): each failure an issue to file on its
#            owner, with the case, the heads and the log; each pass one to
#            close; a run that did not reach the suite is filed too (the
#            resolve, the lock, a service's build, the deploy)
#   publish  the report into this project's generic package seatrials-heads,
#            the job token in a header file
# Needs bash, git and jq.
#
#   ci/heads_test.sh
set -uo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

failures=0
fail() { echo "FAIL $1"; failures=$((failures + 1)); }
ok() { echo "ok   $1"; }
check() { if [ "$2" = "$3" ]; then ok "$1"; else fail "$1: got [$2], want [$3]"; fi; }
has() { if grep -qF -- "$3" <<<"$2"; then ok "$1"; else fail "$1: [$3] not in: $2"; fi; }

export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t

# tacplus: v2.7.0, v2.8.0, then main moves on; the operator: main.
repos=$work/repos
git init -q -b main "$repos/tacplus.git"
for t in v2.7.0 v2.8.0 ""; do
  git -C "$repos/tacplus.git" commit -q --allow-empty -m "tacplus ${t:-main}"
  [ -z "$t" ] || git -C "$repos/tacplus.git" tag "$t"
done
tacplus_head=$(git -C "$repos/tacplus.git" rev-parse HEAD)
git init -q -b main "$repos/operator.git"
git -C "$repos/operator.git" commit -q --allow-empty -m operator
operator_head=$(git -C "$repos/operator.git" rev-parse HEAD)
for r in tacplus operator; do
  git -C "$repos/$r.git" config uploadpack.allowFilter true
  git -C "$repos/$r.git" config uploadpack.allowAnySHA1InWant true
done
export TACPLUS_REPO=file://$repos/tacplus.git OPERATOR_REPO=file://$repos/operator.git

kernel_commit=$(printf 'k%.0s' {1..40} | tr k 1)
kernel_image="us-central1-docker.pkg.dev/tacplus-ci/releases/kernel:main-${kernel_commit:0:12}@sha256:$(printf '%064d' 7)"
opa_commit=$(printf '%040d' 2)
gateway_commit=$(printf '%040d' 3)
# opa's and the gateway's main heads, read from GitHub: they have no record.
opa_head=$(printf 'b%.0s' {1..40})
gateway_head=$(printf 'c%.0s' {1..40})

# The tree heads.sh runs in: this repository's pins and a lock of three services and the operator.
tree() { # DIR
  mkdir -p "$1/ci" "$1/images" "$1/build/proto" "$1/bin"
  cp "$here/ci/heads.sh" "$1/ci/"
  cp "$here/images/pins.yaml" "$1/images/"
  echo stale > "$1/build/proto/stale.proto"
  cat > "$1/fleet.lock" <<EOF
# Written by tacplus fleet build.
tacplus: "2.6"
images: source
services:
    - name: kernel
      id: 8
      version: 0.2.2
      repo: https://github.com/tacplus-dev/kernel.git
      commit: $(printf '%040d' 9)
    - name: opa
      id: 9
      version: 0.3.1
      repo: https://github.com/tacplus-dev/opa.git
      commit: $opa_commit
    - name: gateway
      id: 10
      version: 0.3.1
      repo: https://github.com/tacplus-dev/gateway.git
      commit: $gateway_commit
    - name: operator
      id: 47
      version: 0.3.0
      repo: https://github.com/tacplus-dev/operator.git
      commit: $(printf '%040d' 8)
EOF
  # ci/releases.sh heads: tacplus's main release (STUB_TACPLUS_HEAD, its main head: no record), kernel's,
  # opa's and the gateway's main heads (no record, image -); STUB_RECORDS_FAIL, a head it cannot read.
  cat > "$1/ci/releases.sh" <<EOF
#!/usr/bin/env bash
[ "\$1" = heads ] || { echo "unexpected releases.sh \$*" >&2; exit 3; }
[ -z "\${STUB_RECORDS_FAIL:-}" ] || { echo "kernel: cannot read its main head from https://github.com/tacplus-dev/kernel.git" >&2; exit 1; }
printf 'tacplus %s%s\nkernel %s %s\nopa %s -\ngateway %s -\n' "$tacplus_head" "\${STUB_TACPLUS_HEAD:+ -}" "$kernel_commit" "$kernel_image" "$opa_head" "$gateway_head"
EOF
  # bin/tacplus: fleet build, which writes fleet.lock (kernel at its main release) and build/proto;
  # STUB_LOCK_FAIL, a lock that fails.
  cat > "$1/bin/tacplus" <<EOF
#!/usr/bin/env bash
echo "tacplus \$*" >> "\$STUB_LOG"
[ "\$*" = "fleet build" ] || { echo "unexpected tacplus \$*" >&2; exit 3; }
[ -z "\${STUB_LOCK_FAIL:-}" ] || { echo 'Error: depends: "coop" needs tacplus 2.9'; exit 1; }
grep -q "name: kernel" releases.yaml || { echo "no releases.yaml with kernel" >&2; exit 4; }
sed -i 's/^      commit: $(printf '%040d' 9)$/      commit: $kernel_commit/; s/^      version: 0.2.2$/      version: main-${kernel_commit:0:12}/' fleet.lock
sed -i 's/^      commit: $opa_commit$/      commit: $opa_head/; s/^      commit: $gateway_commit$/      commit: $gateway_head/; s/^      version: 0.3.1$/      version: main/' fleet.lock
rm -rf build/proto && mkdir -p build/proto && echo heads > build/proto/heads.proto
echo "fleet.lock written"
EOF
  chmod +x "$1/ci/releases.sh" "$1/bin/tacplus"
}
export STUB_LOG=$work/log HEADS_DIR=$work/heads

# --- resolve ---
tree "$work/t1"
out=$(cd "$work/t1" && CI_JOB_TOKEN=job-token ci/heads.sh resolve 2>&1); rc=$?
check "resolve: passes" "$rc" 0
check "resolve: the heads, tacplus's stamped from its newest tag, the operator's main head" "$(cat "$HEADS_DIR/heads" 2>&1)" \
  "$(printf 'tacplus %s v2.8.0-seatrials-heads\noperator %s\nkernel %s %s\nopa %s -\ngateway %s -' "$tacplus_head" "$operator_head" "$kernel_commit" "$kernel_image" "$opa_head" "$gateway_head")"
pins=$HEADS_DIR/overlay/images/pins.yaml
check "resolve: pins.yaml takes tacplus's main release, its stamp and the operator's head" \
  "$(sed -n 's/^\(tacplus_commit\|tacplus_version\|operator_commit\): //p' "$pins" | xargs)" \
  "$tacplus_head v2.8.0-seatrials-heads $operator_head"
check "resolve: the rest of pins.yaml is the checkout's" \
  "$(grep -vE '^(tacplus_commit|tacplus_version|operator_commit):' "$pins")" \
  "$(grep -vE '^(tacplus_commit|tacplus_version|operator_commit):' "$here/images/pins.yaml")"
check "resolve: releases.yaml names each service: a main release by its commit and image, a main head by its commit alone" \
  "$(grep -v '^#' "$HEADS_DIR/overlay/releases.yaml")" \
  "$(printf 'releases:\n  - name: kernel\n    commit: %s\n    image: %s\n  - name: opa\n    commit: %s\n  - name: gateway\n    commit: %s\n  - name: operator\n    commit: %s' \
    "$kernel_commit" "$kernel_image" "$opa_head" "$gateway_head" "$operator_head")"
check "resolve: the overlay is put in the checkout" \
  "$(cmp -s "$pins" "$work/t1/images/pins.yaml" && cmp -s "$HEADS_DIR/overlay/releases.yaml" "$work/t1/releases.yaml" && echo same)" same
has "resolve: says what it read" "$out" "kernel: its main release main-${kernel_commit:0:12}"
has "resolve: says which head is main's, with no record" "$out" "opa: its main head ${opa_head:0:12} (no release record)"
has "resolve: its log" "$(cat "$HEADS_DIR/resolve.log")" "tacplus: its main release ${tacplus_head:0:12}, stamped v2.8.0-seatrials-heads"

rm -rf "$HEADS_DIR"; tree "$work/t1b"
out=$(cd "$work/t1b" && STUB_RECORDS_FAIL=1 ci/heads.sh resolve 2>&1); rc=$?
check "resolve: a head it cannot read fails" "$rc" 1
has "resolve: says which and why, in its log" "$(cat "$HEADS_DIR/resolve.log")" "kernel: cannot read its main head from https://github.com/tacplus-dev/kernel.git"
check "resolve: no heads then" "$([ -e "$HEADS_DIR/heads" ] && echo written || echo none)" none

rm -rf "$HEADS_DIR"; tree "$work/t1c"
out=$(cd "$work/t1c" && STUB_TACPLUS_HEAD=1 ci/heads.sh resolve 2>&1); rc=$?
check "resolve: tacplus with no record: passes" "$rc" 0
has "resolve: tacplus with no record: its main head, stamped" "$out" "tacplus: its main head ${tacplus_head:0:12} (no release record), stamped v2.8.0-seatrials-heads"
check "resolve: tacplus with no record: the heads say so" "$(sed -n 1p "$HEADS_DIR/heads")" "tacplus $tacplus_head v2.8.0-seatrials-heads -"
check "resolve: tacplus with no record: pins.yaml takes it" "$(sed -n 's/^tacplus_commit: //p' "$work/t1c/images/pins.yaml")" "$tacplus_head"

# --- lock ---
rm -rf "$HEADS_DIR"; tree "$work/t2"
(cd "$work/t2" && ci/heads.sh resolve >/dev/null 2>&1)
: > "$STUB_LOG"
out=$(cd "$work/t2" && ci/heads.sh lock 2>&1); rc=$?
check "lock: passes" "$rc" 0
check "lock: tacplus fleet build, once" "$(cat "$STUB_LOG")" "tacplus fleet build"
check "lock: the lock and build/proto into the overlay" \
  "$(grep -c "commit: $kernel_commit" "$HEADS_DIR/overlay/fleet.lock") $(ls "$HEADS_DIR/overlay/build/proto" | xargs)" "1 heads.proto"
has "lock: its log" "$(cat "$HEADS_DIR/lock.log")" "fleet.lock written"
rm -rf "$HEADS_DIR"; tree "$work/t2b"
(cd "$work/t2b" && ci/heads.sh resolve >/dev/null 2>&1)
out=$(cd "$work/t2b" && STUB_LOCK_FAIL=1 ci/heads.sh lock 2>&1); rc=$?
check "lock: a failed fleet build fails" "$rc" 1
has "lock: says why, in its log" "$(cat "$HEADS_DIR/lock.log")" 'needs tacplus 2.9'
check "lock: no lock in the overlay then" "$([ -e "$HEADS_DIR/overlay/fleet.lock" ] && echo written || echo none)" none

# --- apply ---
rm -rf "$HEADS_DIR"; tree "$work/t3"
(cd "$work/t3" && ci/heads.sh resolve >/dev/null 2>&1 && ci/heads.sh lock >/dev/null 2>&1)
tree "$work/t4"
out=$(cd "$work/t4" && ci/heads.sh apply 2>&1); rc=$?
check "apply: passes" "$rc" 0
check "apply: the overlay is the checkout's, build/proto replaced" \
  "$(cmp -s "$work/t3/fleet.lock" "$work/t4/fleet.lock" && cmp -s "$work/t3/images/pins.yaml" "$work/t4/images/pins.yaml" &&
     cmp -s "$work/t3/releases.yaml" "$work/t4/releases.yaml" && echo same) $(ls "$work/t4/build/proto" | xargs)" "same heads.proto"
has "apply: says so" "$out" "the heads (tacplus ${tacplus_head:0:12}"
out=$(cd "$work/t4" && HEADS_DIR=$work/none ci/heads.sh apply 2>&1); rc=$?
check "apply: no overlay fails" "$rc" 1
has "apply: says so" "$out" "no heads to deploy"

# --- report ---
# heads_dir STAGE: a heads directory as the heads run leaves it once STAGE is reached:
# resolve (none), lock (heads, no lock), images (a lock), deploy (images built), suite (its results).
heads_dir() {
  rm -rf "$HEADS_DIR" "$work/e2e.json"; tree "$work/r"
  case $1 in resolve) echo "kernel: release-kernel/main/record cannot be read" > "$work/r.log"; mkdir -p "$HEADS_DIR"; cp "$work/r.log" "$HEADS_DIR/resolve.log"; return ;; esac
  (cd "$work/r" && ci/heads.sh resolve >/dev/null 2>&1)
  case $1 in lock) echo 'Error: depends: "coop" needs tacplus 2.9' > "$HEADS_DIR/lock.log"; return ;; esac
  (cd "$work/r" && ci/heads.sh lock >/dev/null 2>&1)
  echo "us-central1-docker.pkg.dev/tacplus-dev/seatrials/ci/tacplus-build@sha256:$(printf '%064d' 5)" > "$HEADS_DIR/build-image"
}
report() { (cd "$work/r" && CI_PIPELINE_URL=https://gitlab.example/p/42 FLEET_COMMIT=$(printf 'f%.0s' {1..40}) \
  REPORT_DATE=2026-12-02 E2E_RESULTS=$work/e2e.json ci/heads.sh report 2>&1); }
r() { jq -r "$1" "$HEADS_DIR/report.json" 2>&1; }

heads_dir suite
cat > "$work/e2e.json" <<'EOF'
[{"name":"platform/kernel-jwks","what":"its JWKS has keys","owner":"tacplus-dev/kernel","status":"passed","output":"3 keys","reason":""},
 {"name":"tenants/routing-by-route-field","what":"each tenant's ping is served by its instance","owner":"tacplus-dev/gateway","status":"failed","output":"rpc error: code = Unavailable desc = backend unavailable: transport error","reason":""},
 {"name":"rpcs/through-gateway","what":"each service answers through the gateway","owner":"tacplus-dev/gateway","status":"failed","output":"backend unavailable","reason":""},
 {"name":"platform/pods-ready","what":"every pod is Ready","owner":"tacplus-dev/operator","status":"failed","output":"kernel-0: CrashLoopBackOff","reason":""},
 {"name":"records/get","what":"a record reads back","owner":"tacplus-dev/stratum","status":"waiting","output":"","reason":"waits on tacplus-dev/tenantecho#19"}]
EOF
out=$(report); rc=$?
check "report: passes when the suite fails (integration red holds nothing)" "$rc" 0
line="seatrials heads 2026-12-02: 1 passed, 3 failed, 1 waiting; heads: 3 main heads, 2 main releases; open failures: tacplus-dev/gateway (2), tacplus-dev/operator (1)"
check "report: the day's line" "$(cat "$HEADS_DIR/line")" "$line"
check "report: the line is its output's last" "$(tail -n1 <<<"$out")" "$line"
check "report: one issue to file per failure, on its owner" \
  "$(r '.file[] | "\(.repo) \(.title)"')" \
  "$(printf '%s\n' "tacplus-dev/gateway seatrials heads: tenants/routing-by-route-field fails" \
    "tacplus-dev/gateway seatrials heads: rpcs/through-gateway fails" "tacplus-dev/operator seatrials heads: platform/pods-ready fails")"
check "report: labelled a bug" "$(r '[.file[].labels] | unique | tostring')" '[["bug"]]'
body=$(r '.file[0].body')
has "report: the body names the case and what it proves" "$body" '`tenants/routing-by-route-field` fails'
has "report: the body has its log" "$body" "desc = backend unavailable: transport error"
has "report: the body has the pipeline" "$body" "https://gitlab.example/p/42"
has "report: the body has tacplus's head, with the build image" "$body" "| tacplus | \`${tacplus_head:0:12}\` v2.8.0-seatrials-heads, \`us-central1-docker.pkg.dev/tacplus-dev/seatrials/ci/tacplus-build@sha256:"
has "report: the body has the operator's head" "$body" "| operator | \`${operator_head:0:12}\` | its main head |"
has "report: the body has each service's main release" "$body" "| kernel | \`${kernel_commit:0:12}\` main-${kernel_commit:0:12} | its main release (release-kernel/main/record) |"
has "report: the body says which head is main's, with no record" "$body" "| opa | \`${opa_head:0:12}\` main | its main head (no release record) |"
has "report: the body says where tacplus came from" "$body" "| its main release (release-tacplus/main/record) |"
has "report: the body says a pass closes it" "$body" "closes this issue on the first run where it passes"
check "report: a passed case closes its issue on its owner, and so do the stages the run got past" \
  "$(r '.close[] | "\(.repo) \(.title)"' | sort)" \
  "$(printf '%s\n' "tacplus-dev/fleet-seatrials seatrials heads: heads/deploy fails" "tacplus-dev/fleet-seatrials seatrials heads: heads/lock fails" \
    "tacplus-dev/fleet-seatrials seatrials heads: heads/resolve fails" "tacplus-dev/gateway seatrials heads: build/gateway fails" \
    "tacplus-dev/kernel seatrials heads: build/kernel fails" "tacplus-dev/kernel seatrials heads: platform/kernel-jwks fails" \
    "tacplus-dev/opa seatrials heads: build/opa fails" "tacplus-dev/operator seatrials heads: build/operator fails" | sort)"
check "report: a waiting case neither files nor closes" "$(r '[.file[], .close[] | select(.title | test("records/get"))] | length')" 0
check "report: the counts" "$(r '.counts | "\(.passed) \(.failed) \(.waiting)"')" "1 3 1"
check "report: the heads, each with where it came from" "$(r '"\(.heads.tacplus.commit) \(.heads.tacplus.version) \(.heads.tacplus.from) \(.heads.operator.commit) \(.heads.operator.from) \(.heads.services | map(.name + ":" + .from + ":" + .image) | join(","))"')" \
  "$tacplus_head v2.8.0-seatrials-heads main release $operator_head main head kernel:main release:$kernel_image,opa:main head:,gateway:main head:"
check "report: the owners with open failures" "$(r '[.owners[] | "\(.owner) \(.failed | join(","))"] | join(";")')" \
  "tacplus-dev/gateway tenants/routing-by-route-field,rpcs/through-gateway;tacplus-dev/operator platform/pods-ready"
check "report: the date, the pipeline and the fleet's commit" "$(r '"\(.date) \(.pipeline) \(.fleet_commit[:4])"')" "2026-12-02 https://gitlab.example/p/42 ffff"

# A long log keeps its end, within what an issue holds.
heads_dir suite
jq -n '[{name: "platform/pods-ready", what: "every pod is Ready", owner: "tacplus-dev/operator", status: "failed",
  output: ([range(0; 3000)] | map("pod line \(.)") | join("\n")), reason: ""}]' > "$work/e2e.json"
report >/dev/null
body=$(r '.file[0].body')
has "report: a long log keeps its last lines" "$body" "pod line 2999"
[ "${#body}" -lt 60000 ] && ok "report: a body fits an issue (${#body} characters)" || fail "report: a body of ${#body} characters"

heads_dir suite
echo '[{"name":"platform/kernel-jwks","what":"its JWKS has keys","owner":"tacplus-dev/kernel","status":"passed","output":"","reason":""}]' > "$work/e2e.json"
report >/dev/null
check "report: nothing fails, no open failures" "$(cat "$HEADS_DIR/line")" "seatrials heads 2026-12-02: 1 passed, 0 failed, 0 waiting; heads: 3 main heads, 2 main releases; open failures: none"

# A run that did not reach the suite.
heads_dir deploy
out=$(report); rc=$?
check "report: no suite results: passes" "$rc" 0
check "report: no suite results: the deploy is filed on the fleet" "$(r '.file[] | "\(.repo) \(.title)"')" \
  "tacplus-dev/fleet-seatrials seatrials heads: heads/deploy fails"
check "report: no suite results: the line says the suite did not run" "$(cat "$HEADS_DIR/line")" \
  "seatrials heads 2026-12-02: 0 passed, 1 failed, 0 waiting (the suite did not run: heads/deploy); heads: 3 main heads, 2 main releases; open failures: tacplus-dev/fleet-seatrials (1)"
check "report: no suite results: the stages before it close, no build is judged" "$(r '[.close[].title] | sort | join(",")')" \
  "seatrials heads: heads/lock fails,seatrials heads: heads/resolve fails"

heads_dir deploy
mkdir -p "$HEADS_DIR/images"; printf 'step 3: go build\nundefined: grpc.NewClient\n' > "$HEADS_DIR/images/gateway.log"
report >/dev/null
check "report: a service that did not build is filed on it, with its build's log" "$(r '.file[] | "\(.repo) \(.title)"')" \
  "tacplus-dev/gateway seatrials heads: build/gateway fails"
has "report: the build's log" "$(r '.file[0].body')" "undefined: grpc.NewClient"
check "report: the services that built close" "$(r '[.close[].title | select(test("build/"))] | sort | join(",")')" \
  "seatrials heads: build/kernel fails,seatrials heads: build/opa fails,seatrials heads: build/operator fails"
heads_dir deploy
mkdir -p "$HEADS_DIR/images"; echo "operator: cannot generate" > "$HEADS_DIR/images/operator.log"
report >/dev/null
check "report: the operator's build is the operator's" "$(r '.file[] | "\(.repo) \(.title)"')" \
  "tacplus-dev/operator seatrials heads: build/operator fails"

heads_dir lock
report >/dev/null
check "report: a lock that failed is filed on the fleet, with its log" \
  "$(r '.file[] | "\(.repo) \(.title)"') $(r '.file[0].body' | grep -c 'needs tacplus 2.9')" \
  "tacplus-dev/fleet-seatrials seatrials heads: heads/lock fails 1"
has "report: its heads are the resolved ones" "$(r '.file[0].body')" "| kernel | \`${kernel_commit:0:12}\` | its main release (release-kernel/main/record) |"
check "report: the line" "$(cat "$HEADS_DIR/line")" \
  "seatrials heads 2026-12-02: 0 passed, 1 failed, 0 waiting (the suite did not run: heads/lock); heads: 3 main heads, 2 main releases; open failures: tacplus-dev/fleet-seatrials (1)"
has "report: before the lock, a main head is its resolved commit" "$(r '.file[0].body')" "| opa | \`${opa_head:0:12}\` | its main head (no release record) |"

heads_dir resolve
out=$(report); rc=$?
check "report: no heads: passes" "$rc" 0
check "report: no heads: the resolve is filed on the fleet, with its log" \
  "$(r '.file[] | "\(.repo) \(.title)"') $(r '.file[0].body' | grep -c 'cannot be read')" \
  "tacplus-dev/fleet-seatrials seatrials heads: heads/resolve fails 1"
check "report: no heads: nothing closes" "$(r '.close | length')" 0
check "report: no heads: the line says nothing of them" "$(cat "$HEADS_DIR/line")" \
  "seatrials heads 2026-12-02: 0 passed, 1 failed, 0 waiting (the suite did not run: heads/resolve); open failures: tacplus-dev/fleet-seatrials (1)"

# Every head from GitHub: tacplus too (no record at all).
rm -rf "$HEADS_DIR" "$work/r"; tree "$work/r"
(cd "$work/r" && STUB_TACPLUS_HEAD=1 ci/heads.sh resolve >/dev/null 2>&1 && ci/heads.sh lock >/dev/null 2>&1)
echo '[{"name":"platform/pods-ready","what":"every pod is Ready","owner":"tacplus-dev/operator","status":"failed","output":"x","reason":""}]' > "$work/e2e.json"
report >/dev/null
check "report: tacplus from its main head: from" "$(r .heads.tacplus.from)" "main head"
has "report: tacplus from its main head: the body says so" "$(r '.file[0].body')" \
  "| tacplus | \`${tacplus_head:0:12}\` v2.8.0-seatrials-heads | its main head (no release record) |"
check "report: tacplus from its main head: the line" "$(cat "$HEADS_DIR/line")" \
  "seatrials heads 2026-12-02: 0 passed, 1 failed, 0 waiting; heads: 4 main heads, 1 main release; open failures: tacplus-dev/operator (1)"

# --- publish ---
cat > "$work/r/bin/curl" <<'EOF'
#!/usr/bin/env bash
hdr= file= url=
while [ $# -gt 0 ]; do
  case "$1" in -H|--header) hdr=$2; shift ;; --upload-file) file=$2; shift ;; -o|-w) shift ;; -*) ;; *) url=$1 ;; esac
  shift
done
case "$hdr" in @*) echo "header $(cat "${hdr#@}")" >> "$STUB_LOG" ;; ?*) echo "header-inline $hdr" >> "$STUB_LOG" ;; esac
echo "put $url $(basename "$file")" >> "$STUB_LOG"
printf '%s' "${STUB_CODE:-201}"
EOF
chmod +x "$work/r/bin/curl"
heads_dir suite
echo '[]' > "$work/e2e.json"; report >/dev/null
: > "$STUB_LOG"
out=$(cd "$work/r" && PATH=$work/r/bin:$PATH CI_JOB_TOKEN=job-token CI_API_V4_URL=https://gitlab.example/api/v4 CI_PROJECT_ID=77 \
  ci/heads.sh publish 2>&1); rc=$?
check "publish: passes" "$rc" 0
check "publish: the report and the line, under the day and latest" "$(grep '^put' "$STUB_LOG")" \
  "$(printf '%s\n' "put https://gitlab.example/api/v4/projects/77/packages/generic/seatrials-heads/2026-12-02/report.json report.json" \
    "put https://gitlab.example/api/v4/projects/77/packages/generic/seatrials-heads/2026-12-02/line line" \
    "put https://gitlab.example/api/v4/projects/77/packages/generic/seatrials-heads/latest/report.json report.json" \
    "put https://gitlab.example/api/v4/projects/77/packages/generic/seatrials-heads/latest/line line")"
has "publish: the job token from a header file" "$(cat "$STUB_LOG")" "header JOB-TOKEN: job-token"
grep -q header-inline "$STUB_LOG" && fail "publish: a token on curl's command line" || ok "publish: no token on curl's command line"
out=$(cd "$work/r" && PATH=$work/r/bin:$PATH STUB_CODE=403 CI_JOB_TOKEN=job-token CI_API_V4_URL=https://gitlab.example/api/v4 CI_PROJECT_ID=77 \
  ci/heads.sh publish 2>&1); rc=$?
check "publish: a refused upload fails" "$rc" 1
has "publish: says so" "$out" "HTTP 403"

# ci/tools.sh locks the heads with the tacplus it built, before the operator and the client are built against them.
tools=$here/ci/tools.sh
at() { grep -n -m1 -- "$1" "$tools" | cut -d: -f1; }
yq_install=$(at '^go_install github.com/mikefarah/yq/v4')
resolve=$(at '"$here/ci/heads.sh" resolve')
github=$(at '^ci_github$')
[ -n "$yq_install" ] && [ -n "$resolve" ] && [ -n "$github" ] &&
  [ "$yq_install" -lt "$resolve" ] && [ "$resolve" -lt "$github" ] &&
  ok "tools installs yq before resolving heads with the job token" ||
  fail "tools must install yq, resolve heads, then drop the job token"
built=$(at '-o "$here/bin/tacplus"') locked=$(at '"$here/ci/heads.sh" lock') operator=$(at 'deploy/build-operator.sh"$')
[ -n "$built" ] && [ -n "$locked" ] && [ -n "$operator" ] && [ "$built" -lt "$locked" ] && [ "$locked" -lt "$operator" ] &&
  ok "ci/tools.sh locks the heads after it builds tacplus, before the operator" ||
  fail "ci/tools.sh: tacplus built at line [$built], the heads locked at [$locked], the operator built at [$operator]"
has "ci/tools.sh locks them in the heads run alone" "$(sed -n "${locked:-1}p" "$tools")" '[ "${FLEET_HEADS:-}" != 1 ] ||'

out=$(cd "$work/r" && ci/heads.sh 2>&1); rc=$?
check "no command is a usage error" "$rc" 2

[ "$failures" = 0 ] && echo "all heads tests passed" || { echo "$failures heads test(s) failed"; exit 1; }
