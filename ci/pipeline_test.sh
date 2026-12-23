#!/usr/bin/env bash
# Copyright (c) 2026 Jody Scott
# SPDX-License-Identifier: Apache-2.0
#
# Tests the rendered deploy pipeline (#34): ci/deploy.gitlab-ci.yml with its
# anchors expanded and each job's `default` and `extends` merged in, as GitLab
# renders it. That pipeline runs only on main (ci/gitlab-project.gitlab-ci.yml's
# workflow). seatrials is not production, so `apply` starts by itself once
# `diff` succeeds: it is not manual, and a failure fails the pipeline. It takes
# the render digest `diff` recorded (a dotenv artifact, RENDER_DIGEST), so the
# render `diff` showed is the one applied. The jobs that stay manual are the
# ones that are not approval of the fleet: `test-idp`,
# `entra-federation` (cloud#169, with ID tokens for Graph sign-in and the GitHub reader),
# `init-secrets` (#17: a deployment's generated key material, in its own
# environment, written to Secret Manager as seatrials-init-secrets through WIF,
# #44; and its root credential, #77) and `client-steps` (#77: the tenants, after
# apply, as that root credential, read as seatrials-deploy) and `install-source`
# (#157: the fresh installer's source, handed over and never applied here) and
# `repair-kernel` (tacplus-dev/operator#98: a kernel image that cannot start). No GitLab variable holds the CA or the crypto file: every job that
# renders reads them from Secret Manager (ci_crypto, after ci_gcp), and no
# script reads FLEET_CRYPTO_YAML, FLEET_CA_PEM or FLEET_INIT_TOKEN.
# The pipeline owns the certificate (#35): `cert` (ci/cert.sh) runs before
# `generate` and `diff`, and hands the secret version to every job that
# renders, which installs that version (ci_cert); `apply-letsencrypt` and its
# guard are gone. The daily schedule runs the whole pipeline: the workflow
# admits a schedule and nothing skips `cert` or the apply on one. Needs bash,
# jq and yq.
#
#   ci/pipeline_test.sh
set -uo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
failed=0
fail() { echo "FAIL $*"; failed=1; }
ok() { echo "ok   $*"; }

