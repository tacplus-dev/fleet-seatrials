#!/usr/bin/env bash
# Copyright (c) 2026 Jody Scott
# SPDX-License-Identifier: Apache-2.0
#
# Tests ci/lib.sh's ci_kube, ci_cert (#35), ci_test_idp_seeds and the test-idp
# and test-idp-signin jobs (#31, #27),
# against a stub gcloud and kubectl. ci_kube fails, saying why, when gcloud gives it no
# credentials for the cluster or leaves no current context, even where the
# job's && list turns errexit off; it names the context it set. The
# test-idp-signin job skips, saying the test IdP is not set up yet, when the
# secret test-idp-seeds has no version (the test-idp job stores the first),
# before it asks the cluster for anything; with the seeds it runs
# test-idp/apply.sh and test-idp/signin.sh, and it fails, saying why, when
# Secret Manager refuses them or a version lacks one. seatrials' jobs read the
# seeds optional: refused, they go on without them (ci_test_idp_seeds). ci_google_signin hands
# them the latest version of google-signin-seatrials as GOOGLE_SIGNIN_FILE, and with
# none yet, or refused, goes on without it, saying so (#46). lib.sh runs from a copy, so its cleanup never touches
# this checkout. ci_cert installs the certificate version the cert job passed
# on (CERT_SECRET, CERT_VERSION), that version and no other, as crypto.yaml's
# edge_tls[0], and fails, saying so, without them or when the secret refuses.
# ci_gcp hands its credential to Application Default Credentials (lego).
# ci_entra (cloud#169) skips until the pipeline app exists, then exchanges the
# job's assertion through a stub curl and passes Graph's token in a private file.
# ci_crypto places the fleet's key material from Secret Manager, and it and the
# init-secrets job refuse a job that still holds a GitLab variable of the old
# way (#44); `ci_crypto root` places the root credential alone, in the job's
# SEATRIALS_HOME, for the client-steps job (#77). ci_heads puts the heads run's
# overlay in the checkout, and does nothing outside that run (#112). The test
# job's after_script runs deploy/diagnose.sh, signed in again, only when the job
# failed, and exits 0 whatever happens (#140). Needs bash, jq, yq and openssl.
#
#   ci/lib_test.sh
set -uo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
failed=0
fail() { echo "FAIL $*"; failed=1; }
ok() { echo "ok   $*"; }

# A stub gcloud: WIF login, and get-credentials, which writes the context to
# $KUBECONFIG, or refuses when GKE_REFUSE is set, or writes none when
# GKE_NO_CONTEXT is set. A stub kubectl answers current-context from it.
mkdir -p "$work/bin" "$work/log"
cat > "$work/bin/gcloud" <<EOF
#!/usr/bin/env bash
echo "gcloud \$*" >> "$work/log/gcloud"
case "\$1 \$2" in
  "iam workload-identity-pools") for a in "\$@"; do case "\$a" in --output-file=*) echo '{}' > "\${a#*=}" ;; esac; done ;;
  "config get") echo test-idp-deploy@p.iam.gserviceaccount.com ;;
  "secrets versions")
    [ -z "\${SM_REFUSE:-}" ] || { echo "ERROR: (gcloud.secrets.versions.access) PERMISSION_DENIED: denied" >&2; exit 1; }
    payload=$work/payload.pem
    case " \$* " in *" --secret=test-idp-seeds "*)
      [ -z "\${SEEDS_NONE:-}" ] || { echo "ERROR: (gcloud.secrets.versions.access) NOT_FOUND: Secret [projects/1/secrets/test-idp-seeds] not found or has no versions." >&2; exit 1; }
      payload=$work/seeds\${SEEDS_BAD:+-bad} ;;
    *" --secret=google-signin-seatrials "*)
      [ -z "\${GOOGLE_NONE:-}" ] || { echo "ERROR: (gcloud.secrets.versions.access) NOT_FOUND: Secret [projects/1/secrets/google-signin-seatrials] not found or has no versions." >&2; exit 1; }
      payload=$work/google-signin ;;
    *" --secret=fleet-root-cred-seatrials "*)
      [ -z "\${ROOT_NONE:-}" ] || { echo "ERROR: (gcloud.secrets.versions.access) NOT_FOUND: Secret [projects/1/secrets/fleet-root-cred-seatrials] not found or has no versions." >&2; exit 1; }
      payload=$work/root-cred ;;
    *" --secret=fleet-admin-cred-alpha-seatrials "*) payload=$work/admin-alpha ;;
    *" --secret=fleet-admin-cred-beta-seatrials "*)
      [ -z "\${ADMIN_NONE:-}" ] || { echo "ERROR: NOT_FOUND: no enabled admin version" >&2; exit 1; }
      payload=$work/admin-beta ;;
    *" --secret=fleet-crypto-seatrials "*|*" --secret=fleet-ca-seatrials "*)
      [ -z "\${FLEET_NONE:-}" ] || { echo "ERROR: (gcloud.secrets.versions.access) NOT_FOUND: Secret [projects/1/secrets/fleet-crypto-seatrials] not found or has no versions." >&2; exit 1; }
      case " \$* " in *fleet-crypto-*) payload=$work/fleet-crypto ;; *) payload=$work/fleet-ca ;; esac ;;
    esac
    for a in "\$@"; do case "\$a" in --out-file=*) cp "\$payload" "\${a#*=}" ;; esac; done ;;
  "container clusters")
    echo "Fetching cluster endpoint and auth data." >&2
    if [ -n "\${GKE_REFUSE:-}" ]; then
      echo "ERROR: (gcloud.container.clusters.get-credentials) ResponseError: code=403, message=Required \"container.clusters.get\" permission(s)." >&2
      exit 1
    fi
    [ -n "\${GKE_NO_CONTEXT:-}" ] && : > "\$KUBECONFIG" || echo "gke_p_\$6_\$4" > "\$KUBECONFIG" ;;
