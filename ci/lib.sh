# Copyright (c) 2026 Jody Scott
# SPDX-License-Identifier: Apache-2.0
#
# Sourced by the deploy pipeline's jobs (ci/deploy.gitlab-ci.yml), each run
# from the checkout of this repository at the commit being deployed. Every
# credential comes from the GitLab project's protected variables or the job's
# own OIDC token, lives in the job's temporary directory and goes with the job
# (the deploy runner's VMs are used once). Nothing here prints one; never run
# these jobs with `set -x`.
set -euo pipefail
fleet=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
ci_tmp=$(mktemp -d)
export PATH="$fleet/bin:$PATH"

# ci_github: git reaches https://github.com with no credential. What the tools
# and images jobs fetch there (tacplus, operator, launcher and every service
# repository in fleet.lock) is public; this repository, the only private one,
# is fetched before any job's script, with a token only that fetch held
# (.github-reader in ci/deploy.gitlab-ci.yml, #29). No GitHub token is stored.
ci_github() {
  export GIT_CONFIG_COUNT=1
  export GIT_CONFIG_KEY_0=credential.https://github.com.helper GIT_CONFIG_VALUE_0=
  # tacplus sends CI_JOB_TOKEN to every https host it fetches from, github.com
  # included, where the clone then fails (#14).
  unset CI_JOB_TOKEN
}

# ci_gcp: gcloud as the deploy service account, through GitLab OIDC and
# Workload Identity Federation: the job's ID token (id_tokens GCP_ID_TOKEN) is
# exchanged for a short-lived Google token. No key file exists anywhere.
ci_gcp() {
  : "${GCP_ID_TOKEN:?the job has no id_tokens GCP_ID_TOKEN}"
  : "${GCP_WIF_PROVIDER:?the GitLab project variable GCP_WIF_PROVIDER is not set (docs/deploy-pipeline.md)}"
  : "${GCP_DEPLOY_SA:?GCP_DEPLOY_SA is not set}"
  export CLOUDSDK_CONFIG=$ci_tmp/gcloud CLOUDSDK_CORE_DISABLE_PROMPTS=1
  ( umask 077
    printf '%s' "$GCP_ID_TOKEN" > "$ci_tmp/oidc-token"
    gcloud iam workload-identity-pools create-cred-config "$GCP_WIF_PROVIDER" \
      --service-account="$GCP_DEPLOY_SA" --credential-source-file="$ci_tmp/oidc-token" \
      --output-file="$ci_tmp/gcp-federation.json" >/dev/null )
  gcloud auth login --cred-file="$ci_tmp/gcp-federation.json" --quiet >/dev/null
  # The same credential for what reads Application Default Credentials (lego's Cloud DNS, ci/cert.sh).
  export GOOGLE_APPLICATION_CREDENTIALS=$ci_tmp/gcp-federation.json
  gcloud config set project "${GCP_PROJECT:-tacplus-dev}" >/dev/null 2>&1
  echo "gcp: $(gcloud config get account 2>/dev/null) through workload identity federation"
}