# The child pipeline's jobs, rendered: every key with a script, each with
# `default`, then what it extends, then itself merged, and its effective
# `when` and `allow_failure` (GitLab's defaults: on_success; manual jobs
# allow failure). A job's keyword replaces the whole default, including id_tokens.
jobs=$(yq -o=json 'explode(.)' "$here/ci/deploy.gitlab-ci.yml" | jq '
  . as $root | ($root.default // {}) as $d
  | with_entries(select((.value | type) == "object" and (.value | has("script"))))
  | map_values(. as $j
      | $d + (([$j.extends // empty] | flatten | map($root[.]) | add // {}) * $j)
      | .when = (.when // "on_success")
      | if has("allow_failure") then . else .allow_failure = (.when == "manual") end)')
job() { jq -c --arg j "$1" ".[\$j] | $2" <<<"$jobs"; }

# check NAME JQ-FILTER-ON-JOBS: ok when the filter is true.
check() {
  if [ "$(jq "$2" <<<"$jobs")" = true ]; then ok "$1"; else fail "$1"; fi
}

[ "$(yq '.workflow.rules | length' "$here/ci/gitlab-project.gitlab-ci.yml")" = 1 ] &&
  [[ "$(yq '.workflow.rules[0].if' "$here/ci/gitlab-project.gitlab-ci.yml")" == '$CI_COMMIT_BRANCH == "main" && '* ]] &&
  ok "the pipeline runs on main only" || fail "the pipeline runs on more than main"

check "apply is not manual on main" '.apply.when == "on_success"'
check "apply has no rule that makes it manual" '[.apply.rules[]?.when] | all(. != "manual")'
check "a failed apply fails the pipeline" '.apply.allow_failure == false'
check "apply starts once diff succeeds" '[.apply.needs[] | if type == "object" then .job else . end] | index("diff") != null'
check "apply deploys to the environment seatrials" '.apply.environment.name == "seatrials"'
check "apply waits for any other job on seatrials" '.apply.resource_group == "seatrials"'
check "diff hands its render digest to apply" '.diff.artifacts.reports.dotenv != null'
check "apply applies the render diff showed (RENDER_DIGEST)" \
  '[.apply.needs[] | select(type == "object" and .job == "diff") | .artifacts] | all(. != false)'
check "test follows apply" '.test.needs | index("apply") != null'
check "test runs the functional suite, deploy/e2e.sh (#17)" '.test.script | join("\n") | test("deploy/e2e.sh")'
check "test requires the 3.0 release report" '.test.script | join("\n") | test("deploy/release.sh")'
check "test runs deploy/tenant-settings.sh before deploy/e2e.sh" \
  '.test.script | join("\n") | split("\n") |
   (map(test("^ *settings=0; deploy/tenant-settings\\.sh( |$)")) | index(true)) as $write |
   (map(test("(^| )deploy/e2e\\.sh( |$)")) | index(true)) as $suite |
   $write != null and $suite != null and $write < $suite'
check "test reads the admin secrets and reaches tenant-settings even if a read fails" \
  '.test.script | join("\n") | test("ci_crypto admins \\|\\| true\n *settings=0; deploy/tenant-settings\\.sh ")'
# The end of test's script, each step a stub that exits as told: a failed settings write must not stop the
# suite, and must fail the job.
script=$(job test '.script | join("\n")' | jq -r . | sed -n '/deploy\/tenant-settings.sh/,$p' | sed -E 's#deploy/([a-z0-9-]+)\.sh#stub \1#')
# ends STATUS STEPS NAME [FAILING STATUS]...: the script exits STATUS after STEPS when each step FAILING exits its STATUS.
ends() {
  local want=$1 ran=$2 name=$3 out rc=0; shift 3
  out=$(CI_PROJECT_DIR=/none bash -eo pipefail -c '
    declare -A status=(); while [ $# -gt 0 ]; do status[$1]=$2; shift 2; done
    stub() { echo "$1"; return "${status[$1]:-0}"; }
    '"$script" ends "$@" 2>/dev/null) || rc=$?
  [ "$rc" = "$want" ] && [ "$(echo $out)" = "$ran" ] && ok "$name" || fail "$name: exited $rc after [$(echo $out)]"
}
ends 0 "tenant-settings e2e release" "test passes when the settings write, the suite and the release report do"
ends 1 "tenant-settings e2e" "a failed settings write still runs the suite, then fails test" tenant-settings 5
why=$(CI_PROJECT_DIR=/none bash -c 'stub() { [ "$1" != tenant-settings ]; }; '"$script" 2>&1)
grep -Fq 'tenant-settings: failed before the suite' <<<"$why" &&
  ok "a passing suite after a failed settings write: the log ends with why test is red" || fail "test does not say why a failed settings write ends it red"
ends 3 "tenant-settings e2e" "a failed suite fails test" e2e 3
ends 3 "tenant-settings e2e" "a failed settings write and a failed suite fail test" tenant-settings 5 e2e 3
ends 4 "tenant-settings e2e release" "a failed release report fails test" release 4
check "no job but test runs deploy/tenant-settings.sh" \
  '[to_entries[] | select([.value.before_script[]?, .value.script[]?, .value.after_script[]?] |
    join("\n") | contains("deploy/tenant-settings.sh")) | .key] == ["test"]'
check "test publishes the suite's JUnit report, failed or not" \
  '.test.artifacts.when == "always" and (.test.artifacts.reports.junit | tostring | test("e2e"))'
check "test preserves fleet and service pins alongside results even on failure" \
  '.test.artifacts.when == "always" and (.test.artifacts.paths | contains(["e2e.json", "e2e-pins.txt"]))
   and (.test.script | join("\n") | contains("ci_heads && ci/releases.sh pins >")
     and contains("e2e-pins.txt\" || exit"))'
# When test fails, the fleet's pods at the end of its log (#140): after_script, which runs whatever happened, in a
# shell of its own, runs deploy/diagnose.sh only when CI_JOB_STATUS is failed, signed in again as the deploy
# account (no key material: no ci_crypto), and its exit is always 0 (ci/lib_test.sh runs it).
check "test's after_script runs deploy/diagnose.sh, only when the job failed, never changing its verdict (#140)" \
  '.test.after_script | length == 1 and (.[0] | test("^cd src && \\[ \"\\$CI_JOB_STATUS\" = failed \\] && \\(source ci/lib.sh && ci_gcp && ci_kube && deploy/diagnose.sh\\) \\|\\| true$"))'
check "no job but test runs deploy/diagnose.sh, and nothing reads key material in an after_script" \
  '([to_entries[] | select([.value.script[]?, .value.after_script[]?] | join("\n") | test("deploy/diagnose.sh")) | .key] == ["test"]) and
   ([to_entries[] | .value.after_script[]? | select(test("ci_crypto|ci_cert|ci_test_idp_seeds|ci_google_signin"))] | length == 0)'

check "the security job runs ci/security.sh with the pinned tools (#36)" \
  '.security.script | join("\n") | test("ci/security.sh")'
check "a failed security job fails the pipeline" '.security.when == "on_success" and .security.allow_failure == false'
check "the security job keeps its JSON report, failed or not" \
  '.security.artifacts.when == "always" and (.security.artifacts.paths | index("src/security/") != null)'
check "nothing is built or applied before the security job passes" \
  '([.images.needs[], .generate.needs[]] | map(if type == "object" then .job else . end)) as $n
   | ($n | map(select(. == "security")) | length) == 2'

# --- dev rolls to each green main release, never back (#82) ---
check "releases reads and checks the main release records (ci/releases.sh plan), as the deploy account in the cluster" \
  '.releases.script | join("\n") | test("ci_gcp && ci_kube && ci/releases.sh plan")'
check "releases is not manual and a failed releases fails the pipeline" \
  '.releases.when == "on_success" and .releases.allow_failure == false'
check "generate waits for releases, so a record in doubt deploys nothing new" \
  '[.generate.needs[] | if type == "object" then .job else . end] | index("releases") != null'
[ "$(yq -o=json '.stages' "$here/ci/deploy.gitlab-ci.yml" | jq '(index("checks") < index("releases")) and (index("releases") < index("generate"))')" = true ] &&
  ok "the releases stage comes after checks and before generate" || fail "the releases stage is not between checks and generate"
apply_lines=$(job apply '.script | join("\n")' | jq -r . | sed 's/^ *//')
guard_at=$(grep -nx 'ci/releases.sh guard' <<<"$apply_lines" | cut -d: -f1)
record_at=$(grep -nx 'ci/releases.sh record' <<<"$apply_lines" | cut -d: -f1)
apply_at=$(grep -n ' deploy/apply.sh$' <<<"$apply_lines" | cut -d: -f1)
# The staged Kernel source takes the installation's binding from the cluster (ci_uniconfig), so each job that stages it
# has kubectl first. apply requires the installation before that, so one finished in between is never deployed unbound.
[[ "$(head -n1 <<<"$apply_lines")" == *' && ci_cert && ci_kube && deploy/repair-kernel.sh idle && deploy/kernel-installation.sh established "$(deploy/namespaces.sh platform)" && ci_uniconfig apply || exit' ]] &&
  ok "apply requires an empty pins_sha256 and an installed fleet before anything is assembled (operator#98, #157)" ||
  fail "apply does not check deploy/repair-kernel.sh idle and deploy/kernel-installation.sh established between ci_kube and ci_uniconfig"
check "only diff, apply, install-source and repair-kernel stage the Kernel source, once each, with kubectl set up" \
  '[to_entries[] | .key as $j | [.value.script[]?, .value.after_script[]?] | join("\n") | select(contains("ci_uniconfig")) |
    {job: $j, uses: ([scan("ci_uniconfig")] | length), kube: test("ci_kube && ([^\n]* && )?ci_uniconfig (diff|apply) \\|\\| exit")}] | sort_by(.job) ==
   [{job: "apply", uses: 1, kube: true}, {job: "diff", uses: 1, kube: true}, {job: "install-source", uses: 1, kube: true},
    {job: "repair-kernel", uses: 1, kube: true}]'
[ -n "$guard_at" ] && [ -n "$apply_at" ] && [ "$guard_at" -lt "$apply_at" ] &&
  ok "apply refuses a set older than the deployed one before it applies (ci/releases.sh guard)" ||
  fail "apply does not run ci/releases.sh guard before deploy/apply.sh"
[ -n "$record_at" ] && [ -n "$apply_at" ] && [ "$record_at" -gt "$apply_at" ] &&
  ok "apply records the set it applied once applied (ci/releases.sh record)" ||
  fail "apply does not run ci/releases.sh record after deploy/apply.sh"

for j in test-idp entra-federation init-secrets client-steps install-source repair-kernel; do
  check "$j stays manual" ".[\"$j\"].when == \"manual\""
done
check "no other job is manual" \
  '[to_entries[] | select(.value.when == "manual") | .key] | sort == ["client-steps", "entra-federation", "init-secrets", "install-source", "repair-kernel", "test-idp"]'
# The fresh installer's source (#157): the document diff recorded, assembled again from the same pinned inputs.
check "install-source waits for diff and takes its digests, cert's versions and the tools" \
  '."install-source".needs | sort == ["cert", "diff", "tools"]'
check "install-source assembles as apply does, then runs deploy/install-source.sh and nothing else" \
  '."install-source".script | join("\n") | split("\n") | map(select(test("^ *(#|$)") | not)) ==
   ["cd src && source ci/lib.sh && ci_gcp && ci_crypto pinned && ci_cert && ci_kube && ci_uniconfig apply || exit",
    "UNI_OAUTH_PROVIDER_CLIENT_SECRETS_JSON=\"$provider_secrets\" deploy/install-source.sh"]'
check "install-source runs in the environment seatrials, one at a time with apply, holding nothing up" \
  '."install-source" | .environment == {name:"seatrials", action:"start"} and .resource_group == "seatrials" and .allow_failure == true'
check "install-source keeps no artifact" '."install-source" | has("artifacts") | not'
check "no other job runs deploy/install-source.sh" \
  '[to_entries[] | select([.value.script[]?, .value.after_script[]?] | join("\n") | contains("deploy/install-source.sh")) | .key] == ["install-source"]'
# The kernel image repair (operator#98).
check "repair-kernel waits for diff and takes its digests, cert's versions and the tools" \
  '."repair-kernel".needs | sort == ["cert", "diff", "tools"]'
check "repair-kernel assembles as install-source does, then runs deploy/repair-kernel.sh repair and nothing else" \
  '."repair-kernel".script | join("\n") | split("\n") | map(select(test("^ *(#|$)") | not)) ==
   ["cd src && source ci/lib.sh && ci_gcp && ci_crypto pinned && ci_cert && ci_kube && ci_uniconfig apply || exit",
    "UNI_OAUTH_PROVIDER_CLIENT_SECRETS_JSON=\"$provider_secrets\" deploy/repair-kernel.sh repair"]'
check "repair-kernel shares the environment and the resource group of apply, test and client-steps, holding nothing up" \
  '."repair-kernel".environment == {name:"seatrials", action:"start"} and ."repair-kernel".allow_failure == true and
   ([."repair-kernel", .apply, .test, ."client-steps" | .resource_group] | unique == ["seatrials"])'
check "repair-kernel has an hour: its waits after the pins' deadline count against it" '."repair-kernel".timeout == "1h"'
check "repair-kernel keeps no artifact" '."repair-kernel" | has("artifacts") | not'
check "no other job runs the repair" \
  '[to_entries[] | select([.value.script[]?, .value.after_script[]?] | join("\n") | test("repair-kernel\\.sh repair")) | .key] == ["repair-kernel"]'
check "entra-federation requests an ID token for Entra" \
  '."entra-federation".id_tokens.ENTRA_ID_TOKEN.aud == "api://AzureADTokenExchange"'
check "entra-federation keeps the GCP reader token" \
  '."entra-federation".id_tokens.GCP_ID_TOKEN.aud == "https://iam.googleapis.com/$GCP_WIF_PROVIDER"'
check "entra-federation allows failure and runs in the seatrials environment and resource group" \
  '."entra-federation" | .allow_failure == true and .environment == {name:"seatrials", action:"start"} and .resource_group == "seatrials"'
check "entra-federation needs only tools in the apply stage" \
  '."entra-federation" | .stage == "apply" and .needs == ["tools"]'
check "entra-federation runs plan, apply and verify in order" \
  '."entra-federation" | [.script[]?] | join("\n") | contains("deploy/entra-federation.sh plan && deploy/entra-federation.sh apply && deploy/entra-federation.sh verify")'
check "init-secrets is the only job of the environment init-secrets, whose jobs alone become seatrials-init-secrets" \
  '[to_entries[] | select(.value.environment.name == "init-secrets") | .key] == ["init-secrets"]'
check "init-secrets needs only the tools, so it runs before the first generate" '."init-secrets".needs == ["tools"]'
check "init-secrets runs deploy/init-secrets.sh, and no apply" \
  '."init-secrets".script | join("\n") | test("deploy/init-secrets.sh") and (test("apply.sh|ci_kube|ci_crypto") | not)'
check "init-secrets reaches Secret Manager as seatrials-init-secrets, through WIF (#44)" \
  '(."init-secrets".script | join("\n") | test("ci_gcp && deploy/init-secrets.sh")) and
   ."init-secrets".variables.GCP_DEPLOY_SA == "seatrials-init-secrets@tacplus-dev.iam.gserviceaccount.com"'
[ "$(yq '.variables.FLEET_CRYPTO_SECRET + " " + .variables.FLEET_CA_SECRET' "$here/ci/deploy.gitlab-ci.yml")" = \
  "fleet-crypto-seatrials fleet-ca-seatrials" ] &&
  ok "the fleet's key material is the secrets fleet-crypto-seatrials and fleet-ca-seatrials (tacplus-dev/cloud#28)" ||
  fail "the pipeline's FLEET_CRYPTO_SECRET and FLEET_CA_SECRET are not fleet-crypto-seatrials and fleet-ca-seatrials"
[ "$(yq '.variables.FLEET_ROOT_CRED_SECRET' "$here/ci/deploy.gitlab-ci.yml")" = fleet-root-cred-seatrials ] &&
  ok "the root credential is the secret fleet-root-cred-seatrials (tacplus-dev/cloud#105)" ||
  fail "the pipeline's FLEET_ROOT_CRED_SECRET is not fleet-root-cred-seatrials"
[ "$(yq '.variables.FLEET_ADMIN_CRED_SECRET_PREFIX' "$here/ci/deploy.gitlab-ci.yml")" = fleet-admin-cred ] &&
  ok "the tenant admin secret prefix is fleet-admin-cred" || fail "tenant admin secret prefix"
# The client steps (#77): after apply, as the root credential the pipeline
# holds, read as seatrials-deploy (the job's default account), never made here.
check "client-steps follows apply, with the tools (bin/seatrials)" \
  '."client-steps".needs | (index("apply") != null) and (index("tools") != null)'
check "client-steps reads the root credential as seatrials-deploy (ci_gcp && ci_crypto root), then deploy/client-steps.sh" \
  '(."client-steps".script | join("\n") | test("ci_gcp && ci_crypto root && deploy/client-steps.sh")) and
   ((."client-steps".variables.GCP_DEPLOY_SA // "seatrials-deploy@tacplus-dev.iam.gserviceaccount.com") == "seatrials-deploy@tacplus-dev.iam.gserviceaccount.com")'
check "client-steps runs in the environment seatrials, one at a time with apply" \
  '."client-steps".environment.name == "seatrials" and ."client-steps".resource_group == "seatrials"'
# The functional suite's RPC items (#88) call the fleet as that root credential too, read the same way,
# one at a time with apply: they verify tenant IDs, install the suite's pairs and delete kernel's pods.
check "test reads the root credential as seatrials-deploy (ci_crypto root), after the key material" \
  '(.test.script | join("\n") | test("ci_crypto pinned && ci_cert && ci_crypto root &&")) and
   ((.test.variables.GCP_DEPLOY_SA // "seatrials-deploy@tacplus-dev.iam.gserviceaccount.com") == "seatrials-deploy@tacplus-dev.iam.gserviceaccount.com")'
check "test runs one at a time with apply" '.test.resource_group == "seatrials"'
check "no job but client-steps and test reads the root credential" \
  '[to_entries[] | select(.value.script | join("\n") | test("ci_crypto root")) | .key] | sort == ["client-steps", "test"]'
# No GitLab variable holds the CA or the crypto file (#44): nothing reads one,
# save ci_no_gitlab_key_material, which refuses a job that still holds one.
readers=$(grep -rlE 'FLEET_(CRYPTO_YAML|CA_PEM|INIT_TOKEN)' "$here/ci" "$here/deploy" "$here/images" "$here/test-idp" |
  grep -vE '/ci/lib\.sh$|_test\.sh$')
[ -z "$readers" ] && ok "no script reads the GitLab variables that held the key material (#44)" ||
  fail "the GitLab variables that held the key material are still read: $readers"
check "apply-letsencrypt is retired (#35)" 'has("apply-letsencrypt") | not'
grep -q 'SEATRIALS_ALLOW_LETSENCRYPT\|letsencrypt-guard' "$here/ci/deploy.gitlab-ci.yml" "$here/deploy/diff.sh" &&
  fail "the letsencrypt guard is still in the pipeline" || ok "the letsencrypt guard is retired (#35)"

# --- the certificate (#35) ---
stages=$(yq -o=json '.stages' "$here/ci/deploy.gitlab-ci.yml")
[ "$(jq '(index("checks") < index("cert")) and (index("cert") < index("images")) and (index("cert") < index("generate"))
  and (index("cert") < index("diff"))' <<<"$stages")" = true ] &&
  ok "the cert stage comes after checks and before images, generate and diff" || fail "stages: $stages"
check "cert is its own stage" '.cert.stage == "cert"'
check "cert runs ci/cert.sh, as the deploy account" '.cert.script | join("\n") | test("ci_gcp") and test("ci/cert.sh")'
check "cert hands the secret version on as its dotenv" \
  '(.cert.script | join("\n") | test("CERT_ENV_OUT=")) and .cert.artifacts.reports.dotenv != null'
check "cert is not manual and a failed cert fails the pipeline" '.cert.when == "on_success" and .cert.allow_failure == false'
check "cert waits for the checks" '[.cert.needs[] | if type == "object" then .job else . end] | index("checks") != null'
check "no two pipelines write the certificate at once" '.cert.resource_group != null'
for j in generate diff apply test; do
  check "$j waits for cert and takes its version" \
    "[.$j.needs[] | if type == \"object\" then select(.artifacts != false) | .job else . end] | index(\"cert\") != null"
  check "$j installs the version cert passed on (ci_cert), after the fleet's key material from Secret Manager (ci_crypto, after ci_gcp)" \
    ".$j.script | join(\"\\n\") | test(\"ci_gcp && ci_crypto pinned && ci_cert\")"
done
check "diff waits for cert (the certificate is in the render it shows)" \
  '[.diff.needs[] | if type == "object" then .job else . end] | index("cert") != null'

# The daily schedule: the parent pipeline runs on a schedule, and nothing in
# this one skips the certificate or the apply on it.
[[ "$(yq '.workflow.rules[0].if' "$here/ci/gitlab-project.gitlab-ci.yml")" == *schedule* ]] &&
  ok "the workflow admits the daily schedule" || fail "the workflow does not admit a schedule"
[ "$(yq '.workflow // "none"' "$here/ci/deploy.gitlab-ci.yml")" = none ] &&
  ok "the child pipeline has no workflow of its own to drop a schedule" || fail "the child pipeline has a workflow"
for j in releases cert generate diff apply test; do
  check "$j has no rule that skips it on a schedule" \
    "[.$j.rules[]? | select((.if // \"\") | test(\"schedule\")) | select(.when == \"never\" or .when == \"manual\")] | length == 0"
  check "$j has no except or only that drops a schedule" ".$j.only == null and .$j.except == null"
done
[ -n "$(job apply .)" ] || fail "no apply job rendered"

# --- the heads run (#112) ---
# A schedule whose description starts with `heads` runs the heads run: fleet-plan writes FLEET_HEADS into the
# child pipeline as it writes FLEET_COMMIT (no pipeline variable); any other pipeline, the daily one too, has none.
plan() { # SCHEDULE-DESCRIPTION -> FLEET_HEADS of the deploy.yml fleet-plan writes, or why it wrote none
  local d; d=$(mktemp -d)
  ( cd "$d" && CI_PIPELINE_SCHEDULE_DESCRIPTION=$1 here=$here bash -c '
      github_fetch() { mkdir -p "$1/ci" && cp "$here/ci/deploy.gitlab-ci.yml" "$1/ci/" && git -C "$1" init -q &&
        git -C "$1" add . && git -C "$1" -c user.name=t -c user.email=t@t commit -qm "the fleet"; }
      '"$(yq '.fleet-plan.script[1]' "$here/ci/gitlab-project.gitlab-ci.yml")" ) > "$d/out" 2>&1 &&
    yq '.variables.FLEET_HEADS + " " + (.variables.FLEET_COMMIT | length | tostring)' "$d/deploy.yml" || cat "$d/out"
  rm -rf "$d"
}
[ "$(yq '.variables.FLEET_HEADS' "$here/ci/deploy.gitlab-ci.yml")" = "" ] &&
  ok "the child pipeline's FLEET_HEADS is empty, for fleet-plan to write" || fail "ci/deploy.gitlab-ci.yml's FLEET_HEADS is not empty"
check_plan() { [ "$(plan "$1")" = "$2" ] && ok "$3" || fail "$3: got [$(plan "$1")], want [$2]"; }
check_plan "heads, daily" "1 40" "a schedule described heads… is the heads run (FLEET_HEADS 1), at the commit fleet-plan resolved"
check_plan "daily" " 40" "any other schedule is not the heads run"
check_plan "" " 40" "a pipeline started by hand is not the heads run"
for j in images generate diff apply test; do
  check "$j puts the heads in the checkout in the heads run (ci_heads), after ci/lib.sh" \
    ".\"$j\".script | join(\"\\n\") | test(\"source ci/lib.sh && ci_heads &&\")"
  check "$j has the tools job's artifacts (the heads' overlay)" \
    "[.\"$j\".needs[] | if type == \"object\" then select(.artifacts != false) | .job else . end] | index(\"tools\") != null"
done
check "tools runs the tool build" '.tools.script | join("\n") | test("ci/tools.sh")'
check "tools keeps the heads (heads/), whatever happened" '.tools.artifacts.when == "always" and (.tools.artifacts.paths | index("heads/") != null)'
check "images keeps each failed build's log and the build image for the report" \
  '(.images.script | join("\n") | test("IMAGES_FAILED_DIR=\\$CI_PROJECT_DIR/heads/images") and test("build-image-ref > \"\\$CI_PROJECT_DIR/heads/build-image\"")) and
   .images.artifacts.when == "always" and (.images.artifacts.paths | index("heads/images/") != null and index("heads/build-image") != null)'
check "test keeps the suite's results for the report (E2E_RESULTS)" \
  '(.test.script | join("\n") | test("E2E_RESULTS=\\$CI_PROJECT_DIR/e2e.json")) and (.test.artifacts.paths | index("e2e.json") != null)'
check "heads-report runs in the heads run alone, whatever happened before it" \
  '([."heads-report".rules[] | select(.if == "$FLEET_HEADS == \"1\"" and .when == "always")] | length == 1) and (."heads-report".rules | length == 1)'
check "heads-report has the tools', the images' and the test's artifacts" \
  '[."heads-report".needs[] | select(.artifacts != false) | .job] | sort == ["images", "test", "tools"]'
check "heads-report writes the report and publishes it" \
  '."heads-report".script | join("\n") | test("ci/heads.sh report && ci/heads.sh publish")'
check "heads-report keeps the report and the line" \
  '."heads-report".artifacts.when == "always" and (."heads-report".artifacts.paths | sort == ["heads/line", "heads/report.json"])'
check "heads-report fails the pipeline only when it cannot report: it holds nothing else" '."heads-report".allow_failure == false'
check "no job but heads-report is the heads run's alone" \
  '[to_entries[] | select(.value.rules != null and (.value.rules | tostring | test("FLEET_HEADS"))) | .key] == ["heads-report"]'

# --- a failed step stops the job (#62) ---
# Under set -e a failure inside an && list, save its last command, does not
# stop the shell: the job would run on without the setup the list made. So a
# script line that is an && list (or holds one) and is not the job's last
# ends with `|| exit`.
unstopped=$(jq -r 'to_entries[] | .key as $k
  | [.value.script[] | split("\n")[] | sub("^\\s+"; "") | select(. != "" and (startswith("#") | not))]
  | .[:-1][] | select(test("&&") and (test("\\|\\|\\s*exit( [0-9]+)?$") | not)) | "  \($k): \(.)"' <<<"$jobs")
[ -z "$unstopped" ] && ok "no && list in a job's script is followed by more lines without || exit" ||
  fail "an && list in a job's script is followed by more lines without || exit:"$'\n'"$unstopped"
# Each job's script, run as GitLab runs it (before_script's set -euo pipefail),
# with every ci_* step of ci/lib.sh and every script it runs stubbed: when any
# one step refuses, the job fails, nothing after it runs, and its refusal is
# the job's last error. A step that is an if's condition (ci_test_idp_set_up)
# is a skip, not a refusal.
sandbox=$(mktemp -d)
trap 'rm -rf "$sandbox"' EXIT
for j in $(jq -r 'keys[]' <<<"$jobs"); do
  script=$(jq -r --arg j "$j" '.[$j].script | join("\n")' <<<"$jobs")
  rm -rf "$sandbox/src" && mkdir -p "$sandbox/src/ci"
  for c in $(grep -oE '(^|[ ;&|(=])(bin|ci|deploy|images|test-idp)/[A-Za-z0-9._-]+' <<<"$script" | sed -E 's/^[ ;&|(=]//' | sort -u); do
    [ "$c" = ci/lib.sh ] && continue
    mkdir -p "$sandbox/src/$(dirname "$c")"
    printf '#!/bin/sh\necho %s >> "$RAN"\n' "$c" > "$sandbox/src/$c" && chmod +x "$sandbox/src/$c"
  done
  steps=$(grep -oE '\bci_[a-z_]+' <<<"$script" | sort -u)
  for s in $steps; do
    echo "$s() { echo $s >> \"\$RAN\"; [ \"\$FAIL\" != $s ] || { echo '$s: refused' >&2; return 3; }; }"
  done > "$sandbox/src/ci/lib.sh"
  for s in $(grep -vE '\bif ci_[a-z_]+' <<<"$script" | grep -oE '\bci_[a-z_]+' | sort -u); do
    : > "$sandbox/ran"
    rc=0
    ( cd "$sandbox" && RAN=$sandbox/ran FAIL=$s CI_PROJECT_DIR=$sandbox REGISTRY=registry.invalid \
        bash -c "set -euo pipefail
$script" ) >/dev/null 2>"$sandbox/err" || rc=$?
    if [ "$rc" != 0 ] && [ "$(tail -n1 "$sandbox/err")" = "$s: refused" ] && [ "$(tail -n1 "$sandbox/ran")" = "$s" ]; then
      ok "$j stops at a refused $s"
    else
      fail "$j runs on past a refused $s (exit $rc; then ran: $(awk -v s="$s" 'f; $0 == s { f = 1 }' "$sandbox/ran" | xargs); last error: $(tail -n1 "$sandbox/err"))"
    fi
  done
done

[ "$failed" = 0 ] && echo "all passed" || { echo "pipeline tests failed"; exit 1; }