esac
exit 0
EOF
cat > "$work/bin/kubectl" <<'EOF'
#!/usr/bin/env bash
[ "$*" = "config current-context" ] || { echo "kubectl $*" >&2; exit 2; }
[ -s "${KUBECONFIG:-}" ] || { echo "error: current-context is not set" >&2; exit 1; }
cat "$KUBECONFIG"
EOF
cat > "$work/bin/curl" <<'EOF'
#!/usr/bin/env bash
set -eu
echo called >> "$HOME/log/curl"
[[ "$*" != *"$ENTRA_ID_TOKEN"* ]]
[[ " $* " == *" https://login.example.test/fleet/oauth2/v2.0/token "* ]]
[[ " $* " == *" -d grant_type=client_credentials "* ]]
[[ " $* " == *" --data-urlencode client_id=pipeline-app "* ]]
[[ " $* " == *" --data-urlencode scope=https://graph.microsoft.com/.default "* ]]
[[ " $* " == *" -d client_assertion_type=urn:ietf:params:oauth:client-assertion-type:jwt-bearer "* ]]
while [ "$#" -ge 2 ]; do
  if [[ $1 == --data-urlencode && $2 == client_assertion@*/entra-oidc-token ]]; then
    file=${2#client_assertion@}
    [[ $(stat -c %a "$file") == 600 && $(<"$file") == "$ENTRA_ID_TOKEN" ]]
    if [ -n "${ENTRA_REFUSE:-}" ]; then
      printf '{"error":"invalid_client","error_description":"AADSTS700213: no matching credential.\\r\\n%s","trace_id":"%s"}\n' \
        "$ENTRA_ID_TOKEN" "$ENTRA_TEST_ACCESS_TOKEN"
    else
      printf '{"access_token":"%s"}\n' "$ENTRA_TEST_ACCESS_TOKEN"
    fi
    exit 0
  fi
  shift
done
exit 2
EOF
chmod +x "$work/bin/"*

# The job's tree: lib.sh, cert-install.sh, and stubs apply.sh and signin.sh that say they ran.
src=$work/job/src
mkdir -p "$src/ci" "$src/test-idp" "$src/deploy/bootstrap"
cp "$here/ci/lib.sh" "$here/ci/cert-install.sh" "$src/ci/"
# A certificate version: leaf and key (self-signed is enough here).
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout "$work/leaf.key" -out "$work/leaf.crt" \
  -days 30 -subj /CN=tacplus.dev 2>/dev/null
cat "$work/leaf.crt" "$work/leaf.key" > "$work/payload.pem"
# The test IdP's seeds, as the secret test-idp-seeds holds them; one line only is malformed.
printf 'TEST_IDP_SEED=the-user-seed-0123456789\nTEST_IDP_CLIENT_SEED=the-client-seed-0123456789\n' > "$work/seeds"
head -1 "$work/seeds" > "$work/seeds-bad"
printf '{"web":{"client_id":"c","client_secret":"the-google-secret"}}\n' > "$work/google-signin"
for t in apply signin; do
  printf '#!/usr/bin/env bash\necho "%s.sh ran on $(kubectl config current-context) with ${TEST_IDP_SEED:+the seed}/${TEST_IDP_CLIENT_SEED:+the client seed}"\n' "$t" > "$src/test-idp/$t.sh"
  chmod +x "$src/test-idp/$t.sh"
done

# job [VAR=VALUE...] -- SCRIPT: SCRIPT in the job's directory, as the runner
# runs a script line (errexit, pipefail), with the test-idp job's variables.
job() {
  local envs=()
  while [ "$1" != -- ]; do envs+=("$1"); shift; done; shift
  rm -f "$work/log/"*
  ( cd "$work/job" && env -i HOME="$work" PATH="$work/bin:$PATH" \
      GCP_ID_TOKEN=the-jobs-id-token GCP_WIF_PROVIDER=projects/1/locations/global/workloadIdentityPools/p/providers/g \
      GCP_DEPLOY_SA=test-idp-deploy@p.iam.gserviceaccount.com CLUSTER=dev ZONE=us-central1-a "${envs[@]}" \
      bash -c "set -eo pipefail; $1" ) > "$work/out" 2>&1
}

# --- ci_kube ------------------------------------------------------------------

if job -- 'cd src && source ci/lib.sh && ci_gcp && ci_kube && echo "next ran"'; then
  grep -qx 'kube: gke_p_us-central1-a_dev' "$work/out" && grep -qx 'next ran' "$work/out" &&
    ok "ci_kube names the context it set" || fail "ci_kube: $(cat "$work/out")"
  grep -q '^gcloud container clusters get-credentials dev --zone us-central1-a --project tacplus-dev' "$work/log/gcloud" &&
    ok "ci_kube asks for CLUSTER in ZONE" || fail "get-credentials: $(cat "$work/log/gcloud")"
else
  fail "ci_kube with credentials: $(cat "$work/out")"
fi

if job GKE_REFUSE=1 -- 'cd src && source ci/lib.sh && ci_gcp && ci_kube && echo "next ran"'; then
  fail "ci_kube succeeded with no credentials: $(cat "$work/out")"
else
  ! grep -q 'next ran' "$work/out" && grep -q 'kube: no credentials for the cluster dev (us-central1-a)' "$work/out" &&
    grep -q 'container.clusters.get' "$work/out" &&
    ok "ci_kube fails with gcloud's error when it gets no credentials" || fail "ci_kube refused: $(cat "$work/out")"
fi

if job GKE_NO_CONTEXT=1 -- 'cd src && source ci/lib.sh && ci_gcp && ci_kube && echo "next ran"'; then
  fail "ci_kube succeeded with no current context: $(cat "$work/out")"
else
  ! grep -q 'next ran' "$work/out" && grep -q 'kube: no current context' "$work/out" &&
    ok "ci_kube fails when it is left no current context" || fail "ci_kube, no context: $(cat "$work/out")"
fi

# --- ci_gcp, ci_cert ------------------------------------------------------------

if job -- 'cd src && source ci/lib.sh && ci_gcp && echo "adc=$GOOGLE_APPLICATION_CREDENTIALS" && test -f "$GOOGLE_APPLICATION_CREDENTIALS"'; then
  ok "ci_gcp hands its federated credential to Application Default Credentials"
else
  fail "ci_gcp, Application Default Credentials: $(cat "$work/out")"
fi

cert_job='cd src && source ci/lib.sh && printf "pki:\n    root_ca: {}\n" > deploy/bootstrap/crypto.yaml && ci_gcp && ci_cert &&
  yq ".pki.edge_tls[0].chain[0].base64" deploy/bootstrap/crypto.yaml | base64 -d > ../installed.pem && echo "next ran"'
if job CERT_SECRET=tls-seatrials CERT_VERSION=7 CERT_PROJECT=tacplus-dev -- "$cert_job"; then
  grep -q 'next ran' "$work/out" && cmp -s "$work/job/installed.pem" "$work/leaf.crt" &&
    ok "ci_cert installs the certificate as crypto.yaml's edge_tls[0]" || fail "ci_cert: $(cat "$work/out")"
  grep -q '^gcloud secrets versions access 7 --secret=tls-seatrials --project=tacplus-dev ' "$work/log/gcloud" &&
    ok "ci_cert reads the version the cert job passed on, not latest" || fail "ci_cert read: $(cat "$work/log/gcloud")"
  ! grep -q 'PRIVATE KEY' "$work/out" && ok "ci_cert prints nothing secret" || fail "ci_cert printed the key"
else
  fail "ci_cert: $(cat "$work/out")"
fi
if job -- "$cert_job"; then
  fail "ci_cert succeeded with no version from the cert job: $(cat "$work/out")"
else
  ! grep -q 'next ran' "$work/out" && grep -q 'the cert job passes them on' "$work/out" &&
    ok "ci_cert fails, saying why, without the cert job's version" || fail "ci_cert, no version: $(cat "$work/out")"
fi
if job CERT_SECRET=tls-seatrials CERT_VERSION=7 CERT_PROJECT=tacplus-dev SM_REFUSE=1 -- "$cert_job"; then
  fail "ci_cert succeeded when Secret Manager refused: $(cat "$work/out")"
else
  ! grep -q 'next ran' "$work/out" && grep -q 'PERMISSION_DENIED' "$work/out" &&
    ok "ci_cert fails with Secret Manager's error" || fail "ci_cert, refused: $(cat "$work/out")"
fi

# --- the test-idp-signin job --------------------------------------------------

script=$(yq '."test-idp-signin".script[0]' "$here/ci/deploy.gitlab-ci.yml")
[ "$(yq '."test-idp-signin".script | length' "$here/ci/deploy.gitlab-ci.yml")" = 1 ] && [ -n "$script" ] ||
  fail "test-idp-signin: want one script line, got $(yq '."test-idp-signin".script' "$here/ci/deploy.gitlab-ci.yml")"

ran_on="on gke_p_us-central1-a_dev with the seed/the client seed"
if job SEEDS_NONE=1 -- "$script"; then
  grep -q 'skip: the test IdP is not set up yet' "$work/out" && ! grep -q '\.sh ran' "$work/out" &&
    ! grep -q 'container clusters' "$work/log/gcloud" &&
    ok "test-idp-signin skips, before the cluster, when test-idp-seeds has no version yet" ||
    fail "test-idp-signin, no seeds: $(cat "$work/out"; cat "$work/log/gcloud" 2>/dev/null)"
else
  fail "test-idp-signin fails when the test IdP is not set up: $(cat "$work/out")"
fi

if job -- "$script"; then
  [ "$(grep '\.sh ran' "$work/out")" = "$(printf 'apply.sh ran %s\nsignin.sh ran %s' "$ran_on" "$ran_on")" ] &&
    ! grep -q skip "$work/out" &&
    ok "test-idp-signin applies the test IdP as main has it, then runs signin.sh, on the dev cluster, with the seeds from test-idp-seeds" ||
    fail "test-idp-signin, set up: $(cat "$work/out")"
  grep -q '^gcloud secrets versions access latest --secret=test-idp-seeds --project=tacplus-dev ' "$work/log/gcloud" &&
    ok "the seeds are the latest version of test-idp-seeds" || fail "seeds read: $(cat "$work/log/gcloud")"
  ! grep -q 'seed-0123456789' "$work/out" && ok "the seeds are never printed" || fail "a seed was printed: $(cat "$work/out")"
else
  fail "test-idp-signin, set up: $(cat "$work/out")"
fi

if job GKE_REFUSE=1 -- "$script"; then
  fail "test-idp-signin passes when ci_kube gets no credentials: $(cat "$work/out")"
else
  ! grep -q '\.sh ran' "$work/out" && ok "test-idp-signin fails when the cluster refuses it" ||
    fail "test-idp-signin, refused: $(cat "$work/out")"
fi

if job SM_REFUSE=1 -- "$script"; then
  fail "test-idp-signin passes when Secret Manager refuses the seeds: $(cat "$work/out")"
else
  ! grep -q '\.sh ran' "$work/out" && grep -q 'cannot read the secret test-idp-seeds' "$work/out" &&
    grep -q PERMISSION_DENIED "$work/out" &&
    ok "test-idp-signin fails with Secret Manager's error when it may not read the seeds" ||
    fail "test-idp-signin, seeds refused: $(cat "$work/out")"
fi

if job SEEDS_BAD=1 -- "$script"; then
  fail "test-idp-signin passes with only one seed: $(cat "$work/out")"
else
  ! grep -q '\.sh ran' "$work/out" && grep -q 'not two lines TEST_IDP_SEED=' "$work/out" &&
    ok "test-idp-signin refuses a version of test-idp-seeds without both seeds" ||
    fail "test-idp-signin, one seed: $(cat "$work/out")"
fi

# --- the test-idp job: the seeds, then the apply ------------------------------

script=$(yq '."test-idp".script | join("\n")' "$here/ci/deploy.gitlab-ci.yml")
if job SEEDS_NONE=1 -- "$script"; then
  [ "$(grep '\.sh ran' "$work/out")" = "apply.sh ran on gke_p_us-central1-a_dev with /" ] &&
    ok "test-idp applies with no seeds yet, for apply.sh to generate them" || fail "test-idp, no seeds: $(cat "$work/out")"
else
  fail "test-idp, no seeds: $(cat "$work/out")"
fi
if job -- "$script"; then
  [ "$(grep '\.sh ran' "$work/out")" = "apply.sh ran $ran_on" ] &&
    ok "test-idp applies with the stored seeds" || fail "test-idp, seeds: $(cat "$work/out")"
else
  fail "test-idp, seeds: $(cat "$work/out")"
fi

# --- seatrials' jobs: the seeds when they may read them, else without ---------

if job -- 'cd src && source ci/lib.sh && ci_gcp && ci_test_idp_seeds optional && echo "next ran with ${TEST_IDP_SEED:+the seed}/${TEST_IDP_CLIENT_SEED:+the client seed}"'; then
  grep -qx 'next ran with the seed/the client seed' "$work/out" &&
    ok "ci_test_idp_seeds optional reads the seeds" || fail "optional seeds: $(cat "$work/out")"
else
  fail "optional seeds: $(cat "$work/out")"
fi
if job SM_REFUSE=1 -- 'cd src && source ci/lib.sh && ci_gcp && ci_test_idp_seeds optional && echo "next ran with ${TEST_IDP_SEED:+the seed}/${TEST_IDP_CLIENT_SEED:+the client seed}"'; then
  grep -qx 'next ran with /' "$work/out" && grep -q 'cannot read the secret test-idp-seeds' "$work/out" &&
    ok "ci_test_idp_seeds optional goes on without the seeds when it may not read them, saying so" ||
    fail "optional seeds, refused: $(cat "$work/out")"
else
  fail "ci_test_idp_seeds optional failed when refused: $(cat "$work/out")"
fi
if job TEST_IDP_SEED=from-env TEST_IDP_CLIENT_SEED=from-env -- 'cd src && source ci/lib.sh && ci_gcp && ci_test_idp_seeds && echo "next ran with $TEST_IDP_SEED"'; then
  grep -qx 'next ran with from-env' "$work/out" && ! grep -q 'test-idp-seeds' "$work/log/gcloud" &&
    ok "seeds already in the environment are kept, the secret not read" || fail "seeds from the environment: $(cat "$work/out")"
else
  fail "seeds from the environment: $(cat "$work/out")"
fi
for j in apply signin-secrets test; do
  yq ".\"$j\".script | join(\"\n\")" "$here/ci/deploy.gitlab-ci.yml" | grep -q 'ci_gcp.*ci_test_idp_seeds optional\|^ *ci_test_idp_seeds optional' &&
    ok "$j reads the test IdP's seeds, optional" || fail "$j does not read the test IdP's seeds (ci_test_idp_seeds optional)"
done

# --- Google's client secret, from google-signin-seatrials (#46) ----------------

google='cd src && source ci/lib.sh && ci_gcp && ci_google_signin && echo "next ran with ${GOOGLE_SIGNIN_FILE:+$(cat "$GOOGLE_SIGNIN_FILE")}"'
if job -- "$google"; then
  grep -qx 'next ran with {"web":{"client_id":"c","client_secret":"the-google-secret"}}' "$work/out" &&
    grep -q -- '--secret=google-signin-seatrials --project=tacplus-dev' "$work/log/gcloud" &&
    ! grep -v '^next ran' "$work/out" | grep -q the-google-secret &&
    ok "ci_google_signin hands on the latest version of google-signin-seatrials" || fail "ci_google_signin: $(cat "$work/out")"
else
  fail "ci_google_signin: $(cat "$work/out")"
fi
if job GOOGLE_NONE=1 -- "$google"; then
  grep -qx 'next ran with ' "$work/out" && grep -q 'google: the secret google-signin-seatrials has no version yet' "$work/out" &&
    ok "ci_google_signin goes on without a version, saying so" || fail "ci_google_signin, no version: $(cat "$work/out")"
else
  fail "ci_google_signin failed with no version: $(cat "$work/out")"
fi
if job SM_REFUSE=1 -- "$google"; then
  grep -qx 'next ran with ' "$work/out" && grep -q 'google: cannot read the secret google-signin-seatrials as .*PERMISSION_DENIED' "$work/out" &&
    ok "ci_google_signin goes on when it may not read the secret, with Secret Manager's error" ||
    fail "ci_google_signin, refused: $(cat "$work/out")"
else
  fail "ci_google_signin failed when refused: $(cat "$work/out")"
fi
for j in apply signin-secrets; do
  yq ".\"$j\".script | join(\"\n\")" "$here/ci/deploy.gitlab-ci.yml" | grep -q 'ci_google_signin.*deploy/signin-secrets.sh\|^ *ci_google_signin' &&
    ok "$j reads Google's secret from Secret Manager" || fail "$j does not read Google's secret (ci_google_signin)"
done

# --- the pipeline app signs in to Graph (cloud#169) -----------------------------

entra_config=$src/deploy/entra-federation.yaml
printf 'pipeline_client_id: ""\n' > "$entra_config"
entra='cd src && source ci/lib.sh && ci_entra'
rc=0; job -- "$entra" || rc=$?
[ "$rc" = 4 ] && [ ! -e "$work/log/curl" ] &&
  grep -Fxq "entra: no pipeline app yet (docs/deploy-pipeline.md, The Microsoft federated credential, by the pipeline): skipped" "$work/out" &&
  ok "ci_entra skips before sign-in until the pipeline app exists" || fail "ci_entra skip (exit $rc)"
entra_job=$(yq '."entra-federation".script | join("\n")' "$here/ci/deploy.gitlab-ci.yml")
job -- "$entra_job" && [ ! -e "$work/log/curl" ] && grep -q ': skipped$' "$work/out" &&
  ok "the entra-federation job treats the skip as success" || fail "entra-federation job skip"

printf 'pipeline_client_id: pipeline-app\nlogin: https://login.example.test\ntenant: fleet\n' > "$entra_config"
# Made-up sentinels, never real tokens: each must stay out of the output.
oidc_sentinel=oidc-sentinel-169 graph_sentinel=graph-sentinel-169
entra_tokens=(ENTRA_ID_TOKEN="$oidc_sentinel" ENTRA_TEST_ACCESS_TOKEN="$graph_sentinel")
if job "${entra_tokens[@]}" -- "$entra"' &&
    [ "$(printenv ENTRA_TOKEN_FILE)" = "$ci_tmp/entra-graph-header" ] &&
    [ "$(stat -c %a "$ENTRA_TOKEN_FILE")" = 600 ] &&
    cmp -s "$ENTRA_TOKEN_FILE" <(printf "Authorization: Bearer %s\n" "$ENTRA_TEST_ACCESS_TOKEN") &&
    [ ! -e "$ci_tmp/entra-response" ]'; then
  grep -Fxq 'entra: signed in to Graph as pipeline-app through GitLab OIDC' "$work/out" &&
    ! grep -Eq 'oidc-sentinel-169|graph-sentinel-169' "$work/out" &&
    ok "ci_entra exchanges a file assertion for a private Graph bearer header" || fail "ci_entra sign-in output"
else
  fail "ci_entra request or Graph header"
fi
rc=0; job "${entra_tokens[@]}" ENTRA_REFUSE=1 -- "$entra" || rc=$?
[ "$rc" = 1 ] &&
  grep -Fxq "entra: Entra refused the pipeline's sign-in: invalid_client: AADSTS700213: no matching credential." "$work/out" &&
  ! grep -Eq 'oidc-sentinel-169|graph-sentinel-169' "$work/out" &&
  ok "ci_entra reports the Entra refusal without either token" || fail "ci_entra refusal (exit $rc)"

# --- ci_crypto, and the init-secrets job (#44) ----------------------------------

# ci_crypto places the latest versions of the Secret Manager secrets
# fleet-crypto-seatrials and fleet-ca-seatrials (init-secrets adds them) as
# deploy/bootstrap/crypto.yaml and ca.pem, printing neither; with no version
# yet it fails, naming the init-secrets job; refused, it fails with Secret
# Manager's error. A job that still holds one of the GitLab variables that
# held them (or the bot's token that wrote them) fails, naming it: no GitLab
# variable holds the CA or the crypto file.
printf 'pki:\n  root_ca: THE-ROOT-KEY\n' > "$work/fleet-crypto"
echo THE-CA-CERT > "$work/fleet-ca"
crypto_job='cd src && source ci/lib.sh && ci_gcp && ci_crypto && cp deploy/bootstrap/crypto.yaml ../placed-crypto &&
  cp deploy/bootstrap/ca.pem ../placed-ca && echo "next ran"'
rm -f "$work/job/placed-"*
if job GCP_DEPLOY_SA=seatrials-deploy@tacplus-dev.iam.gserviceaccount.com -- "$crypto_job"; then
  grep -q 'next ran' "$work/out" && cmp -s "$work/job/placed-crypto" "$work/fleet-crypto" && cmp -s "$work/job/placed-ca" "$work/fleet-ca" &&
    ok "ci_crypto places the fleet's crypto.yaml and ca.pem from Secret Manager" || fail "ci_crypto: $(cat "$work/out")"
  grep -q '^gcloud secrets versions access latest --secret=fleet-crypto-seatrials --project=tacplus-dev ' "$work/log/gcloud" &&
    grep -q '^gcloud secrets versions access latest --secret=fleet-ca-seatrials --project=tacplus-dev ' "$work/log/gcloud" &&
    ok "ci_crypto reads the latest version of each secret in tacplus-dev" || fail "ci_crypto read: $(cat "$work/log/gcloud")"
  ! grep -q 'THE-ROOT-KEY\|THE-CA-CERT' "$work/out" && ok "ci_crypto prints nothing secret" || fail "ci_crypto printed the key material"
else
  fail "ci_crypto: $(cat "$work/out")"
fi
if job FLEET_NONE=1 -- "$crypto_job"; then
  fail "ci_crypto succeeded with no version: $(cat "$work/out")"
else
  ! grep -q 'next ran' "$work/out" && grep -q 'fleet-crypto-seatrials has no version yet: run the manual init-secrets job' "$work/out" &&
    ok "ci_crypto fails, naming the init-secrets job, when the secrets have no version yet" || fail "ci_crypto, no version: $(cat "$work/out")"
fi
if job SM_REFUSE=1 -- "$crypto_job"; then
  fail "ci_crypto succeeded when Secret Manager refused: $(cat "$work/out")"
else
  ! grep -q 'next ran' "$work/out" && grep -q 'cannot read the secret fleet-crypto-seatrials' "$work/out" &&
    grep -q PERMISSION_DENIED "$work/out" &&
    ok "ci_crypto fails with Secret Manager's error" || fail "ci_crypto, refused: $(cat "$work/out")"
fi
for v in FLEET_CRYPTO_YAML FLEET_CRYPTO_YAML_2 FLEET_CA_PEM FLEET_INIT_TOKEN; do
  if job "$v=/builds/tmp/$v" -- "$crypto_job"; then
    fail "ci_crypto succeeded with the GitLab variable $v set: $(cat "$work/out")"
  else
    ! grep -q 'next ran' "$work/out" && grep -q "the job holds the GitLab variable $v: delete it from the project" "$work/out" &&
      ok "ci_crypto refuses a job that holds the GitLab variable $v" || fail "ci_crypto, $v: $(cat "$work/out")"
  fi
done

# ci_crypto root (#77): the root credential, the latest version of
# fleet-root-cred-seatrials, as root.cred.json in the job's SEATRIALS_HOME
# (mode 600, outside the checkout), and nothing else; printed nowhere; with no
# version yet it fails, naming the init-secrets job.
printf '{"key":{"d":"THE-ROOT-PRIVATE-KEY"},"pair":{"id":"root-1"},"pair_id":"root-1","tenant":"/"}\n' > "$work/root-cred"
root_job='cd src && source ci/lib.sh && ci_gcp && ci_crypto root && cp "$SEATRIALS_HOME/root.cred.json" ../placed-root &&
  stat -c %a "$SEATRIALS_HOME/root.cred.json" > ../placed-mode && echo "home $SEATRIALS_HOME" &&
  ls deploy/bootstrap > ../placed-bootstrap && echo "next ran"'
rm -f "$work/job/placed-"*
if job GCP_DEPLOY_SA=seatrials-deploy@tacplus-dev.iam.gserviceaccount.com -- "$root_job"; then
  grep -q 'next ran' "$work/out" && cmp -s "$work/job/placed-root" "$work/root-cred" &&
    [ "$(cat "$work/job/placed-mode")" = 600 ] &&
    ok "ci_crypto root places the root credential in SEATRIALS_HOME, mode 600" || fail "ci_crypto root: $(cat "$work/out")"
  home=$(sed -n 's/^home //p' "$work/out")
  [ -n "$home" ] && [[ "$home" != "$work/job/"* ]] &&
    ok "ci_crypto root's SEATRIALS_HOME is the job's own, outside the checkout" || fail "ci_crypto root's home: $home"
  grep -q '^gcloud secrets versions access latest --secret=fleet-root-cred-seatrials --project=tacplus-dev ' "$work/log/gcloud" &&
    ! grep -q 'fleet-crypto-seatrials\|fleet-ca-seatrials' "$work/log/gcloud" && [ ! -s "$work/job/placed-bootstrap" ] &&
    ok "ci_crypto root reads the latest version of fleet-root-cred-seatrials, and nothing else" ||
    fail "ci_crypto root read: $(cat "$work/log/gcloud")"
  ! grep -q 'THE-ROOT-PRIVATE-KEY' "$work/out" && ok "ci_crypto root prints nothing secret" || fail "ci_crypto root printed the key"
else
  fail "ci_crypto root: $(cat "$work/out")"
fi
if job ROOT_NONE=1 -- "$root_job"; then
  fail "ci_crypto root succeeded with no version: $(cat "$work/out")"
else
  ! grep -q 'next ran' "$work/out" && grep -q 'fleet-root-cred-seatrials has no version yet: run the manual init-secrets job' "$work/out" &&
    ok "ci_crypto root fails, naming the init-secrets job, when the root credential has no version yet" ||
    fail "ci_crypto root, no version: $(cat "$work/out")"
fi
if job FLEET_CA_PEM=/builds/tmp/x -- "$root_job"; then
  fail "ci_crypto root succeeded with the GitLab variable FLEET_CA_PEM set: $(cat "$work/out")"
else
  grep -q 'the job holds the GitLab variable FLEET_CA_PEM' "$work/out" &&
    ok "ci_crypto root refuses a job that holds a GitLab variable of the old way" || fail "ci_crypto root, FLEET_CA_PEM: $(cat "$work/out")"
fi

cp "$here/deploy/bootstrap/operator.yaml" "$src/deploy/bootstrap/"
for t in alpha beta; do
  printf '{"key":{"d":"TEST-ADMIN-KEY-%s"}}\n' "$t" > "$work/admin-$t"
done
admins_job='cd src && source ci/lib.sh && ci_gcp && ci_crypto root &&
  touch "$SEATRIALS_HOME/admin-alpha.cred.json" && chmod 644 "$SEATRIALS_HOME/admin-alpha.cred.json" && ci_crypto admins'
if job -- "$admins_job"' && for t in alpha beta; do
  file=$SEATRIALS_HOME/admin-$t.cred.json
  cmp -s "$file" "$HOME/admin-$t" && [ "$(stat -c %a "$file")" = 600 ] || exit 1
done'; then
  ! grep -q 'TEST-ADMIN-KEY' "$work/out" && ok "ci_crypto admins places both private credentials, mode 600" ||
    fail "ci_crypto admins printed a private key"
else
  fail "ci_crypto admins: credentials or modes"
fi
if job ADMIN_NONE=1 -- "$admins_job"; then fail "missing admin version passed"; else
  grep -q 'fleet-admin-cred-beta-seatrials has no version yet: run the manual init-secrets job' "$work/out" &&
    ok "ci_crypto admins names a missing version" || fail "missing admin version: reason"
fi
if job -- 'cd src && source ci/lib.sh && ci_crypto admins'; then fail "ci_crypto admins without root passed"; else
  grep -q 'ci_crypto root' "$work/out" && ok "ci_crypto admins needs ci_crypto root first" || fail "missing root: reason"
fi

# The init-secrets job: GCP through WIF (its account is the job's GCP_DEPLOY_SA,
# ci/pipeline_test.sh), then deploy/init-secrets.sh; refused while a GitLab
# variable of the old way is left.
printf '#!/usr/bin/env bash\necho "init-secrets.sh ran as $(gcloud config get account)"\n' > "$src/deploy/init-secrets.sh"
chmod +x "$src/deploy/init-secrets.sh"
script=$(yq '."init-secrets".script | join("\n")' "$here/ci/deploy.gitlab-ci.yml")
if job -- "$script"; then
  grep -q '^init-secrets.sh ran as ' "$work/out" && grep -q '^gcloud iam workload-identity-pools create-cred-config' "$work/log/gcloud" &&
    ok "init-secrets runs deploy/init-secrets.sh through WIF" || fail "init-secrets job: $(cat "$work/out")"
else
  fail "init-secrets job: $(cat "$work/out")"
fi
if job FLEET_INIT_TOKEN=glpat-x -- "$script"; then
  fail "init-secrets ran with FLEET_INIT_TOKEN set: $(cat "$work/out")"
else
  ! grep -q 'init-secrets.sh ran' "$work/out" && grep -q 'the job holds the GitLab variable FLEET_INIT_TOKEN' "$work/out" &&
    ! grep -q glpat-x "$work/out" &&
    ok "init-secrets refuses a job that still holds FLEET_INIT_TOKEN, never printing it" || fail "init-secrets, token: $(cat "$work/out")"
fi

# --- ci_heads (#112) ----------------------------------------------------------

# The heads run's overlay, put in the checkout by ci/heads.sh apply; outside it, nothing.
printf '#!/usr/bin/env bash\necho "heads.sh $*"; [ -z "${HEADS_FAIL:-}" ] || { echo "no heads to deploy" >&2; exit 1; }\n' > "$src/ci/heads.sh"
chmod +x "$src/ci/heads.sh"
if job -- 'cd src && source ci/lib.sh && ci_heads && echo "next ran"'; then
  ! grep -q 'heads.sh' "$work/out" && grep -q 'next ran' "$work/out" && ok "ci_heads does nothing outside the heads run" ||
    fail "ci_heads outside the heads run: $(cat "$work/out")"
else
  fail "ci_heads outside the heads run failed: $(cat "$work/out")"
fi
if job FLEET_HEADS=1 -- 'cd src && source ci/lib.sh && ci_heads && echo "next ran"'; then
  grep -qx 'heads.sh apply' "$work/out" && ok "ci_heads puts the heads in the checkout in the heads run (ci/heads.sh apply)" ||
    fail "ci_heads in the heads run: $(cat "$work/out")"
else
  fail "ci_heads in the heads run failed: $(cat "$work/out")"
fi
if job FLEET_HEADS=1 HEADS_FAIL=1 -- 'cd src && source ci/lib.sh && ci_heads && echo "next ran"'; then
  fail "ci_heads passed with no heads: $(cat "$work/out")"
else
  ! grep -q 'next ran' "$work/out" && grep -q 'no heads to deploy' "$work/out" && ok "ci_heads fails with no heads, saying so" ||
    fail "ci_heads with no heads: $(cat "$work/out")"
fi

# --- the test job's after_script: the fleet's pods when it failed (#140) --------

# Run as the runner runs after_script, in a shell of its own with the job's variables: when the job failed
# (CI_JOB_STATUS), deploy/diagnose.sh on the cluster as the deploy account, signed in again, no key material
# read; otherwise nothing at all. It exits 0 whatever happens: it never changes the job's verdict.
printf '#!/usr/bin/env bash\necho "diagnose.sh ran on $(kubectl config current-context)"; [ -z "${DIAG_FAIL:-}" ] || exit 1\n' \
  > "$src/deploy/diagnose.sh"
chmod +x "$src/deploy/diagnose.sh"
after=$(yq '.test.after_script | join("\n")' "$here/ci/deploy.gitlab-ci.yml")
seatrials=GCP_DEPLOY_SA=seatrials-deploy@tacplus-dev.iam.gserviceaccount.com
if job "$seatrials" CI_JOB_STATUS=failed -- "$after"; then
  grep -qx 'diagnose.sh ran on gke_p_us-central1-a_dev' "$work/out" &&
    grep -q '^gcloud container clusters get-credentials dev ' "$work/log/gcloud" &&
    ! grep -q '^gcloud secrets' "$work/log/gcloud" &&
    ok "test's after_script, the job failed: deploy/diagnose.sh on the cluster, signed in again, no secret read" ||
    fail "test's after_script, failed: $(cat "$work/out"; cat "$work/log/gcloud")"
else
  fail "test's after_script, failed, exits non-zero: $(cat "$work/out")"
fi
for status in success canceled; do
  if job "$seatrials" CI_JOB_STATUS=$status -- "$after"; then
    ! grep -q 'diagnose.sh ran' "$work/out" && [ ! -e "$work/log/gcloud" ] &&
      ok "test's after_script, the job $status: nothing runs, not even a sign-in" ||
      fail "test's after_script, $status: $(cat "$work/out")"
  else
    fail "test's after_script, $status, exits non-zero: $(cat "$work/out")"
  fi
done
for refusal in GKE_REFUSE=1 GCP_ID_TOKEN= DIAG_FAIL=1; do
  if job "$seatrials" CI_JOB_STATUS=failed "$refusal" -- "$after"; then
    ok "test's after_script exits 0 when the job failed and $refusal"
  else
    fail "test's after_script, failed and $refusal, exits non-zero: $(cat "$work/out")"
  fi
done
grep -q 'kube: no credentials for the cluster' <(job "$seatrials" CI_JOB_STATUS=failed GKE_REFUSE=1 -- "$after"; cat "$work/out") &&
  ok "test's after_script says why when the cluster refuses it" || fail "test's after_script, refused: $(cat "$work/out")"

[ "$failed" = 0 ] && echo "lib tests passed" || { echo "lib tests failed"; exit 1; }