# ci_entra: the pipeline app exchanges its GitLab ID token for a Graph token.
# deploy/entra-federation.sh reads the bearer header from ENTRA_TOKEN_FILE.
# Until the account owner registers the pipeline app, the job skips (4).
ci_entra() {
  local config=$fleet/deploy/entra-federation.yaml client_id login tenant token detail
  local assertion=$ci_tmp/entra-oidc-token response=$ci_tmp/entra-response header=$ci_tmp/entra-graph-header
  client_id=$(yq -r '.pipeline_client_id // ""' "$config") || return 2
  if [ -z "$client_id" ]; then
    echo "entra: no pipeline app yet (docs/deploy-pipeline.md, The Microsoft federated credential, by the pipeline): skipped"
    return 4
  fi
  : "${ENTRA_ID_TOKEN:?the job has no id_tokens ENTRA_ID_TOKEN}"
  login=$(yq -er '.login | select(. != null and . != "")' "$config") || return 2
  tenant=$(yq -er '.tenant | select(. != null and . != "")' "$config") || return 2
  ( umask 077; printf '%s' "$ENTRA_ID_TOKEN" > "$assertion" ) || return 1
  ( umask 077
    curl -q -sS -m 20 "${login%/}/$tenant/oauth2/v2.0/token" \
      -d grant_type=client_credentials --data-urlencode "client_id=$client_id" \
      --data-urlencode scope=https://graph.microsoft.com/.default \
      -d client_assertion_type=urn:ietf:params:oauth:client-assertion-type:jwt-bearer \
      --data-urlencode "client_assertion@$assertion" > "$response" ) || return 3
  if ! token=$(jq -er '.access_token | strings | select(length > 0 and (test("\\s") | not))' "$response" 2>/dev/null) || [ -z "$token" ]; then
    detail=$(jq -er '[.error, .error_description] | map(strings | split("\n")[0] | split("\r")[0]) | join(": ")' \
      "$response" 2>/dev/null) || detail=
    detail=${detail:-no access_token or error details in the response}
    printf "entra: Entra refused the pipeline's sign-in: %s\n" "${detail//"$ENTRA_ID_TOKEN"/[redacted]}" >&2
    rm -f "$response"
    return 1
  fi
  ( umask 077; printf 'Authorization: Bearer %s\n' "$token" > "$header" ) || return 1
  rm -f "$response" || return 1
  export ENTRA_TOKEN_FILE=$header
  echo "entra: signed in to Graph as $client_id through GitLab OIDC"
}

# Resolve the Secret Manager inputs once in the certificate job.
# Pass only version references. A changed project or secret must not silently
# reuse a version number from a different resource.
ci_pin_inputs() {
  local kind secret version project=${GCP_PROJECT:?}
  for kind in CRYPTO CA GOOGLE TEST_IDP; do
    case $kind in
      GOOGLE) secret=google-signin-seatrials ;;
      TEST_IDP) secret=test-idp-seeds ;;
      *) secret=FLEET_${kind}_SECRET; secret=${!secret:?} ;;
    esac
    version=$(gcloud secrets versions list "$secret" --project="$project" --filter=state=ENABLED \
      --sort-by=~createTime --limit=1 --format='value(name)' 2>/dev/null) ||
      { echo "refused: cannot list $kind versions" >&2; return 1; }
    version=${version##*/}
    [[ $version =~ ^[1-9][0-9]*$ && $project =~ ^[a-zA-Z0-9-]+$ && $secret =~ ^[a-zA-Z0-9_-]+$ ]] ||
      { echo "refused: no usable $kind version" >&2; return 1; }
    printf 'FLEET_%s_REF=projects/%s/secrets/%s/versions/%s\n' "$kind" "$project" "$secret" "$version" || return 1
  done
}

ci_pinned_version() {
  local secret=$1 ref=$2 version=${2##*/}
  [[ $version =~ ^[1-9][0-9]*$ && $ref == "projects/${GCP_PROJECT:?}/secrets/$secret/versions/$version" ]] ||
    { echo "refused: missing or invalid pinned $secret version" >&2; return 1; }
  printf '%s' "$version"
}

# Stage the logical cluster ID, and an established kernel installation's
# binding, only in this job's bootstrap. The binding is the installer's marker
# in the cluster (deploy/kernel-installation.sh, #157), so ci_kube comes first;
# with no installation the source stays unbound, as the fresh installer needs
# it. diff and apply each read the marker: one that changed in between is
# another document, which apply refuses by its digest. Preserve the public
# source for cleanup even if validation fails.
ci_uniconfig() {
  local kernel=$fleet/deploy/bootstrap/services/kernel.yaml ns binding edit='.cluster_id = load_str(strenv(FLEET_CLUSTER_ID_FILE))'
  if [ "$1" = apply ]; then
    [[ ${RENDER_DIGEST:-} =~ ^sha256:[0-9a-f]{64}$ && ${UNI_CONFIG_DIGEST:-} =~ ^sha256:[0-9a-f]{64}$ ]] ||
      { echo "refused: apply requires RENDER_DIGEST and UNI_CONFIG_DIGEST from diff" >&2; return 1; }
  fi
  [ -f "${FLEET_CLUSTER_ID_FILE:-}" ] && [ -s "$FLEET_CLUSTER_ID_FILE" ] ||
    { echo "refused: missing or invalid services.kernel.cluster_id" >&2; return 1; }
  # The checkout cannot attest the installer's binding to the replacement or fresh PV.
  yq --yaml-fix-merge-anchor-to-spec -o=json 'explode(.)' "$kernel" 2>/dev/null |
    jq -es 'length == 1 and (.[0] | type == "object" and (has("installation") | not))' >/dev/null 2>&1 ||
    { echo "refused: unexpected services.kernel.installation or invalid Kernel source" >&2; return 1; }
  ns=$("$fleet/deploy/namespaces.sh" platform) && binding=$("$fleet/deploy/kernel-installation.sh" binding "$ns") || return 1
  [ -z "$binding" ] || edit+=' | .installation = env(KERNEL_BINDING)'
  ( umask 077
    KERNEL_BINDING=$binding yq "$edit" "$kernel" > "$ci_tmp/kernel.yaml" 2>/dev/null
  ) || { echo "refused: cannot stage services.kernel" >&2; return 1; }
  mv "$kernel" "$ci_tmp/public-kernel.yaml" && mv "$ci_tmp/kernel.yaml" "$kernel" || return 1
  SCHEMATIC_OPERATOR_DIR="$fleet/deploy/bootstrap" "$fleet/deploy/uniconfig.sh" inputs || return 1
  source "$fleet/deploy/provider-inputs.sh" || return 1
  unset provider_secrets
  provider_secrets=$(
    ci_test_idp_seeds pinned >/dev/null && ci_google_signin && provider_inputs
  ) || { echo "refused: cannot assemble provider inputs" >&2; return 1; }
}

# The two writers each truncate their output. Publish only their public digests.
ci_diff() {
  UNI_OAUTH_PROVIDER_CLIENT_SECRETS_JSON="$provider_secrets" \
    RENDER_DIGEST_OUT="$ci_tmp/render.env" UNI_CONFIG_DIGEST_OUT="$ci_tmp/uni.env" "$fleet/deploy/diff.sh" || return 1
  grep -Ex 'RENDER_DIGEST=sha256:[0-9a-f]{64}' "$ci_tmp/render.env" > "$CI_PROJECT_DIR/render.env" || return 1
  grep -Ex 'UNI_CONFIG_DIGEST=sha256:[0-9a-f]{64}' "$ci_tmp/uni.env" >> "$CI_PROJECT_DIR/render.env"
}

# ci_kube: kubectl on the cluster seatrials deploys to (CLUSTER in ZONE: dev,
# in tacplus-dev), as the deploy service account. Every job calls it in an &&
# list, where errexit is off, so it returns on its own failures: no credentials
# for the cluster (gcloud's error), or no current context (#31).
ci_kube() {
  local cluster=${CLUSTER:-dev} zone=${ZONE:-us-central1-a} context
  gcloud components install kubectl gke-gcloud-auth-plugin --quiet >/dev/null 2>&1 || true
  export KUBECONFIG=$ci_tmp/kubeconfig USE_GKE_GCLOUD_AUTH_PLUGIN=True
  gcloud container clusters get-credentials "$cluster" --zone "$zone" \
      --project "${GCP_PROJECT:-tacplus-dev}" >/dev/null 2>"$ci_tmp/kube-err" ||
    { echo "kube: no credentials for the cluster $cluster ($zone) as $(gcloud config get account 2>/dev/null): $(grep -m1 '^ERROR' "$ci_tmp/kube-err" || head -c 300 "$ci_tmp/kube-err")" >&2
      return 1; }
  context=$(kubectl config current-context 2>/dev/null) && [ -n "$context" ] ||
    { echo "kube: no current context after get-credentials for the cluster $cluster ($zone)" >&2; return 1; }
  echo "kube: $context"
}

# ci_test_idp_seeds [optional|pinned]: the test IdP's seeds, TEST_IDP_SEED and
# TEST_IDP_CLIENT_SEED (test-idp/README.md), into the environment, after ci_gcp:
# the latest version of the Secret Manager secret test-idp-seeds in tacplus-dev
# (tacplus-dev/cloud#32), two lines NAME=value. Seeds already in the
# environment are kept only for unpinned jobs. No version yet (NOT_FOUND) is a test IdP not set up:
# neither is set, and the test-idp job's apply.sh stores the first. A refusal or
# a version without both seeds fails unless explicitly optional. Deployment
# jobs require the pinned version even when environment seeds already exist.
ci_test_idp_seeds() {
  local secret=test-idp-seeds file=$ci_tmp/test-idp-seeds seed client
  local version=latest
  if [ "${1:-}" = pinned ]; then
    version=$(ci_pinned_version "$secret" "${FLEET_TEST_IDP_REF:-}") || return 1
  else
    [ -z "${TEST_IDP_SEED:-}" ] || [ -z "${TEST_IDP_CLIENT_SEED:-}" ] || return 0
  fi
  if ! ( umask 077
         gcloud secrets versions access "$version" --secret="$secret" --project="${GCP_PROJECT:-tacplus-dev}" \
           --out-file="$file" 2>"$ci_tmp/seeds-err" ); then
    rm -f "$file"
    [ "${1:-}" != pinned ] || { echo "refused: cannot read pinned test IdP seeds" >&2; return 1; }
    if grep -q NOT_FOUND "$ci_tmp/seeds-err"; then
      echo "test idp: the secret $secret has no seeds yet (the test-idp job stores them)"
      return 0
    fi
    echo "test idp: cannot read the secret $secret as $(gcloud config get account 2>/dev/null): $(grep -m1 '^ERROR' "$ci_tmp/seeds-err" || head -c 300 "$ci_tmp/seeds-err")" >&2
    [ "${1:-}" = optional ] && return 0 || return 1
  fi
  seed=$(sed -n 's/^TEST_IDP_SEED=//p' "$file") client=$(sed -n 's/^TEST_IDP_CLIENT_SEED=//p' "$file")
  rm -f "$file"
  if [ -z "$seed" ] || [ -z "$client" ]; then
    echo "test idp: the latest version of the secret $secret is not two lines TEST_IDP_SEED=... and TEST_IDP_CLIENT_SEED=..." >&2
    [ "${1:-}" = optional ] && return 0 || return 1
  fi
  export TEST_IDP_SEED=$seed TEST_IDP_CLIENT_SEED=$client
  echo "test idp: the seeds from the secret $secret"
}

# Read only the version selected by cert. Never fall back to cluster state.
ci_google_signin() {
  local secret=google-signin-seatrials file=$ci_tmp/google-signin version
  version=$(ci_pinned_version "$secret" "${FLEET_GOOGLE_REF:-}") || return 1
  ( umask 077
    gcloud secrets versions access "$version" --secret="$secret" --project="$GCP_PROJECT" \
      --out-file="$file" 2>"$ci_tmp/google-err" ) ||
    { echo "refused: cannot read pinned Google sign-in input" >&2; return 1; }
  export GOOGLE_SIGNIN_FILE=$file
}

# ci_test_idp_set_up: whether the test IdP has its seeds (ci_test_idp_seeds),
# which the manual test-idp job generates on its first run. Without them it is
# not set up yet (a dry run before that apply), and this says so (#31).
ci_test_idp_set_up() {
  [ -n "${TEST_IDP_SEED:-}" ] && return 0
  echo "skip: the test IdP is not set up yet (no seeds in the secret test-idp-seeds); run the manual test-idp job first (test-idp/README.md)"
  return 1
}

# ci_no_gitlab_key_material: fails, naming it, when the job holds a GitLab
# variable that held the fleet's key material, or the bot user's token that
# wrote them (#17): FLEET_CRYPTO_YAML (and its parts _2 and on), FLEET_CA_PEM,
# FLEET_INIT_TOKEN. The key material is in Secret Manager since #44, and no
# GitLab variable holds it: the hub deletes them. Never prints a value.
ci_no_gitlab_key_material() {
  local v
  for v in $(compgen -e); do
    case $v in FLEET_CRYPTO_YAML|FLEET_CRYPTO_YAML_[0-9]*|FLEET_CA_PEM|FLEET_INIT_TOKEN)
      echo "the job holds the GitLab variable $v: delete it from the project, nothing reads it; the fleet's key material is in Secret Manager (docs/deploy-pipeline.md)" >&2
      return 1 ;;
    esac
  done
}

# ci_crypto: the fleet's key material into deploy/bootstrap, where
# schematic-operator reads it, after ci_gcp. The pipeline passes pinned for the Secret
# Manager secrets FLEET_CRYPTO_SECRET (crypto.yaml) and FLEET_CA_SECRET (ca.pem)
# in GCP_PROJECT, which the init-secrets job adds (#44, deploy/init-secrets.sh).
# Both paths are in .gitignore and in no job's artifacts. With `root` (the
# client-steps and test jobs, #77, #88) it places the root credential instead, and only it:
# the latest version of FLEET_ROOT_CRED_SECRET (root.cred.json, which
# init-secrets makes), as root.cred.json in the job's own SEATRIALS_HOME, where
# bin/seatrials reads it. Every job calls it in an && list, so it returns on its
# own failures: no version yet (run init-secrets), or a refusal, with Secret
# Manager's error.
# ci_crypto admins: after root, place each tenant admin in the same home.
ci_crypto() {
  local secret file dir=$fleet/deploy/bootstrap secrets tenants t ref version=latest
  ci_no_gitlab_key_material || return 1
  secrets=("${FLEET_CRYPTO_SECRET:-fleet-crypto-seatrials}:crypto.yaml" "${FLEET_CA_SECRET:-fleet-ca-seatrials}:ca.pem")
  if [ "${1:-}" = root ]; then
    export SEATRIALS_HOME=$ci_tmp/seatrials
    dir=$SEATRIALS_HOME secrets=("${FLEET_ROOT_CRED_SECRET:-fleet-root-cred-seatrials}:root.cred.json")
    ( umask 077; mkdir -p "$dir" )
  elif [ "${1:-}" = admins ]; then
    [ -n "${SEATRIALS_HOME:-}" ] || { echo "crypto: ci_crypto root must set SEATRIALS_HOME first" >&2; return 1; }
    tenants=$(yq -er '.tenants[]' "$dir/operator.yaml") || return 1
    dir=$SEATRIALS_HOME secrets=()
    while IFS= read -r t; do
      secrets+=("${FLEET_ADMIN_CRED_SECRET_PREFIX:-fleet-admin-cred}-$t-seatrials:admin-$t.cred.json")
    done <<<"$tenants"
  fi
  for secret in "${secrets[@]}"; do
    file=${secret#*:} secret=${secret%%:*}
    if [ "${1:-}" = pinned ]; then
      if [ "$file" = crypto.yaml ]; then ref=${FLEET_CRYPTO_REF:-}; else ref=${FLEET_CA_REF:-}; fi
      version=$(ci_pinned_version "$secret" "$ref") || return 1
    fi
    if ! ( umask 077
           if [ "${1:-}" = admins ]; then rm -f "$dir/$file" || exit 1; fi
           gcloud secrets versions access "$version" --secret="$secret" --project="${GCP_PROJECT:-tacplus-dev}" \
             --out-file="$dir/$file" 2>"$ci_tmp/crypto-err" ); then
      rm -f "$dir/$file"
      if grep -q NOT_FOUND "$ci_tmp/crypto-err"; then
        echo "crypto: the secret $secret has no version yet: run the manual init-secrets job, then this pipeline again (docs/deploy-pipeline.md)" >&2
      else
        echo "crypto: cannot read the secret $secret as $(gcloud config get account 2>/dev/null): $(grep -m1 '^ERROR' "$ci_tmp/crypto-err" || head -c 300 "$ci_tmp/crypto-err")" >&2
      fi
      return 1
    fi
  done
  if [ "${1:-}" = root ]; then
    echo "crypto: the fleet's root credential from the secret ${FLEET_ROOT_CRED_SECRET:-fleet-root-cred-seatrials}"
  elif [ "${1:-}" = admins ]; then
    echo "crypto: the tenant admin credentials from Secret Manager"
  else
    echo "crypto: the fleet's key material from the secrets ${FLEET_CRYPTO_SECRET:-fleet-crypto-seatrials} and ${FLEET_CA_SECRET:-fleet-ca-seatrials}"
  fi
}

# ci_cert: the fleet's public certificate into crypto.yaml, after ci_crypto and
# ci_gcp: the version the cert job passed on (CERT_SECRET and CERT_VERSION, its
# dotenv), never latest, so generate, diff and apply render the same one
# (ci/cert-install.sh, #35). Every job calls it in an && list, so it returns on
# its own failures.
ci_cert() {
  [ -n "${CERT_VERSION:-}" ] && [ -n "${CERT_SECRET:-}" ] ||
    { echo "cert: no CERT_SECRET and CERT_VERSION: the cert job passes them on (ci/cert.sh); this job needs it" >&2; return 1; }
  ( umask 077
    gcloud secrets versions access "$CERT_VERSION" --secret="$CERT_SECRET" --project="${CERT_PROJECT:-${GCP_PROJECT:-}}" \
      --out-file="$ci_tmp/cert.pem" 2>"$ci_tmp/cert-err" ) ||
    { echo "cert: cannot read version $CERT_VERSION of the secret $CERT_SECRET: $(grep -m1 '^ERROR' "$ci_tmp/cert-err" || head -c 300 "$ci_tmp/cert-err")" >&2
      return 1; }
  "$fleet/ci/cert-install.sh" "$ci_tmp/cert.pem" "$fleet/deploy/bootstrap/crypto.yaml" || return 1
  rm -f "$ci_tmp/cert.pem"
  echo "cert: the secret $CERT_SECRET, version $CERT_VERSION, is the gateway's certificate"
}

# ci_heads: in the heads run (FLEET_HEADS=1, #112), the heads the tools job resolved and locked are this
# checkout's (ci/heads.sh apply: images/pins.yaml, releases.yaml, fleet.lock, build/proto); otherwise nothing.
ci_heads() {
  [ "${FLEET_HEADS:-}" = 1 ] || return 0
  "$fleet/ci/heads.sh" apply
}

# ci_cleanup: removes what the job put in place (after_script; the VM goes too).
ci_cleanup() {
  if [ -f "$ci_tmp/public-kernel.yaml" ]; then
    mv "$ci_tmp/public-kernel.yaml" "$fleet/deploy/bootstrap/services/kernel.yaml"
  fi
  rm -rf "$ci_tmp" "$fleet/deploy/bootstrap/crypto.yaml" "$fleet/deploy/bootstrap/ca.pem" \
    "$fleet/deploy/bootstrap/configs" "$fleet/charts"
}
trap ci_cleanup EXIT
