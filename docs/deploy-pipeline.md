# The seatrials deploy pipeline

Deployments of seatrials, and their tests, run from GitLab, and GitLab holds the secrets. Nothing is
deployed from a laptop or held on one (Jody, 2026-10-29; #17; tacplus-dev/roadmap
`decisions/ci-on-gitlab-2026-10-27.md`, addendum 2026-10-29).

- **Where it runs:** the private GitLab project
  [tacplus-dev/fleet-seatrials](https://gitlab.com/tacplus-dev/fleet-seatrials), on a runner used only for
  deploys.
- **What it runs:** this repository. The project's `.gitlab-ci.yml` is
  [`ci/gitlab-project.gitlab-ci.yml`](../ci/gitlab-project.gitlab-ci.yml), copied in as is. Its `fleet-plan`
  job resolves the commit to deploy and fetches [`ci/deploy.gitlab-ci.yml`](../ci/deploy.gitlab-ci.yml) at
  that commit. `fleet-deploy` then runs that file as a child pipeline, and every job of it checks this
  repository out at the same commit.

## Stages

| Stage | Job | What it does |
| --- | --- | --- |
| tools | `tools` | Builds `bin/`: tacplus at `images/pins.yaml`'s `tacplus_commit`, `schematic-operator` and the fresh installer `fresh-install` (`deploy/build-operator.sh`), the client `seatrials` (`client/`), yq, opa, gitleaks, the security job's scanners and `lego` ([`ci/tools.sh`](../ci/tools.sh)). `bin/` is the pipeline's only artifact, and it holds no secret. |
| checks | `checks` | Runs the script tests ([`ci/checks.sh`](../ci/checks.sh)) and the secrets scan ([`ci/secrets.sh`](../ci/secrets.sh)): gitleaks over the history and the tree at HEAD. |
| checks | `security` | [`ci/security.sh`](../ci/security.sh): OSV-Scanner, govulncheck on the pinned binaries, gitleaks on the history and the tree, Trivy on the CI image and the images this repository deploys ([below](#the-security-job)). It fails only on what ships; CI tooling's findings are reported, never failing (#72). `images` and `generate` wait for it, so nothing is built or applied until it passes. Its JSON report, `security/report.json`, is its artifact, failed or not. |
| releases | `releases` | [`ci/releases.sh plan`](../ci/releases.sh), as the deploy account: reads every service's main release record, `release-<repo>/main/record`, and checks it against the set deployed ([below](#dev-rolls-to-each-green-main-release-never-back)). A record it can't read, a malformed one, one older than what is deployed, or one built with another tacplus than tacplus's own main release fails it. `generate` waits for it, so dev stays where it is. |
| cert | `cert` | [`ci/cert.sh`](../ci/cert.sh): the pipeline owns the certificate ([below](#the-certificate)). It checks the current version of the secret `tls-seatrials` and has `lego` obtain or renew it by ACME DNS-01 when it is missing, expired or due, as a new version. It hands the secret and version to every job that renders. |
| images | `images` | Runs `WAIT=1 images/build.sh changed` on Cloud Build and waits for every build it submitted. The job fails if any build fails, and prints the last 80 lines of each failed build's log, each line prefixed `<service>| ` (#67), read from the build bucket. Each image is built for `images/pins.yaml`'s `platforms` (`[arm64]`). When it builds a new build image (`ci/tacplus-build`: tacplus's build image of the fleet's line, with the fleet's `tacplus` and the launcher built in it from `images/pins.yaml`'s commits; tacplus has published no tacplus image since 2.4, #65), it also builds the first service of each language (Go, Rust, Java) in it, changed or not, so a build image that can't build one fails this job (#56). The build image's steps run as its unprivileged user `build`, and each service build's first step gives it `/workspace` and `$HOME`. It builds the fleet's operator image too, `schematic/operator`, which `apply` runs ([below](#apply-goes-through-the-operator)). |
| generate | `generate` | Runs `schematic-operator generate` with `deploy/bootstrap/crypto.yaml` and `ca.pem` taken from the Secret Manager secrets `fleet-crypto-seatrials` and `fleet-ca-seatrials`, and the certificate version `cert` passed on installed as the gateway's, then the routing check: `deploy/checks.sh opa` (`opa eval`) on the rendered `tenants/namespace.rego`. Each tenant's claim matcher must route to that tenant, and a different claim value to none. |
| diff | `diff` | [`deploy/diff.sh`](../deploy/diff.sh): `kubectl diff` of the render (`schematic-operator apply --dry-run`) against seatrials, of the objects outside the tenant namespaces: those in `tac-seatrials-<tid>` are deploymentproxy's, where the deploy account cannot read, so it names them instead (#75). It shows object **names** only and passes two digests to `apply` ([below](#the-render-diff-showed-is-the-one-applied)). |
| apply | `apply` | **Automatic** once `diff` succeeds, in the protected environment `seatrials` ([below](#apply-is-automatic-seatrials-isnt-production)). Refuses a fleet that has not been installed ([below](#the-fresh-install)) and a set older than the one deployed (`ci/releases.sh guard`), repeats `diff` with the same certificate version and checks both digests before volume repair, then runs `deploy/apply.sh` and records the deployed set with `ci/releases.sh record`. |
| apply | `install-source` | Manual, after `diff`, environment `seatrials`: hands the fresh installer the document `diff` recorded, as the Secret `uni-config-install` ([`deploy/install-source.sh`](../deploy/install-source.sh); [below](#the-fresh-install)). |
| apply | `repair-kernel` | Manual, after `diff`, environment `seatrials`: replaces an installed kernel image that cannot start with the approved one ([`deploy/repair-kernel.sh`](../deploy/repair-kernel.sh); [below](#repairing-a-failed-kernel-image)). It refuses unless the commit approves the repair, and while it does, `apply` refuses. |
| apply | `entra-federation` | Manual, environment `seatrials`. Once the pipeline app is registered, manages the federated credential for Microsoft sign-in. [Account setup and rollback](#the-microsoft-federated-credential-by-the-pipeline). |
| generate | `init-secrets` | Manual, in the protected environment `init-secrets`. A deployment's first run: generates the fleet's crypto file and CA and adds a version to `fleet-crypto-seatrials` and `fleet-ca-seatrials` in Secret Manager, and the root credential into `fleet-root-cred-seatrials`, printing its public pair, as `seatrials-init-secrets` through WIF ([below](#generated-secrets-the-init-secrets-job)). |
| apply | `test-idp` | Manual, in the protected environment `test-idp`: the test IdP's seeds (the first time), its certificate, and Keycloak with its realms on the `dev` cluster ([`test-idp/apply.sh`](../test-idp/apply.sh); [below](#the-test-idp)). |
| test | `test-idp-signin` | The same apply first (main's realms; the certificate renewed when due), then [`test-idp/signin.sh`](../test-idp/signin.sh): each realm's discovery and every test user's claim shape. `ada@alpha.test` (google) and `bo@beta.test` (microsoft) sign in at tacplus.dev and get a kernel session once a `test` job has written [both tenants' settings](#a-tenants-sign-in-settings-139); `cy@personal.test` (apple) and the removed user, whom no tenant claims, sign in there and are refused one (#87). The removed user is then refused by the IdP. Until the `test-idp` job has set the test IdP up (the environment `test-idp` has no `TEST_IDP_SEED`), it skips, saying so, without asking GCP or the cluster for anything. |
| test | `client-steps` | Manual, after `apply`, environment `seatrials`: the README's first-time client steps as the root credential (`ci_crypto root`, as `seatrials-deploy`), [`deploy/client-steps.sh`](../deploy/client-steps.sh): each tenant made once, a fresh pipeline pair `ci-<tenant>` in place of its earlier one, and a ping that tenant's instance serves ([below](#the-root-credential-and-the-client-steps)). |
| test | `test` | After `apply`, the job first sets [each tenant's sign-in settings](#a-tenants-sign-in-settings-139) in kernel ([`deploy/tenant-settings.sh`](../deploy/tenant-settings.sh)), then runs the functional end-to-end suite, [`deploy/e2e.sh`](../deploy/e2e.sh) on [`deploy/e2e.yaml`](../deploy/e2e.yaml) ([below](#the-functional-suite)). Each item is a named test that passes, fails, or waits on the open issues it names. The report is the job's JUnit test report. When the job fails, its `after_script` prints the fleet's pods at the end of its log ([`deploy/diagnose.sh`](../deploy/diagnose.sh), #140), signed in again as `seatrials-deploy` (`ci_gcp`, `ci_kube`), read-only and never changing the job's verdict: for each namespace of `deploy/namespaces.sh`, its ReplicaSets and pods (`kubectl get rs,pods -o wide`) and its last 30 events; for each pod not Ready, and for each Ready pod one of whose containers ended a run within the last hour (a service the launcher kills and restarts every few minutes is Ready between the kills), `kubectl describe pod` with every `Environment` and `Environment Variables from` value printed `<redacted>` (the names kept), and the last 80 lines of each container's log, the current run's and the previous one's. After the namespaces, a section `sign-in` shows why a sign-in was refused: the last 20 lines, of the last 5000, of kernel-0's log that hold `Refused a sign-in` or `refused the session`, and of oauth0's that hold `kernel refused the session`. It filters the log text only, with any JWT-shaped or 40-character opaque value printed `<redacted>`. A namespace the deploy account may not read is named, with kubectl's refusal. It never reads a Secret, a ConfigMap or a pod's YAML or JSON into the log, and reads no key material. |

Every pipeline deploys: tools, checks, releases, cert, images, generate, diff, then `apply` and `test`, and `test-idp-signin` once the test IdP is set up. A `diff` that fails stops it before `apply`. A daily schedule runs the same pipeline ([below](#the-daily-schedule)), and a second one runs it on every component's head ([the heads run](#the-heads-run), with its own job `heads-report`).

### The security job

This pipeline applies with seatrials' deploy secrets, and tacplus-dev/build's checks never reach it, so it
runs tacplus-dev/looper#49's floor itself (#36; tacplus-dev/roadmap
`suggestions/2026-11-04-the-deterministic-security-checks-in-the-pipelines-that-apply-infrastructure.md`):

- **OSV-Scanner** on the tree's dependency manifests and lock files (`client/go.mod`), at the deployed commit;
- **`govulncheck -mode=binary`** on every pinned tool binary in `bin/`: tacplus, schematic-operator, yq, opa,
  gitleaks, lego, and the scanners themselves;
- **gitleaks** on the whole history and on the tree (the job fetches the history: `FLEET_FETCH_HISTORY=1`);
- **Trivy** on the CI image the jobs run in, every `image:` of `ci/*.gitlab-ci.yml`, for the runner's platform, and
  on the images this repository deploys itself (#41): every container of `test-idp/*.yaml`, today the test IdP's
  Keycloak and haproxy, for the architecture its pod's `nodeSelector` picks (arm64), reported so a vulnerable pin
  is seen before `test-idp` applies it (test tooling, never failing: #116); and the operator chart's init container, `images/pins.yaml`'s `operator_init_image`, for
  the fleet's `platforms` (#76).

The tools are pinned in [`ci/tools.sh`](../ci/tools.sh), each by module version and module hash, and all built
with one pinned Go toolchain, not the CI image's go: the standard library is in every binary, and a fixed
vulnerability in it fails the job (#49: GO-2026-6859, fixed in go1.27.4; GO-2026-7038, -7049 and -7051, fixed in go1.27.5). Each binary is refused unless it reports
that toolchain. lego is built from source as its release builds it, because its release binary's standard library
had that vulnerability. opa, gitleaks, osv-scanner and Trivy are built
from source, each in a module of its own that raises a dependency with a fixed vulnerability its release doesn't
take yet (klauspost/compress, andybalholm/brotli, ulikunitz/xz; #40), each pinned by version and module hash too. **It fails only on what ships** (#72;
tacplus-dev/looper#225, tacplus-dev/roadmap `decisions/security-gates-ship-only-2026-11-23.md`): each finding has a
`scope`, set by the scan that found it. `shipped` is OSV-Scanner on the tree, gitleaks, and Trivy on the image
this repository ships into the fleet, the operator's init image (an image that is tooling too is shipped); `tooling`
is govulncheck on `bin/`, Trivy on the CI images, and Trivy on the test IdP's images (#116: the test IdP is test
tooling, not part of what tacplus-dev releases; `decisions/release-cycle-2026-12-01.md` rule 7), listed in the
report and in the summary's "Tooling (reported, never failing)" section, never failing; the nightly scan files an
issue for each. It fails on any shipped secret, and on any shipped HIGH or CRITICAL finding with a fixed version, unless an
unexpired entry of [`security-exceptions.yaml`](../security-exceptions.yaml) accepts it, by its id or an alias (an
entry accepts a tooling finding too). It also fails on a tool that cannot run, on a tooling target too, except Trivy
on a tooling image (a CI image, the test IdP's): a scan of it that errors out (the CI image is large, and Trivy has
20 minutes for an image) is reported in the summary, the report's `reported` and the verdict, and the job still
passes (#79); a shipped image that cannot be scanned still fails. Every exception requires `id`, `reason`,
`decided_by` and `expires` (YYYY-MM-DD). An optional `where` restricts the ID and its aliases to an exact
location. For OSV findings this is the manifest path. The job rejects wildcards, expired entries and unknown fields. Its tests are
[`ci/security_test.sh`](../ci/security_test.sh), run by `checks`: a planted secret fails, an expired exception
fails, a clean tree passes, a finding in the operator's init image or a lock file fails, one in a pinned binary, the
CI image or the test IdP's images is reported and passes, and a Trivy error on the CI image or the test IdP's passes,
naming it, where on the operator's init image it fails.

It runs on every pipeline here, a scheduled one included. Pushes and pull requests happen on GitHub, so the
same job runs there too, on every push to main, every pull request and nightly
([`.github/workflows/security.yml`](../.github/workflows/security.yml)).
The CI image alone fills most of a GitHub runner's free disk, so that job runs on the runner's host: it
deletes the runner's preinstalled toolsets, then runs `ci/tools.sh` and `ci/security.sh` with `docker run` in
the image, and `ci/tools.sh` empties Go's build and module caches after each tool it builds (#37,
[`ci/workflows_test.sh`](../ci/workflows_test.sh)).

**A new shipped finding** fails every pipeline until it is fixed or accepted; a tooling one is fixed by moving
its pin or the CI image. Fix it if this repository can: bump the
pin or the dependency (for a tool, a fixed dependency version in `ci/tools.sh`'s `go_build_fixed`). Otherwise add an entry with the reason it is acceptable here, who decided, and an expiry
30 days out. Run it locally after `ci/tools.sh`: `PATH=$PWD/bin:$PATH ci/security.sh` (needs the network).

### Apply is automatic: seatrials isn't production

`apply` starts by itself on `main` once `diff` succeeds, with nobody's approval. Only production waits for Jody,
and seatrials isn't production (Jody, 2026-11-02; tacplus-dev/roadmap
`decisions/deterministic-deployments-2026-11-02.md`, addendum; #34). A production fleet keeps a manual apply
that only Jody plays: [tacplus-dev/roadmap `PRODUCTION.md`](https://github.com/tacplus-dev/roadmap/blob/main/PRODUCTION.md).

Six jobs run manually and independently of fleet approval.

- `entra-federation` manages oauth's federated credential on the Microsoft sign-in app.
- `test-idp`: the test IdP's one-time setup. It generates and stores its seeds, so it runs on purpose.
- `init-secrets` generates the deployment's key material and root credential.
- `client-steps` sets up the tenants and their client credentials after apply.
- `install-source` hands the fresh installer its source document. It deploys nothing.
- `repair-kernel` replaces a kernel image that cannot start, with an approval of its own.

[`ci/pipeline_test.sh`](../ci/pipeline_test.sh), run by `checks`, renders the pipeline as GitLab does (anchors
expanded, `default` and `extends` merged). It checks that `apply` isn't manual on `main` and fails the
pipeline when it fails, and that these six are the only manual jobs.

### The render diff showed is the one applied

**Before enabling deployment**, supply `FLEET_CLUSTER_ID_FILE` as a protected GitLab file variable
scoped to the deployment environment. Give it the permanent logical cluster ID as plain text without
a trailing newline. In each fresh checkout, [`ci_uniconfig`](../ci/lib.sh) stages it as `cluster_id`
in `deploy/bootstrap/services/kernel.yaml` for `diff` and `apply`. Job cleanup restores the public file.
The operator reads the typed field. No pod receives this variable.

The logical cluster ID does not establish storage ownership. Every job that stages it refuses a
`services.kernel.installation` binding in the checkout: only the installer, which
verifies the claim and volume, supplies one ([below](#the-fresh-install)). In an installed fleet
`ci_uniconfig` reads its `installation_id` and `volume_id` from the marker the installer left, the ConfigMap
`kernel-installation`, and stages them with `cluster_id`, in `diff` and again in `apply`, so the kernel
StatefulSet keeps the claim template it was installed with. With no marker the source stays unbound, as the
installer needs it. In any other state every such job stops before anything is assembled. A marker that appeared or
changed after `diff` gives another document, which `apply` refuses by its digest.

The `cert` job selects the certificate version and the latest enabled versions of the fleet crypto,
CA, Google client and test IdP secrets. The deploy identity needs permission to list their versions.
The `cert.env` report carries `FLEET_CRYPTO_REF`, `FLEET_CA_REF`, `FLEET_GOOGLE_REF` and
`FLEET_TEST_IDP_REF` alongside the certificate metadata. Each consumer reads the pinned version.
Missing pins or a changed project or secret name stop the job. Keep the protected Apple key file
(`FLEET_APPLE_KEY_P8`) and Microsoft secret consistent across both renders. An Apple key change
alters the OAuth rollout checksum and the render digest.

[`deploy/uniconfig.sh`](../deploy/uniconfig.sh) assembles and validates the UniConfig in memory.
The `diff` job passes two SHA-256 digests in the `render.env` dotenv artifact.

- `RENDER_DIGEST` covers the full rendered manifest, including objects outside the deploy account's scope.
- `UNI_CONFIG_DIGEST` covers the redacted public record. It cannot prove that private values stayed the same.

Keep the assembled document out of logs and artifacts. The `apply` job requires both digests and
repeats the comparison before volume repair. [`deploy/apply.sh`](../deploy/apply.sh) checks both
again before submitting the document. If either comparison fails, rerun the pipeline with consistent inputs.

### Dev rolls to each green main release, never back

In the approved development flow, dev (seatrials) is where main's green output runs first (#82; tacplus-dev/roadmap
`decisions/agentic-dev-flow-2026-11-25.md`, step 8, the panel's item 12 and D4). The release build publishes each
repository's main release by digest and records it in tacplus-dev/build's generic package `release-<repo>`, version
`main`, file `record` (tacplus-dev/looper#252):

```
repo <repo>
branch main
commit <40 hex>
image us-central1-docker.pkg.dev/tacplus-ci/releases/<repo>:main-<commit, 12 hex>@sha256:<64 hex>
tacplus <40 hex> <image by digest>      the tacplus it was built with (tacplus-dev/looper#262)
run <the pipeline>
at <UTC time>
```

[`ci/releases.sh`](../ci/releases.sh) works on **sets**, one line per service: `<service> <commit> <version>`. The
version is a tag's (`0.1.7`) or a main release's (`main-<12 hex>`). The **deployed set** is the one the last
`apply` recorded, in the ConfigMap `seatrials-releases` of `tac-seatrials` (data key `set`).

- **`releases`** (`ci/releases.sh plan`) reads every service's record once, with the job's own `CI_JOB_TOKEN`,
  passed in a header file, never on a command line (tacplus-dev/build admits this project: tacplus-dev/looper#262).
  Each record must name its repository (pigeonhost's is `pigeon`), branch `main`, a 40-hex commit, and the image
  `<registry>/<repo>:main-<that commit's 12 hex>@sha256:<64 hex>`.
  - **Forward only, by ancestry, never by time.** A main release must be the deployed one or a descendant of it.
    The deployed commit must be its ancestor, read with `git` from the service's public repository. Behind or
    diverged is refused.
  - **D4.** Each release about to roll must have been built with tacplus's own main release
    (`release-tacplus/main/record`): consumers are checked against tacplus's release before deploy, not in
    tacplus's merge path. tacplus's record is read for its commit alone (`repo` tacplus, `branch` main, `commit`
    40 hex): tacplus is the compiler and its release publishes no image (tacplus-dev/looper#302).
  - **Nothing new on doubt.** A record it can't read, a malformed one, or one that is older or diverged fails the
    job, naming the record and why. `generate` waits for it, so the whole fleet stays where it is and the failure
    is seen. The whole fleet holds, not only the one service, because a partial roll would mix contracts that no
    lock has checked.
  - **No release yet.** A service with no main release (404) stays on its tag. GitLab also answers 404 for a
    package of a project the token may not read. So until tacplus-dev/build admits this project
    (tacplus-dev/looper#262), every service reads as having no main release.
- **`apply`**, inside the resource group `seatrials`, refuses a set older than the deployed one before it applies
  (`ci/releases.sh guard`), service by service. A lower tag, a tag after a main release, and an older or diverged
  main release are all refused. Once applied, it records the set (`ci/releases.sh record`). So two pipelines that
  overlap can't put an older set on after a newer one, whichever finishes last. This sits on top of the record's
  own ordering: the release build never moves a record back.

**The lock is at the mains now, by commit** ([below](#the-lock-follows-the-mains)). `fleet.lock` pins every service
at its main head (`releases.yaml`, `ci/relock-mains.sh`), and the fleet builds every image from that commit
(`images: source`), so main's code runs against main's contracts. What does not roll yet is the *record*: no main
release is recorded (looper#389), so `releases` names none and the relock reads the heads from git.

The roll will then generate the lock from the records. It will copy each release image by digest into
`us-central1-docker.pkg.dev/tacplus-dev/seatrials/schematic/<service>`, which needs the deploy account to read the
release registry (tacplus-dev/cloud#115). The operator then renders it by digest (`image_digests`,
`deploy/bootstrap/images.yaml`). A green main release will start this pipeline (tacplus-dev/looper#262), with the
daily schedule as the catch-up.

There is no rollback by redeploy: a bad main release is undone by a newer one (a revert on main, then the next
release). Production is not this repository. It rolls from its protected release branch's record
(`release-<repo>/release-X.Y/record`), through canary, and its version is Jody's.

### The lock follows the mains

The fleet runs every component's main (tacplus-dev/roadmap `decisions/release-cycle-2026-12-01.md`, rules 1, 5, 6):
the deploy of `main` is the end-to-end proof of the mains, not of the last tags.

- **The services.** `releases.yaml`, beside `fleet.yaml`, names each service at its repository's `main` head, by
  commit, with no image. [`ci/relock-mains.sh`](../ci/relock-mains.sh) writes it from `git ls-remote` and runs
  `tacplus fleet build`, which locks each service `pinned: true` at `main-<12 hex>`: its contract, `depends`,
  contributions and `build/proto` are the commit's. Under `images: source` an entry needs no image (tacplus's
  `pkg/fleet`), and the lock records none. `fleet.yaml` keeps each line: a dependent's floor is checked against it.
- **The compiler.** `images/pins.yaml`'s `tacplus_commit` is a commit of tacplus main, stamped
  `<newest release tag reachable>-seatrials-main`; `fleet.yaml`'s floor is its line (2.8), which that stamp
  satisfies. The CI image is tacplus's 2.8 build image (`build.lock`).
- **The operator.** `operator_commit` is the operator's main head, generated against `build/proto`.
- **The client** generates from the locked contracts: `ci/client-generate.sh` serves a pinned service at its commit.

To relock (by hand until a schedule does it, PROPOSALS.md): `TACPLUS=bin/tacplus ci/relock-mains.sh`, with read access to the private registry,
then move `tacplus_commit` and `operator_commit` with them when they move, rebuild the operator
(`deploy/build-operator.sh`), run `generate` against `deploy/bootstrap`, and commit `releases.yaml`, `fleet.lock`,
`build/proto` and any rewritten `deploy/bootstrap/services/*.yaml`. `ci/fleet_lock_test.sh` holds the lock to
`releases.yaml` and the compiler to its stamp; `ci/closure_test.sh` holds every Go service to `build/proto`.

### The fresh install

An empty platform namespace is installed once, by the operator's `cmd/fresh-install` in a protected job of the cloud
pipeline, never by this pipeline (#157). [`deploy/apply.sh`](../deploy/apply.sh) enforces that permanently: before
it changes anything it requires the ConfigMap `kernel-installation` in `tac-seatrials` to be the marker that install
leaves, `established`, exactly as the operator writes it
([`deploy/kernel-installation.sh`](../deploy/kernel-installation.sh)), and the release `schematic` to have a deployed
revision, since the installer promotes the marker before it installs the release. Otherwise (no marker, one that is
initializing, malformed or unreadable, or no release) `apply` fails on one line that names this section. That
failure is expected on `main` until the install is done.

1. In a `main` pipeline whose `diff` passed, play `install-source`. It assembles the document `diff` recorded from
   the same pinned inputs, checks both digests, and creates the Secret `uni-config-install` (one key, `uni-config`;
   `Opaque`; immutable). It refuses when a `kernel-installation` marker exists or cannot be read, and in the heads
   run. The ordinary Secret `uni-config` stays `apply`'s and is not touched.
   Play it in the pipeline of the commit to install: a pipeline of an older commit hands over that commit's document.
2. Its log ends with the Secret's `uid`, `resourceVersion` and the `sha256` of the stored bytes. Commit them as
   `source_secret` in the installer's reviewed pins, with the name `uni-config-install`.
3. Run the installer's job, with `bin/fresh-install` from this repository's `tools` job at that same commit. The
   installer embeds the registry of the protos it was built with, so one built from the operator repository alone
   doesn't know this fleet's services and must not be used here. [`deploy/build-operator.sh`](../deploy/build-operator.sh)
   builds it for linux arm64, whatever machine it runs on, because the cluster's nodes and that job's runner are arm64,
   and prints its SHA-256: check that the installer's job runs those bytes.

`install-source` only ever creates. If the Secret is already there, or the answer to the create was lost or isn't the
object asked for, the job fails: inspect the Secret read-only, and have a reviewed job remove it by UID before
another attempt. Nothing here deletes it, after a successful install either, and it holds the fleet's secrets.

**Ordinary deploys can follow the install; none has yet.** The takeover has been checked offline only, never on a
cluster. The installer leaves the release `schematic` marked `tacplus.dev/ownership: fleet-v1`, without the tenants'
workloads. `diff` and `apply` bind the config to the installation, and in the first `apply` the in-cluster operator
takes that release over: one upgrade adds the tenants' workloads and leaves an ordinary release.

- `apply` waits as [below](#apply-goes-through-the-operator). The installer's render is not the one `diff` showed, so
  it passes only once the takeover is applied, within `OPERATOR_APPLY_TIMEOUT`.
- The operator takes the release over only once it has read kernel's tenant records. While kernel refuses or fails that
  read, the release stays as the installer made it and every `apply` times out: rerunning the pipeline doesn't help.
- A takeover that is cut short is applied again after five minutes. If `apply` times out first, the operator keeps
  trying: look at the release, then run the pipeline again.
- There is no way back. Never `helm rollback` to the installer's revision: that deletes the tenants' workloads and
  with them their Stratum volume claims.

### Repairing a failed kernel image

When the installed kernel image cannot start, `apply` cannot replace it: the operator changes the release only once
kernel answers. The manual job `repair-kernel` ([`deploy/repair-kernel.sh`](../deploy/repair-kernel.sh);
tacplus-dev/operator#98) replaces it without kernel, in the order of the operator's `docs/uni-config.md`,
Correcting a failed kernel image: it stops the operator (the Deployment `schematic-operator`), applies the Secret
`uni-config` with the approved digest, runs `bin/fresh-install repair`, waits for `kernel-0` to be Ready on that
digest, and starts the operator. A fleet that has no in-cluster operator yet is repaired the same way, and none is
started.

**Pending live verification.** The operator pinned in `images/pins.yaml` includes the installer's
`repair` command. Before the first cluster rehearsal, verify the deploy account has the
[three required read permissions](#the-rights-the-repair-needs).

**The pins** are reviewed input. The job never takes them from the cluster.

- They are the JSON of the installer's `repairPins` (operator `cmd/fresh-install/repair.go`) without `pipeline_id`,
  which the job sets to its own pipeline. `project_id` is this GitLab project's. The installation's values,
  `install_project_id` and `install_pipeline_id` among them, come from the reviewed record of the install;
  `helm_revision` and `current_image` are the release's last deployed revision and its kernel.
- They hold cluster identifiers and this repository is public, so they live in the project's protected **file
  variable `KERNEL_REPAIR_PINS`**, scoped to `seatrials*`. The job's log names a few of them: the receipt's UID, the
  revision, the images and, in a refusal, a namespace.
- A reviewed commit approves them by their SHA-256, in [`deploy/kernel-repair.yaml`](../deploy/kernel-repair.yaml):
  `jq -cS . pins.json | sha256sum`. The reviewer reads the pins and computes it from them. With any other content
  in the variable the job refuses.
- `approved_image` must be the kernel this commit's document runs, by digest: relock kernel to the corrected commit
  first, so the `images` job builds it and `diff` renders it.
- `deadline_seconds` covers the job from its start to the end of the repair: well over five minutes, since an
  attempt that was cut short is waited for that long, and at most 2640 of the job's hour. 1800 is a good value.
  Immediately before stopping the operator, more than the full stop timeout (300 seconds by default)
  plus five minutes must remain. Setup time counts against the deadline.

**To repair:**

1. Merge the kernel relock, with 64 zeros as `pins_sha256`. Its pipeline builds the image. While `pins_sha256` is
   set `apply` refuses in every pipeline of such a commit, and zeros approve no pins. Cancel every older pipeline's
   waiting `apply`, which doesn't know this, run none of them again, and merge nothing else until the repair has
   passed.
2. Set `KERNEL_REPAIR_PINS`, with the digest that `images` built, and merge a commit with its `pins_sha256`.
3. In that commit's pipeline, once `diff` has passed, play `repair-kernel`.
4. Once it has passed, delete `KERNEL_REPAIR_PINS` and merge a commit that empties `pins_sha256`. The next `apply`
   and `test` run as usual. Without the variable the old job, which stays playable, refuses; it also refuses once a
   newer set is deployed.

**When it fails.** What the job can check it checks first; such a refusal says `nothing was changed by this run`,
and an operator that an earlier attempt stopped is still stopped. From the stop on, a failure does not start the
operator, because a running one rolls an interrupted repair back, and the log ends with one of these. In each, let
no `apply` run and retry the job **in the same pipeline**, with the same pins:

- `NOT REPAIRED`, the operator stays stopped. A repair that was cut short is applied again once it is five minutes
  old, and one that had finished passes at once.
- `NOT REPAIRED`, the operator was not seen to stop: it may still run, and the release was not changed by this run.
- `NOT REPAIRED`, there is no in-cluster operator, and none was started.
- `NOT FINISHED`: kernel is repaired, but the operator was not started. The retry starts it.

If the operator was started but does not come up, the job fails and says not to repair again: look at its pod. A
job killed outright may print nothing; retry it the same way. The tools (`bin/`) are kept for a day. After that,
run a new pipeline on the same commit and play the job there: the job sets the pipeline in the pins, and the
installer knows an interrupted repair by its release and image, not by its pipeline.

- One revision allows nine attempts. After that the repair refuses for good.
- If the approved image does not become Ready either, it needs a new relock and new pins, with the repair's own
  revision and image as `helm_revision` and `current_image`. The operator stays stopped until then.
- To give a repair up, merge a commit that empties `pins_sha256`: its `apply` starts the operator again.
- Helm records the old revision as superseded just before the new one as deployed. A job killed between those two
  writes leaves no deployed revision, and this pipeline's jobs then refuse the fleet
  ([`deploy/kernel-installation.sh`](../deploy/kernel-installation.sh)). That needs a reviewed fix by hand.

#### The rights the repair needs

`seatrials-deploy`'s Role `fleet-deploy` in `tac-seatrials` (tacplus-dev/cluster `deployments.yaml`) already covers
everything the job does there: Secrets (Helm's records, `uni-config`), the kernel StatefulSet, `kernel-0`, and the
operator's Deployment, which the job patches because the Role has no `deployments/scale`. Three reads are missing.
The first two are checked before anything is changed; the third is not, so grant all three first:

| Missing | Where | Why |
| --- | --- | --- |
| `get` on `configmaps`, resource name `kernel-installation-receipt` | the installer's owner namespace, a Role and RoleBinding | the installation's receipt |
| `get` on `persistentvolumes`, restricted by `resourceNames` to the volume named in the immutable receipt and bound to `data-kernel-0` | a ClusterRole and ClusterRoleBinding | the installer verifies the volume identity |
| `storage.objects.get` | the installer's receipt bucket, on the receipt prefix | the retained copy of the receipt |

The first two are tacplus-dev/cluster's to give and the third tacplus-dev/cloud's. The account needs no write to
either, and no `list`. This list is read from the code and those repositories' files; no cluster has confirmed it.

#### Proving it on a cluster

tacplus-dev/operator#98 stays open until each of these has passed on a disposable installation. The pins, the job's
log and the listed state are the evidence.

**The bad image.** Two kernel commits on top of the deployed one: one whose `Main` exits when the installation's
marker is `established`, then its revert. Relock to each by hand, the revert as in step 1 above. The marker
matters: the installer runs the document's kernel image to initialize and verify the disk before Helm, so an image
that starts nowhere fails the install itself and leaves nothing to repair. The revert comes second because
`ci/releases.sh guard` never goes back to an older commit.

1. **Without the operator.** Install fresh from the bad commit and let no `apply` run. `kernel-0` never becomes
   Ready. Relock to the revert, approve and play `repair-kernel`. Expect: the job passes, says there is no
   operator, `kernel-0` is Ready on the approved digest, the claim `data-kernel-0` and its volume keep their UIDs,
   and besides kernel only the Secret `uni-config` and Helm's records changed. Then clear the approval: `apply`
   installs the operator, which takes the release over, and `test` passes.
2. **With the operator.** On that fleet, relock to a second such pair and let `apply` roll the bad commit out. The
   operator runs, kernel is down. Approve and repair as above. Expect the same, and also: the operator's pods are
   gone before the release changes, no object in a tenant namespace changes (compare the UID and `generation` of
   each), and the operator, once back, leaves the kernel StatefulSet as it is.
3. **Killed between Helm's record and the StatefulSet write.** With a third such pair, hold that write open: a
   reviewed job of the cluster pipeline adds a `ValidatingWebhookConfiguration` for updates of StatefulSets in
   `tac-seatrials` that points at an address that does not answer (`192.0.2.1`), with `timeoutSeconds: 30` and
   `failurePolicy: Fail`. Play `repair-kernel`; when the release has a new revision `pending-upgrade`, delete the
   job's pod with no grace period within those 30 seconds, then remove the webhook. Cancelling the job does not
   prove this: the installer ends itself in order. Expect: the job fails, the operator has no pods, the StatefulSet
   still has the bad image and the revision is still `pending-upgrade`. Retry in the same pipeline: it waits until
   the revision is five minutes old, adds one more, and passes as in 2. Run this once more with no operator, as in
   1.

### Apply goes through the operator

`seatrials-deploy` has its Role, `fleet-deploy`, in `tac-seatrials` only (tacplus-dev/cluster `deployments.yaml`),
and the tenant namespaces `tac-seatrials-<tid>` are deploymentproxy's: only the operator's account is bound there
(tacplus-dev/roadmap `decisions/deploymentproxy-2026-11-02.md`). So the deploy account never applies the render
itself: the CLI's `schematic-operator apply` would install the whole release, tenant namespaces' objects included,
as that account, and it never makes the `TenantNamespace`s (#76). [`deploy/apply.sh`](../deploy/apply.sh) instead:

1. Checks the chart's Secret projection, validates the UniConfig and verifies both digests
   ([above](#the-render-diff-showed-is-the-one-applied)). It applies the document as the `uni-config` Secret.
2. Installs or upgrades the `schematic-operator` release using the chart at `operator_commit` and the
   operator image by digest. The chart mounts the Secret read-only. If Helm fails, the Secret may
   already have changed. The registry and image digests come from the document. `images.yaml`
   (`images/build.sh digests`, which `diff` and `apply` both write before they render) pins
   each service's image by the digest of its `fp-<fingerprint>` tag, the image built from the lock, so the render
   names `schematic/<service>@sha256:…`: a new image changes the pod template and the pods roll. By `:local`
   alone the template never changed, and a new image never reached a running pod (deploy AE ran gateway 0.2.0 on a
   lock of 0.3.1: #73, #99). A service whose image is not built refuses the render.
   [`deploy/operator-post-render.sh`](../deploy/operator-post-render.sh) checks all pod images for digests after pinning any `extract-config` init
   container to `operator_init_image`, and adds the operator's Role and RoleBinding in `tac-seatrials`
   ([`deploy/operator-role.yaml`](../deploy/operator-role.yaml): the chart's own Role, each rule within
   `fleet-deploy`). With `deployment` set the chart leaves that Role to the cluster pipeline, and the cluster
   pipeline binds the operator's account in `tac-seatrials` only to deploymentproxy's Role (`TenantNamespace`s).
3. The operator, as its own account (`operator`), makes the `TenantNamespace`s, waits for deploymentproxy to report
   them Ready, and installs or upgrades the release `schematic`, tenant namespaces' objects included.
4. `apply` passes once the release `schematic`'s deployed revision is the render `diff` showed: the SHA-256 of its
   manifest, read from helm's release Secret in `tac-seatrials`, is `RENDER_DIGEST`. It waits up to
   `OPERATOR_APPLY_TIMEOUT` (900 s), then fails and reports the release status. It withholds operator logs because they may contain secrets.

The operator image is this fleet's: the operator library at `operator_commit`, generated against `build/proto` as
`bin/schematic-operator` is (tacplus-dev/operator has no published image, tacplus-dev/operator#6, and none would know
this fleet's services). The `images` job builds it on Cloud Build as it builds the services, by a fingerprint of
the tacplus and operator commits, `build/proto` and the platforms, into
`us-central1-docker.pkg.dev/tacplus-dev/seatrials/schematic/operator`.

Later reconciles are the operator's: it renders again every 30 s, and once kernel records a tenant that
`operator.yaml` does not list, its render (and the release) gains that tenant's instances. The next `apply` still
checks the digest of the render `diff` showed, so `apply` fails then, by design, until `diff` renders the same
(PROPOSALS.md).

### The certificate

The pipeline owns the fleet's public certificate (Jody, 2026-11-03; #35; tacplus-dev/roadmap
`decisions/certificates-by-pipeline-2026-11-03.md`, with its amendments). Nothing in the cluster orders,
holds or renews it: the in-cluster letsencrypt, its guard, `apply-letsencrypt` and the
`seatrials-letsencrypt` environment are retired, and so is the rule that letsencrypt is never restarted.

- **Where it is kept:** Secret Manager in `tacplus-dev` (tacplus-dev/cloud#6). The secret `tls-seatrials`
  holds one version per certificate: the leaf, its chain and its key, in PEM. The secret
  `acme-account-seatrials` holds lego's ACME account (its key and registration, a tar of lego's `accounts/`).
  The deploy account may read them and add versions, and nothing else may.
- **The check**, [`ci/cert-check.sh`](../ci/cert-check.sh) (`openssl`): `valid`; `due`, inside the last third
  of its lifetime; `expired`; `wrong-hostname`, when `tacplus.dev`, `*.tacplus.dev` or the fleet's fqdn isn't
  covered (a wildcard covers one label); `invalid`, when the chain doesn't verify, the key isn't the leaf's,
  or it isn't valid yet. It prints the subject, issuer, serial and dates, never the key.
- **The `cert` job**, [`ci/cert.sh`](../ci/cert.sh), with [`lego`](https://go-acme.github.io/lego/) (pinned by
  version and module hash in `ci/tools.sh`, built from source):
  - `missing`, `expired`, `wrong-hostname` or `invalid`: lego obtains a new certificate for `tacplus.dev` and
    `*.tacplus.dev` by ACME DNS-01. It writes the challenge in the Cloud DNS zone `acme-challenge-tacplus-dev`,
    which serves `_acme-challenge.tacplus.dev` by delegation (tacplus-dev/cloud#13). The deploy account may
    write records there and in no other zone.
  - `valid` or `due`: lego is given the current certificate and renews it when Let's Encrypt's renewal
    information (ARI) says so, or else in the last third of its lifetime. Usually it writes nothing.
  - A certificate lego wrote is checked, and only a `valid` one is added as a new version.
  - It passes `CERT_SECRET` and `CERT_VERSION` on, as its dotenv. `generate`, `diff`, `apply` and `test`
    install that version (`ci_cert` in [`ci/lib.sh`](../ci/lib.sh), then
    [`ci/cert-install.sh`](../ci/cert-install.sh)) as the job's `crypto.yaml` `pki.edge_tls[0]`. The operator
    serves it as the gateway's certificate in `CERT_CHAIN` mode, and the gateway hot-swaps it when its config
    changes, with no restart. It reaches the cluster only in the deployment's own delivery.
  - lego's working directory is rebuilt from the two secrets in a private temporary directory each run and
    removed on exit. No artifact holds more than the secret's name and the version number.
- **A certificate somebody else signed:** add it (leaf, chain, key) as a version of a secret of its own and
  set the project variable `CERT_SUPPLIED_SECRET` to that secret's name (the deploy account needs
  `secretAccessor` on it). `cert` checks it the same way and never runs lego. `due` is a warning in the job's
  log, and `expired`, `wrong-hostname` or `invalid` fails the pipeline, naming the secret to update.
- **A test run against Let's Encrypt's staging:** set `ACME_SERVER=letsencrypt-staging` and
  `CERT_CHECK_CAFILE` (a file variable) to staging's roots. The fleet then serves an untrusted certificate
  until the next production run, so do it only in a window, and force the production renewal right after
  (both runs order; stay well inside Let's Encrypt's limits).
- **The first run** registers the ACME account (no `ACME_EMAIL`, so no contact address unless one is set)
  and keeps it in `acme-account-seatrials`. Losing that version costs only a new registration.

Its tests, run by `checks`: [`ci/cert-check_test.sh`](../ci/cert-check_test.sh) (certificates made with
`openssl`), [`ci/cert_test.sh`](../ci/cert_test.sh) (stub `gcloud` and `lego`: lego obtains only on
missing, expired, wrong-hostname or invalid; never for a supplied certificate; a new version only for a
certificate that passes the check; nothing secret on its output),
[`ci/cert-install_test.sh`](../ci/cert-install_test.sh), [`ci/lib_test.sh`](../ci/lib_test.sh) (`ci_cert`) and
[`ci/pipeline_test.sh`](../ci/pipeline_test.sh) (`cert` before `generate` and `diff`, its version taken by
every job that renders, no rule that skips it on a schedule).

### The daily schedule

A pipeline schedule of the GitLab project runs the whole pipeline on `main` every day: `cert`, then images,
generate, diff, apply and test. When nothing is due, the version doesn't change and the apply changes
nothing. When `cert` renewed, the new version is rendered, diffed and applied by itself (seatrials isn't
production), and every gateway serves it with no restart. The schedule lives in the GitLab project, not in
this repository: set it up once (Build, Pipeline schedules, New schedule), target branch `main`, daily, for
example `17 5 * * *` UTC, with no variables. The parent pipeline's `workflow` already admits `schedule`, and
`ci/pipeline_test.sh` checks that nothing skips `cert` or the apply on one.

### The heads run

Each day a second schedule builds every component's head together, deploys it to seatrials with this same
pipeline, runs the functional suite, and files each failing case on the component that owns it (#112;
tacplus-dev/roadmap `decisions/release-cycle-2026-12-01.md`, rule 6: the release is the first tacplus release on
which this fleet passes end to end, and this is how far that is, every day). [`ci/heads.sh`](../ci/heads.sh) does
it; [`ci/heads_test.sh`](../ci/heads_test.sh) tests it.

**The heads.** `ci/releases.sh heads` reads them all. A component's head is its main release when its release build
has recorded one, the record `release-<repo>/main/record` ([above](#dev-rolls-to-each-green-main-release-never-back)),
read and well formed. Otherwise it is its **main head**, read from GitHub (`git ls-remote
https://github.com/tacplus-dev/<repo>.git refs/heads/main`, the lock's `repo`). A record that is missing, cannot be
read or is malformed is not taken, and the job's log says why. A component with no head either way fails
`heads/resolve`, naming the component.

Why: the fleet needs no record to build a head. It builds tacplus itself from `tacplus_commit` (`ci/tools.sh`),
every service image from its locked commit (`images: source`, `images/build.sh`), and the operator from
`operator_commit`. All a record adds is "main was green there". The branch release builds that write the records
have never recorded tacplus's main (tacplus-dev/looper#389), so the first run (2026-12-04) stopped on that 404.
**A head read from GitHub is main's head, not a green main.** The project looper judges whether main is green now,
not the records. When a record exists it is still taken, because it is the stronger signal.

- **tacplus**: its head's commit (its main release, or its main head). `ci/tools.sh` builds `bin/tacplus` from it, and
  `images/build.sh` builds the build image every service is built in from it, recorded by digest (`images/build.sh
  build-image-ref`). It is stamped `<its newest release tag>-seatrials-heads` (`images/pins.yaml`'s
  `tacplus_version`), so a service that needs a newer tacplus than the fleet's line is locked, not refused.
- **every service**: its head in `releases.yaml`. A main release goes in by commit and image digest. A main head goes
  in by commit alone, with no `image` line, because there is no release image, and the fleet builds it itself.
  `tacplus fleet build` locks the service at that commit (tacplus-dev/tacplus#981): its contract, `depends`,
  contributions and `build/proto` are the commit's. The fleet builds every image itself from the locked commit
  (`images: source`). A release's image is recorded in the lock. A `releases.yaml` entry without `image` needs a
  tacplus whose `pkg/fleet/release.go` admits one under `images: source`, so the heads' lock needs a tacplus main
  that has it.
- **the operator**: its main head (it publishes no release), generated against the heads' `build/proto`.

The heads and the report say where each head came from: `from` is `main release` or `main head` (`tag` is only
for a service the heads do not name).

**How it runs.** A schedule whose description starts with `heads` runs it: `fleet-plan` writes `FLEET_HEADS: "1"`
into the child pipeline, as it writes `FLEET_COMMIT` (no pipeline variable). Then:

| Job | In the heads run |
| --- | --- |
| `tools` | `ci/tools.sh` builds yq, then runs `ci/heads.sh resolve` with the job token, before `ci_github` drops it: the records read (and, for a component with none, its main head from GitHub), `images/pins.yaml` (tacplus's commit and stamp, the operator's commit) and `releases.yaml` written into the overlay `heads/overlay` and the checkout. It builds that tacplus, and `ci/heads.sh lock` runs `tacplus fleet build` with it before the operator and the client are built: `fleet.lock` and `build/proto` into the overlay. `heads/` is the job's artifact, failed or not. |
| `images`, `generate`, `diff`, `apply`, `test` | `ci_heads` (`ci/heads.sh apply`) puts the overlay in the checkout first: every image, render and check is the heads'. `images` keeps each failed build's log (`heads/images/<service>.log`) and the build image's digest. `test` keeps each case's result, with its owner (`E2E_RESULTS`, `e2e.json`). |
| `releases`, and `apply`'s guard and record | The heads are a trial, not a set the lock rolls to: `ci/releases.sh` checks and records nothing, saying so. The deployed set stays the lock's, so the next deploy of the lock puts dev back, unrefused. |
| `checks`, `security`, `cert` | As always, on the repository as it is. |
| `heads-report` | After `test`, whatever happened before it (`when: always`), in the heads run alone: `ci/heads.sh report`, then `ci/heads.sh publish`. |

**The report.** Each case of the suite passed, failed or waits, on its owner, `deploy/e2e.yaml`'s `owner`
([the functional suite](#the-functional-suite)). A run that did not reach the suite is a case too: `heads/resolve`
(a component with neither a record nor a main head it can read), `heads/lock` (`tacplus fleet build` of the heads)
and `heads/deploy` are this repository's, and `build/<service>` (a service's image that did not build, with the end
of its build's log) is that service's (`build/operator` the operator's). `heads/report.json` holds the line, the
counts, the heads (each with its `from`), every case, the owners
with open failures, `file` (an issue per failing case, on its owner: the title `seatrials heads: <case> fails`, the
label `bug`, and a body with the case, the heads, the pipeline and the end of its log) and `close` (the title of each
case that passed, whose open issue closes). The day's line is the job's last. Its `heads:` clause counts the heads
(tacplus, the operator and the services) by where they came from:

```
seatrials heads 2026-12-02: 11 passed, 5 failed, 10 waiting; heads: 13 main heads, 2 main releases; open failures: tacplus-dev/gateway (4), tacplus-dev/operator (1)
```

`ci/heads.sh publish` puts `report.json` and `line` in this project's generic package `seatrials-heads`, under the
day's date and under `latest`, with the job's own token, in a header file. The looper reads it there and files it
(tacplus-dev/looper#342, item 4): an open issue of that title on the owner gets a comment, a missing one is opened, a
case that passes closes its issue. The hub's daily report takes the line.

**Integration red holds no merge.** Nothing waits on this pipeline: not a component's merges, nor this
repository's, whose merges are gated by `gates.yaml`'s build alone. `heads-report` passes whatever the suite says;
it fails only when it cannot write or publish the report.

**Set it up once** (the hub): Build, Pipeline schedules, New schedule, description `heads (#112)`, target branch
`main`, daily, at another time than the deploy's (for example `47 6 * * *` UTC), no variables. The schedule's owner
must be able to deploy to `seatrials`, as for the daily schedule.

## Secrets

Every secret is a version in **Google Secret Manager** (tacplus-dev), read and written through Workload
Identity Federation, or a **protected variable of the GitLab project**, never of the group: group variables
reach tacplus-dev/looper, where agents run. No key material is committed to this repository: `ci/secrets.sh` fails on any, in
the deploy pipeline's `checks` and on every push to GitHub (`.github/workflows/secrets.yml`, #22). The kernel's
TLS keys are the cluster PKI in `fleet-crypto-seatrials`; `services/kernel.yaml` has no `tls` block (the one
`schematic-operator init` writes is a placeholder the operator never renders). Masked variables are also *hidden*. The jobs place the fleet's crypto file
and CA under `deploy/bootstrap/` (git-ignored) with mode 600 (`ci_crypto`). They remove them when the job ends, and no artifact
includes them. The artifacts include `bin/`, both digests, the pinned version references, the suite's report and the security report (gitleaks' findings redacted). Where each secret lives:

| Secret | Where | Written by | Read by |
| --- | --- | --- | --- |
| `crypto.yaml`: the fleet's root CA and cluster PKI | Secret Manager `fleet-crypto-seatrials` | `init-secrets`, once, as `seatrials-init-secrets` ([below](#generated-secrets-the-init-secrets-job)) | `generate`, `diff`, `apply`, `test` (`ci_crypto`), as `seatrials-deploy` |
| `ca.pem`: the root CA's certificate | Secret Manager `fleet-ca-seatrials` | the same | the same |
| `root.cred.json`: the fleet's root credential, its private key and public pair | Secret Manager `fleet-root-cred-seatrials` | `init-secrets`, once, as `seatrials-init-secrets` | `client-steps` and `test` (`ci_crypto root`), as `seatrials-deploy` |
| The public certificate and its key | Secret Manager `tls-seatrials` | `cert` ([the certificate](#the-certificate)) | every job that renders (`ci_cert`) |
| The ACME account | Secret Manager `acme-account-seatrials` | `cert` | `cert` |
| The test IdP's seeds | Secret Manager `test-idp-seeds` | `test-idp` ([the test IdP](#the-test-idp)) | the test IdP's jobs and fleet `diff`, `apply`, `test` |
| Google's client secret | Secret Manager `google-signin-seatrials` | Jody, in the Console ([the Google sign-in client](#the-google-sign-in-client)) | `diff`, `apply` (`ci_google_signin`), as `seatrials-deploy` |
| Microsoft's and Apple's sign-in secrets | the GitLab project's variables below | Jody, in the GitLab UI | `diff`, `apply` |

No GitLab variable holds the CA or the crypto file (#44): `ci_crypto` and the `init-secrets` job refuse a job
that still holds `FLEET_CRYPTO_YAML` (or a part such as `FLEET_CRYPTO_YAML_2`), `FLEET_CA_PEM` or
`FLEET_INIT_TOKEN`, naming it, so the hub deletes them from the project.

The project's variables:

| Variable | Type | Scope | What |
| --- | --- | --- | --- |
| `TACPLUS_READER_APP_ID` | plain | all | The `tacplus-reader` GitHub App's id. Not a secret ([below](#github-the-tacplus-reader-app-no-stored-token)). |
| `TACPLUS_READER_INSTALLATION_ID` | plain | all | Its installation on tacplus-dev. Not a secret. |
| `GCP_WIF_PROVIDER` | plain, protected | all | `projects/1038314073791/locations/global/workloadIdentityPools/gitlab-com/providers/tacplus-dev-fleet-seatrials`, tacplus-dev/cloud's provider for this project's protected `main` ([below](#gcp-workload-identity-federation-no-key-files)). |
| `FLEET_MICROSOFT_CLIENT_SECRET` | masked | `seatrials*` | The Entra client secret **value** of `seatrials-web` (`deploy/provider-inputs.sh` refuses a Secret ID). |
| `FLEET_APPLE_KEY_P8` | file | `seatrials*` | The Sign in with Apple key `AuthKey_79HZUJ4VGR.p8` (key "tacplus seatrials siwa 2", 2026-11-28). |
| `KERNEL_REPAIR_PINS` | file, protected | `seatrials*` | Only for a kernel image repair: its reviewed pins ([above](#repairing-a-failed-kernel-image)). |
| `FLEET_DEPLOY_COMMIT` | plain | optional | A full commit hash to deploy instead of main's head. |

The `seatrials*` scope reaches the environment `seatrials`. The test IdP's seeds are not variables: they are
the Secret Manager secret `test-idp-seeds` ([the test IdP](#the-test-idp)). Nor is Google's client secret: it is
the Secret Manager secret `google-signin-seatrials` ([the Google sign-in client](#the-google-sign-in-client)).
The `cert` job pins the Google client and test IdP seed versions alongside the CA and crypto
versions. Only version references travel in the dotenv artifact. Both `diff` and `apply` use
`deploy/provider-inputs.sh` to prepare a private map keyed by the provider names in
`deploy/bootstrap/services/oauth.yaml`. The operator receives this map through
`--secret-from-env oauth_provider_client_secrets=UNI_OAUTH_PROVIDER_CLIENT_SECRETS_JSON`
during assembly. It renders the credentials into the kernel configuration Secret and
installs the separate Apple key before OAuth starts. Disabled and federated providers
receive no client secret. Missing required credentials stop deployment before cluster access.

Run a fresh fleet pipeline after rotation. The public digest excludes private values.
The repeated render check detects changed provider credentials before volume repair.
The pipeline never reads an earlier provider list from the cluster. Tenant sign-in
settings still use each tenant's API.

### Generated secrets: the init-secrets job

A deployment's own key material is generated in the pipeline, never on a laptop (Jody, 2026-11-01), and kept in
Secret Manager, written through Workload Identity Federation: no stored token, no bot, no person (Jody,
2026-11-08, tacplus-dev/cloud#28 option D; #44). On a deployment's first run, the manual job `init-secrets`
([`deploy/init-secrets.sh`](../deploy/init-secrets.sh)) runs `schematic-operator init ca` and then
`init cluster` for `operator.yaml`'s fqdn, as `deploy/init.sh` did, in a scratch copy of `deploy/bootstrap`, and
adds one version to each of the secrets tacplus-dev/cloud made for them in `tacplus-dev`:

- `fleet-crypto-seatrials` (`FLEET_CRYPTO_SECRET`): crypto.yaml as it is, the root CA and the cluster PKI;
- `fleet-ca-seatrials` (`FLEET_CA_SECRET`): ca.pem, the root CA's certificate;
- `fleet-root-cred-seatrials` (`FLEET_ROOT_CRED_SECRET`, tacplus-dev/cloud#105): the fleet's root credential,
  `root.cred.json` as `bin/seatrials keygen root` writes it in a scratch `SEATRIALS_HOME` (#77).

The job runs as `seatrials-init-secrets@tacplus-dev.iam.gserviceaccount.com` (its `GCP_DEPLOY_SA`): through
WIF, only this project's jobs in the protected environment `init-secrets` on protected `main` can become it,
and it may only add versions to these two secrets and list them (`secretVersionAdder`, `viewer`): it can't read
one. `seatrials-deploy` reads the secrets with `secretAccessor`. It also needs permission to list
crypto and CA versions for `cert`. After `ci_gcp`, `ci_crypto pinned` reads the versions selected by
`cert`. The separate root credential lookup still uses the latest version. Jobs withhold secret values.
The initialization job follows these rules.

- skips both if both have an enabled version, and generates nothing;
- refuses if only one has, because a CA and its crypto.yaml are a pair. Restore the other, or disable the
  versions of the one that's there to generate both;
- adds the crypto file first, so a run that stops before the CA's is refused the next time, never generated
  twice. If the CA's add fails, it names the crypto file's version to disable before running it again
  (`gcloud secrets versions disable N --secret=fleet-crypto-seatrials --project=tacplus-dev`, by the hub: the
  job's account may not);
- makes the root credential on its own: skipped when `fleet-root-cred-seatrials` has an enabled version, made
  and added when it has none, whatever the CA pair's state (a half CA pair is still refused first). It prints
  the credential's public pair, never its key, as the `root_cred_pairs` entry to commit
  ([below](#the-root-credential-and-the-client-steps)), and refuses a keygen whose printed pair has a private
  part;
- fails, with Secret Manager's error, when a secret doesn't exist or refuses it.

On a new deployment's first pipeline, `generate` fails, saying the secret has no version yet. Run
`init-secrets` (it needs only `tools`), then run the pipeline again.

**Moving from the GitLab variables** (#44): until #44, `init-secrets` wrote `FLEET_CRYPTO_YAML` (gzipped and
split into `FLEET_CRYPTO_YAML_2`, ... to fit GitLab's 10,000 characters) and `FLEET_CA_PEM` with a bot user's
token, `FLEET_INIT_TOKEN`. Nothing reads them now, and a job that still holds one fails, naming it. The hub
deletes those variables and the bot user. seatrials' old CA served only the deleted clusters, so the first
`init-secrets` on `dev` generates the new pair.

### The root credential and the client steps

The fleet's root credential administers its tenants. Its key is the pipeline's, kept like the CA, and never on a
laptop (#77; tacplus-dev/roadmap `decisions/secrets-by-pipeline-2026-11-05.md`). The first `init-secrets` makes it
into `fleet-root-cred-seatrials` and prints its public pair:

```
init-secrets: the root credential root-<hex>: commit this entry in deploy/bootstrap/operator.yaml in place of the one in its root_cred_pairs; the next apply registers it
root_cred_pairs:
    - {"description":"seatrials client root",...,"id":"root-<hex>",...}
```

A commit replaces `operator.yaml`'s `root_cred_pairs` with it, and the next apply registers it. Then the manual
`client-steps` job (after `apply`) reads the credential as `seatrials-deploy` (`ci_crypto root`: into the job's
own `SEATRIALS_HOME`, mode 600, gone with the job) and runs `deploy/client-steps.sh`. It refuses a credential
`operator.yaml` doesn't register, or registers with another key, before it asks the fleet anything. For each
tenant in `operator.yaml` it creates `/tenants/<tenant>` unless it exists, installs a fresh pair `ci-<tenant>`
in place of the pipeline's earlier one (other pairs of the tenant's are kept), signs in with it and pings
tenantecho, and the tenant's own instance must answer. Any number of runs leaves the same state. A new root
credential (a rotation) is: the hub disables the secret's versions, `init-secrets` runs, and the printed entry
is committed in place of the old.

**Third-party secrets** are entered once per deployment, keyless where the provider allows. Apple's `.p8` is
entered once (`FLEET_APPLE_KEY_P8`), and oauth mints the client-secret JWT from it for each request, so no Apple
secret expires. Google's client secret is added once, in Secret Manager ([below](#the-google-sign-in-client)). Microsoft without a secret (Entra federated credentials)
needs oauth to authenticate to Entra with a client assertion, which it can't do yet (PROPOSALS.md). Until then,
the secret is rotated by hand, as below.

**Rotating the Microsoft secret** (every 6 months; the current one expires around 2027-04-27, #6):

1. Create a new client secret on `seatrials-web` in Entra.
2. Paste its value into `FLEET_MICROSOFT_CLIENT_SECRET` in the GitLab project.
3. Run a fresh fleet pipeline, then check that a Microsoft sign-in works.
4. Remove the old secret in Entra.

Doing all of this inside the pipeline is the next step (PROPOSALS.md).
Once fleet-seatrials#86 lands, a kernel-minted client assertion replaces secret rotation as described in
[The Microsoft federated credential, by the pipeline](#the-microsoft-federated-credential-by-the-pipeline).

### The Microsoft federated credential, by the pipeline

The manual `entra-federation` job signs in to Microsoft Graph as `seatrials-pipeline` using the job's GitLab
OIDC token as its client assertion. It runs `deploy/entra-federation.sh plan` to show drift, then `apply` to
create or update the named federated identity credential (FIC) `seatrials-oauth` on `seatrials-web`.
This lets oauth 0.2 use `CLIENT_AUTH_FEDERATED` to sign in with a kernel-minted assertion and no client secret
(fleet-seatrials#86, tacplus-dev/oauth#41). A rerun with matching settings changes nothing. To roll back, run
the job from the earlier commit with the desired settings. The job never deletes a credential or touches client secrets.

`deploy/entra-federation.yaml` supplies the tenant, pipeline client ID, credential name and Graph and login
endpoints. The credential's issuer is `https://<fqdn>` and its subject is
`spiffe://<spiffe_prefix>/system/services/oauth`, both from `deploy/bootstrap/operator.yaml`.
The Microsoft provider in `deploy/bootstrap/services/oauth.yaml` supplies the target application's `client_id`
(`deee63f8-1d3b-46c8-aa3a-f7b2d7eb3f85`) and the `client_assertion_audience` (default
`api://AzureADTokenExchange`).

The final command, `deploy/entra-federation.sh verify`, checks only the issuer's public OIDC discovery document
and its signing keys (JWKS). Only oauth can obtain a kernel assertion with oauth's own `sub`, so the end-to-end
check `signin/microsoft-session` exercises the real exchange.

**The account owner's one-time step.** Jody sets up the pipeline identity in the Entra admin center for
`jodyseabeam.onmicrosoft.com`. Until `pipeline_client_id` is filled in, the job reports a skip and exits successfully.

1. Under **App registrations → New registration**, register `seatrials-pipeline` for this directory only
   (single tenant). Leave the redirect URI empty and create no client secret or certificate.
2. On `seatrials-pipeline`, open **Certificates & secrets → Federated credentials → Add credential → Other issuer**.
   Set issuer `https://gitlab.com`, subject `project_path:tacplus-dev/fleet-seatrials:ref_type:branch:ref:main`,
   audience `api://AzureADTokenExchange` and name `gitlab-fleet-seatrials-main`. The GitLab subject must
   match exactly, including case. Only this project's protected `main` pipeline can sign in.
3. Under **API permissions → Add a permission → Microsoft Graph → Application permissions**, add
   `Application.ReadWrite.OwnedBy`. Choose **Grant admin consent** for the directory using a Privileged Role
   Administrator or Global Administrator account.
4. Under **App registrations → seatrials-web → Owners**, add the service principal `seatrials-pipeline` as
   an owner. Give it ownership of this app alone so `OwnedBy` lets it change only `seatrials-web` among the
   directory's existing apps. If the picker omits the principal, use the application's object ID and the
   pipeline service principal's object ID in [Microsoft's Graph owner assignment](https://learn.microsoft.com/en-us/troubleshoot/entra/entra-id/users-groups-entra-apis/add-owner-for-application-microsoft-graph).
5. Commit the **Application (client) ID** of `seatrials-pipeline` as `pipeline_client_id` in
   `deploy/entra-federation.yaml`. This ID is public. Run the manual `entra-federation` job.

Entra allows up to 20 federated credentials per app. [Microsoft Graph federated identity credentials](https://learn.microsoft.com/graph/api/resources/federatedidentitycredentials-overview?view=graph-rest-1.0).
Only after `signin/microsoft-session` passes with no client secret does the hub delete
`FLEET_MICROSOFT_CLIENT_SECRET` from GitLab and the client secret from `seatrials-web` in Entra
(fleet-seatrials#86, item 5).

### The Google sign-in client

seatrials' Google sign-in is the OAuth web client `seatrials-web` in the project `tacplus-dev` (seabeam.net),
beside the deployment's other resources (#46). Google has no public API that writes a consent screen, a web
client, its redirect URIs or its secrets: the only one, IAP's OAuth Admin API, was shut down on 2026-03-19, and
the Console shows a secret only once, when it is made. So **one step is Jody's, in the Console, once**; the
pipeline does the rest, and checks with Google itself what it can't write.

| | Who | How |
| --- | --- | --- |
| Consent screen (Google Auth Platform: branding, audience) | Jody, once | Console |
| The client and its redirect URIs | Jody, once; the pipeline checks them | Console; `deploy/google-client.sh client`, the test stage's `signin/google-client` |
| The secret | Jody adds it; the pipeline reads, checks and installs it | Secret Manager `google-signin-seatrials`; `ci_google_signin`, `deploy/provider-inputs.sh` |
| Rotation | Jody, when wanted (Google's secrets don't expire) | Console, then a new version, as below |

**Jody's one step**, in the Console of `tacplus-dev`, once tacplus-dev/cloud has made the secret
`google-signin-seatrials` (no version; `seatrials-deploy` its reader; tacplus-dev/cloud#37):

1. Google Auth Platform, *Branding*: app name `seatrials`, the support email, authorized domain `tacplus.dev`.
   *Audience*: External, then *Publish app*. The scopes are `openid`, `email` and `profile` only, which Google
   does not ask to verify.
2. *Clients*, *Create client*: Web application, name `seatrials-web`, authorized redirect URI
   `https://seatrials.tacplus.dev/` (each of the Google provider's `allowed_redirect_uri_prefixes` in
   `deploy/bootstrap/services/oauth.yaml`: oauth sends Google the caller's callback as is). Then *Download JSON*
   in the dialog that shows the secret.
3. Secret Manager, `google-signin-seatrials`, *New version*, *Upload file*: that JSON. Delete the local file.

Commit the matching Google `client_id` in `oauth.yaml`. The pipeline rejects a mismatched JSON file.
Once that is committed and a Google sign-in works on the new client, the old client (in the project the
thescottsweb.com org is closing) is deleted, and the GitLab variable `FLEET_GOOGLE_CLIENT_SECRET` with it.

Jody did this step on 2026-11-13: the client's id is in `oauth.yaml`, and its JSON is version 1 of
`google-signin-seatrials`. The app is still *Testing*, not published (publishing needs a home page and a
privacy policy URL), so only the test users listed under *Audience* can sign in with Google until it is
(PROPOSALS.md).

**What the pipeline does** — Both jobs read the pinned version through WIF as `seatrials-deploy`.
They accept the downloaded JSON or a bare client secret. The pipeline checks the secret with
`deploy/google-client.sh secret`. If Google rejects it or cannot confirm it, deployment stops.
After every deploy, `signin/google-client` asks Google's authorize
endpoint whether it knows the client and each redirect URI (`deploy/google-client.sh client`: an unknown client
or an unregistered URI is sent to `/signin/oauth/error`, `invalid_client` or `redirect_uri_mismatch`). Neither
check needs a person or a user's account.

**Rotating the Google secret** (no date forces it): on the client in the Console, *Add secret*; add the new secret
as a new version of `google-signin-seatrials` (a bare secret, or a JSON `{"web": {"client_id": ..., "client_secret":
...}}`); run a fresh fleet pipeline and verify Google sign-in; then *disable* the old secret on the
client, and disable the old version. Google says it deletes OAuth clients that go unused for months, so a client
seatrials stops using for long must be checked before it is relied on.

**Who can read the variables:** the project's Maintainers and Owners, and the group's Owners, through the UI
and the API. Before any secret is stored there, no token an agent holds may have Maintainer or higher on
this project. Today the loopers' `GITLAB_TOKEN` is a group Owner token with `api` scope, so it can read these
variables and start the protected jobs (tacplus-dev/looper#25).

There is **no GitHub token** among them ([below](#github-the-tacplus-reader-app-no-stored-token)). A job
that holds a variable shaped like one (`ghp_`, `github_pat_`, `gho_`, `ghu_`, `ghs_`, `ghr_`) refuses to run,
so the read-only GitHub token stored before #29 must be deleted from the project.

## GitHub: the tacplus-reader app, no stored token

This repository is private, so the jobs need a credential to fetch it, and none is stored (#29). Every job
that fetches it, `fleet-plan` and each job of the child pipeline, mints its own token of the keyless
`tacplus-reader` GitHub App first, as tacplus-dev/build does (tacplus-dev/looper README, Credentials). The
code is the `.github-reader` block, the same in both pipeline files:

1. The job's GitLab ID token (`GCP_ID_TOKEN`) is exchanged through Workload Identity Federation, in the pool
   below, as the job itself (no service account).
2. Cloud KMS signs the app's JWT with the key `tacplus-reader` (key ring `looper`, `us-central1`, in tacplus-ci,
   `TACPLUS_READER_KMS_KEY`; #48, tacplus-dev/cloud#30), which never leaves KMS. The job asks as itself first. If KMS refuses that principal (HTTP 401 or 403), the job asks again as
   the service account `fleet-seatrials-reader@tacplus-ci.iam.gserviceaccount.com` (`TACPLUS_READER_SA`),
   which it may impersonate (#30). The key's signers do not include the job's own principal, so today every job
   is refused once as itself and signs as the service account. Each refusal is logged with KMS's HTTP status and error, for example
   `Cloud KMS refused to sign with … as the job itself: HTTP 403 PERMISSION_DENIED: Permission
   'cloudkms.cryptoKeyVersions.useToSign' denied …`. A token, the JWT and the request are never logged. Any
   other refusal (a missing or disabled key version, say) is not retried: the service account would get it too.
3. GitHub answers with a one-hour installation token, `contents: read` on tacplus-dev/fleet-seatrials alone.
   Only the fetch's `git` holds it, through a credential helper. It is in no file, no command line and
   no job script's environment.

Everything else the jobs fetch from GitHub (tacplus, operator, launcher and every service repository in
`fleet.lock`) is public, and `ci_github` gives git no credential for it. `ci/github_reader_test.sh` checks
that no pipeline file references a static GitHub token, and runs the block against a stub WIF, KMS and
GitHub.

**What is set up**, and where:

- The key, the service account and both their bindings are tacplus-dev/cloud's Terraform (its `stacks/ci`,
  `modules/projects/ci/github-apps.tf`; tacplus-dev/cloud#30), not a hand-run step. The key's
  `roles/cloudkms.signer` binding is authoritative and names `fleet-seatrials-reader@tacplus-ci`; the account's
  `roles/iam.workloadIdentityUser` admits this project's protected main through tacplus-dev's pool `gitlab-com`
  (`GCP_WIF_PROVIDER`). A grant made by hand there is drift, which cloud's next apply removes: change them in
  tacplus-dev/cloud. The key is import-only; Jody imported the app's private key as its version 1
  (tacplus-dev/cloud#38), the version the block signs with.
- The `tacplus-reader` app installed on tacplus-dev/fleet-seatrials, if its installation selects repositories.
- `TACPLUS_READER_APP_ID` and `TACPLUS_READER_INSTALLATION_ID` in the project (the table above): the same
  values tacplus-dev/build holds.

## GCP: Workload Identity Federation, no key files

seatrials deploys to tacplus-dev/cloud's `dev` stack in seabeam.net: the project `tacplus-dev` and its GKE
cluster `dev` (us-central1-a), in the namespaces tacplus-dev/cluster gives it (#39; tacplus-dev/roadmap
`decisions/only-vms-are-k8s-nodes-2026-11-04.md`, addendum "a new cluster in seabeam.net"). The jobs reach GCP
as the service account `seatrials-deploy@tacplus-dev.iam.gserviceaccount.com`. Each job exchanges its GitLab
ID token (`id_tokens: GCP_ID_TOKEN`, audience `https://iam.googleapis.com/$GCP_WIF_PROVIDER`) for a
short-lived Google token (`ci_gcp` in [`ci/lib.sh`](../ci/lib.sh)), through the provider
`projects/1038314073791/locations/global/workloadIdentityPools/gitlab-com/providers/tacplus-dev-fleet-seatrials`,
which admits only this project's protected `main`. No key file exists. Nothing here is made by hand: the
account, its provider and its roles are tacplus-dev/cloud's (the `dev` stack's deployment `seatrials`), and
its rights in the cluster are tacplus-dev/cluster's (`deployments.yaml`). The pipeline file names the target
(`GCP_PROJECT`, `CLUSTER`, `ZONE`, `GCP_DEPLOY_SA`, `REGISTRY`); `ci/target_test.sh` checks it, the scripts'
defaults, and that nothing else names the old GCP project but the Google OAuth client (#46).

`GCP_DEPLOY_SA` is the pipeline file's. If the project sets it as a variable too, scope it to `seatrials*`: an
unscoped project variable overrides every job's own, the test IdP's jobs' `test-idp-deploy` included.

What the account may do, and nothing more:

- **Its certificate** (#35): it adds and reads the versions of its secrets `tls-seatrials` and
  `acme-account-seatrials`, and administers the zone `_acme-challenge.tacplus.dev`. The `dev` stack makes these.
- **The fleet's key material** (#44): it reads the versions of `fleet-crypto-seatrials` and `fleet-ca-seatrials`
  (`secretAccessor`), which only `seatrials-init-secrets` adds to ([above](#generated-secrets-the-init-secrets-job));
  tacplus-dev/cloud#28 makes them.
- **Cloud Build** (images), in tacplus-dev: `roles/cloudbuild.builds.editor` and
  `roles/serviceusage.serviceUsageConsumer` on the project. `roles/storage.admin` on the bucket
  `gs://tacplus-dev-seatrials-build` only (us-central1, uniform access, public access prevented, objects deleted
  after 7 days), where `images/build.sh` has `gcloud builds submit` stage the source
  (`--gcs-source-staging-dir .../source`) and write the build logs (`--gcs-log-dir .../logs`); the account the
  builds run as has `roles/storage.objectAdmin` on it. Not the project's default bucket: staging there, gcloud
  first checks that the bucket belongs to the project by listing the project's buckets, which needs
  `storage.buckets.list` on the whole project, and the synchronous submits stream their logs from the default
  logs bucket, which needs project Viewer. `roles/iam.serviceAccountUser` on the service account the builds run
  as, `seatrials-build@tacplus-dev.iam.gserviceaccount.com`, and on no other: every submit names it
  (`--service-account`), since the default Cloud Build account has no rights here. It pushes to the registry and
  has `roles/storage.objectAdmin` on the bucket.
- **The registry** `us-central1-docker.pkg.dev/tacplus-dev/seatrials` (`REGISTRY`): Docker, us-central1, the
  fleet's images (`schematic/<service>`, `ci/tacplus-build`; no `ci/tacplus` since #65). `roles/artifactregistry.reader` on it, so
  `images/build.sh` can read the `fp-` tags; the builds' account writes it, and the `dev` nodes' account
  (`gke-nodes`) reads it. It is a deploy registry, not tacplus-ci's `build-cache`: that one is BuildKit's
  cache, written and read only by tacplus-dev/build's identity and emptied of what is 30 days old, so the
  nodes could not pull from it and a running fleet's images would go.
- **The cluster `dev`:** `roles/container.clusterViewer` with the IAM condition
  `resource.name == "projects/tacplus-dev/locations/us-central1-a/clusters/dev"`, enough for `get-credentials`.
  In the cluster, what tacplus-dev/cluster's `deployments.yaml` gives `seatrials-deploy`: its Role `fleet-deploy`
  in `tac-seatrials` and nothing cluster-scoped (decisions/deploymentproxy-2026-11-02.md). The tenant namespaces
  `tac-seatrials-<tid>` come through deploymentproxy (`TenantNamespace`), asked for by the operator's account;
  anything cluster-scoped is the cluster pipeline's ([below](#the-move-to-tac-seatrials-4)).

The `dev` stack makes the Cloud Build, registry and cluster grants, with the test IdP's account
([below](#the-test-idp)) (tacplus-dev/cloud#20, applied 2026-11-08).

### The cutover to `dev`

In order (#39):

1. **The hub** sets the project's protected `GCP_WIF_PROVIDER` to the provider above (and `GCP_DEPLOY_SA`, if
   the project carries it, to `seatrials-deploy@tacplus-dev.iam.gserviceaccount.com`, scoped to `seatrials*`).
   From then on, the jobs federate through tacplus-dev's pool, and the reader is asked as that principal; the
   reader's account in tacplus-ci admits it ([above](#github-the-tacplus-reader-app-no-stored-token), #48).
2. This repository's retarget lands (#39).
3. **The hub** re-pins the project's `.gitlab-ci.yml`.

The first deploy on `dev` waits for the certificate (#35), Jody's DNS cutover (tacplus-dev/cloud#13), the
grants above and the move to `tac-seatrials` (#4).

### The move to `tac-seatrials` (#4)

A fresh deploy, not a migration (hub, 2026-11-02): the old clusters and their disks are gone, so no state, no
certificate and no account key is carried over.

- **Namespaces.** `deploy/bootstrap/operator.yaml` names the deployment (`deployment: seatrials`) and each
  tenant's tid (`tenant_ids`, decided 2026-11-07), and the operator renders the platform into `tac-seatrials` and each tenant into
  `tac-seatrials-<tid>`: alpha `741kqltx`, beta `ewqybj38`, and the reserved people `00000001` and restore
  `00000002`. `deploy/namespaces.sh` lists them by the operator's own rule, and every script that reaches the
  cluster takes its namespace from it, so the scripts and the render cannot disagree. The config and the
  operator that renders it (v0.1.0) came with the move to tacplus 2.6 (#1). `services/kernel.yaml` keeps no
  delegate matcher outside these namespaces (`deploy/namespaces_test.sh`): `generate` adds and resyncs
  matchers but never drops one, so #4 removed the operator's old `schematic/schematic-operator` and the
  platform `doppelganger` delegate of before doppelganger was per tenant, which a service account of that name
  in a namespace `schematic` of the shared cluster could otherwise have used.
- **Pigeons.** The operator grants the coop its pigeons Role in each tenant namespace and renders those
  namespaces into the coop's `pigeons_namespaces` (coop 0.2, tacplus-dev/coop#17; operator v0.2.1,
  tacplus-dev/operator#47): `/tenants/alpha` to `tac-seatrials-741kqltx`, `/tenants/beta` to
  `tac-seatrials-ewqybj38`, so each tenant's pigeons run as Jobs in its own namespace (`MODE_JOBS`).
  `services/coop.yaml` names no pigeons namespace: beside a deployment `generate` refuses one
  (`deploy/pigeons-namespaces_test.sh` checks the render and the refusal, #83).
- **RBAC.** Above: `seatrials-deploy` has its Role in `tac-seatrials` only. So `deploy/checks.sh pods` reads
  the platform namespace's pods, not every namespace's. `deploy/checks.sh tenant-pods` (the e2e item
  `tenants/pods-ready`, #85) reads each declared tenant namespace's and restore's, names each namespace's pods
  and, for one not Ready, says why as `pods` does (its containers' states, its last warning events, its log's
  end). A pod that has finished is not counted in either: Succeeded, or Failed, which its controller has replaced
  and the cluster keeps until pod GC; each Failed one is named on a line of its own, `terminated, not counted`
  (#96). `apply` lists them after the platform's. Both need deploymentproxy to bind the deploy account read-only
  (pods, their logs, events) in the tenant namespaces (tacplus-dev/deploymentproxy#39, tacplus-dev/cluster#70):
  until then `apply` shows the refusal and the item waits, its ready check `kubectl auth can-i list pods` in
  each tenant namespace. Both then require each Deployment and StatefulSet of the namespace to have the
  requested replicas Ready at the current revision. The controller must have observed its latest generation.
  Total, updated, available and Ready replica counts must match the desired count (default one, zero skipped).
  StatefulSets must also report matching, nonempty current and update revisions. This rejects old Ready
  replicas during rollout and catches missing replicas after eviction (#141). A refused workload read fails
  verification. The tenant reader role must include the read grant from tacplus-dev/deploymentproxy#65.
- **The certificate.** The move orders nothing: the certificate is the pipeline's (#35), a version of
  `tls-seatrials` the deploy installs, whatever the namespace. The duplicate-certificate budget that was nearly
  spent is the old letsencrypt's, for the set `seatrials.tacplus.dev`, which nothing orders any more. The `cert`
  job's set is `tacplus.dev` and `*.tacplus.dev`, a budget of its own (5 per 7 days): it orders only when the
  version is missing, expired, wrong or invalid, and renews when due, so one order a cycle.
- **The trust domain** is `tacplus.dev` (#16, Jody's name): the fleet's, not derived from the FQDN, set once as
  `operator.yaml`'s `spiffe_prefix` (`deploy/trust-domain_test.sh` renders the fleet and checks it). When it
  changes, every SPIFFE id changes, every outstanding token and session credential stops working and people
  sign in again; the Anthropic federation rule `llmproxy-seatrials` must name the new llmproxy subject by then.
- **The root credential.** Done 2026-11-29: the first `init-secrets` on `dev` made the pipeline's root credential
  `root-0f50076af3cfdb03` (Secret Manager `fleet-root-cred-seatrials` version 1), and its public pair replaced
  `root-feb39e0fd6b526ff` (whose private key was deleted with `~/.seatrials`, hub, 2026-10-30) in `operator.yaml`
  ([above](#the-root-credential-and-the-client-steps), #77).

## The runner

Deploy jobs never share a VM with agent jobs. Every job here, `fleet-plan` included, is tagged `deploy`:

- A **project runner** registered to tacplus-dev/fleet-seatrials only, not the group. It is locked to the
  project, takes no untagged jobs and has the tag `deploy`. Use the docker-autoscaler executor with
  `max_use_count = 1`, so each job gets a fresh VM, and an image that is multi-arch or built for the VM's
  architecture (`ghcr.io/tacplus-dev/tacplus/build:2.8.1`, pinned by digest, is both).
- The VMs' own service account has no roles. GCP is reached through federation only.
- Turn off group runners on this project (Settings → CI/CD → Runners). The tag alone already keeps the
  group's agent runner away, since its tags are `arm64` and `autoscale`.

## One-time setup (the hub, #18)

1. Make the GCP side above (Jody's OK). Set `GCP_WIF_PROVIDER` in the project. Then the GitHub side: the
   app's installation ([above](#github-the-tacplus-reader-app-no-stored-token)).
2. Register the deploy runner and turn off group runners on the project.
3. Create the protected environments `seatrials` and `init-secrets`, both deployable by Maintainers
   (`seatrials-letsencrypt` is retired with letsencrypt, #35: delete it). `init-secrets` needs no variable: its
   job reaches Secret Manager through WIF ([above](#generated-secrets-the-init-secrets-job)). Keep `main` protected. `apply` runs by itself as whoever started the pipeline (or owns its
   schedule), so that user must be able to deploy to `seatrials`.
4. Store the variables in the table above, once tacplus-dev/looper#25 is fixed. There is no GitHub token
   to store. Jody pastes the sign-in
   secrets into the GitLab UI directly: not through a chat, a terminal or a file.
5. Commit `ci/gitlab-project.gitlab-ci.yml` to the project as `.gitlab-ci.yml`.
6. **First run:** Build → Pipelines → Run pipeline on `main`. tools, checks, images, generate and diff must be
   green, and `apply` then deploys by itself.
7. Add [the daily schedule](#the-daily-schedule): it renews the certificate when due, and its `apply` puts
   main back on any drift.
8. Add [the heads run](#the-heads-run)'s schedule, described `heads (#112)`.

## The test IdP

The test IdP (#27, [test-idp/README.md](../test-idp/README.md)) is a Keycloak in the namespace `tac-test-idp` of
the `dev` cluster (tacplus-dev, us-central1-a), at https://idp.test.tacplus.dev:8443. Its realms emulate Google's,
Microsoft's and Apple's claim shapes, so sign-in is tested with no person. It is a pod, never a VM (Jody,
2026-11-06).

**Its jobs:**

- `test-idp` applies it ([`test-idp/apply.sh`](../test-idp/apply.sh)): the seeds (generated the first time and
  stored in the secret `test-idp-seeds`), the
  certificate ([`ci/cert.sh`](../ci/cert.sh) with the test IdP's own secrets and zone), the Secrets
  `keycloak-tls`, `keycloak-admin` and `keycloak-realms`, and `test-idp/keycloak.yaml`, rolled out when the
  realms or the certificate changed. It is manual, and it changes nothing of the fleet.
- `test-idp-signin` runs the same apply, then checks it, and tacplus.dev's sign-in through it. So every
  pipeline, the daily schedule's too, keeps the test IdP as main has it and renews its certificate when due.
  Its tenant sign-ins need [the settings written by the test job](#a-tenants-sign-in-settings-139).

Both run as their own service account, `test-idp-deploy@tacplus-dev.iam.gserviceaccount.com`, never as
`seatrials-deploy`. They are in their own protected environment, `test-idp`.

**Its exposure** (tacplus-dev/cloud#21): port 8443 of the address `gateway`, through cloud's TCP proxy load
balancer, its listener `test-idp`, to the NEG `seatrials-test-idp` that the Service `keycloak` names (endpoints on
8443). TLS ends in the pod, at haproxy, which forwards only the three test realms and `/resources`; the master
realm and the admin API are reached in the cluster only, by the admin Job ([`test-idp/admin-job.yaml`](../test-idp/admin-job.yaml)),
since the cluster refuses port-forward to a deploy account. The A record `idp.test.tacplus.dev` to `gateway` is
cloud's.

**What the platform provides.** Nothing is made by hand on `dev`. Made (tacplus-dev/cloud#20): the account,
which only this project's jobs in the environment `test-idp`, on protected `main`, may become (the provider maps
the job's environment, and the binding names this project and that environment together, since the pool
`gitlab-com` is shared by tacplus-dev's projects), with `roles/container.clusterViewer` conditioned on the cluster
`dev`; the record `idp.test.tacplus.dev`; the listener `test-idp`, `ready = false` (no backend). Filed by the hub
(2026-11-09) and landed since (tacplus-dev/cloud#32 on 2026-11-11, tacplus-dev/cluster#17 on 2026-11-15):

- **tacplus-dev/cloud#32, the dev stack** (landed, and applied: the zone `tacplus-dev` delegates
  `_acme-challenge.idp.test.tacplus.dev` to its challenge zone, and port 8443 of `gateway` accepts a connection and
  closes it, a listener with no backend yet):
  - the secrets `tls-test-idp` and `acme-account-test-idp` in `tacplus-dev`, `test-idp-deploy` their only
    `secretVersionAdder` and `secretAccessor`, as `seatrials-deploy` is for its own;
  - the zone `acme-challenge-idp-test-tacplus-dev` for `_acme-challenge.idp.test.tacplus.dev.`, delegated from
    the zone `tacplus-dev` by NS records, `test-idp-deploy` its only `dns.admin`: the fleet's challenge zone,
    `_acme-challenge.tacplus.dev`, is `seatrials-deploy`'s alone, and the certificate is the test IdP's own;
  - the secret `test-idp-seeds`, `test-idp-deploy` its version adder and accessor: the seeds, generated by the
    `test-idp` job's first run, with no GitLab token (gitlab.com Free has no project access tokens; the hub,
    2026-11-09, as tacplus-dev/cloud#28's option D does for the fleet's secrets);
  - once the first apply has made the NEG `seatrials-test-idp` (`apply.sh` prints its status), `ready = true`
    for the listener `test-idp`.
- **tacplus-dev/cluster#17** (landed; on `dev` since cluster's pipeline runs green on its own runner,
  tacplus-dev/cluster#18, closed 2026-11-16): the deployment `test-idp` in `deployments.yaml` (`deployAccount`
  `test-idp-deploy@tacplus-dev.iam.gserviceaccount.com`, `gitlabProject` tacplus-dev/fleet-seatrials, `quota: {}`),
  which gives the namespace `tac-test-idp` and the account's `fleet-deploy` Role in it. It has no operator, so
  `operator` becomes optional in `render.sh` and `ci/policy.sh` (no deploymentproxy Role and no operator binding
  without one). `fleet-deploy` already covers every object here: the Deployment, Services, Secrets, ConfigMap,
  the admin Job and pod logs. No storage class: the database is in the pod. No NetworkPolicy: the admin API
  authenticates and is not exposed (Jody, 2026-11-07: bearer tokens isolate, not reachability).

seatrials' own jobs need the seeds too: `diff` and `apply` derive the `Test *` providers' client
secrets from `TEST_IDP_CLIENT_SEED`, and the `test` job signs the test users in with `TEST_IDP_SEED`. They read
the secret as `seatrials-deploy`, which holds `secretAccessor` and `viewer` on `test-idp-seeds` (read only;
tacplus-dev/cloud#68, closed); `secretVersionAdder` stays with `test-idp-deploy` alone. They read it with
`ci_test_idp_seeds pinned` ([`ci/lib.sh`](../ci/lib.sh)). The fleet jobs require that exact version.

Then, the hub, in order:

1. The protected environment `test-idp`, deployable by Maintainers (made by hand since #18).
2. Done (2026-11-17, job https://gitlab.com/tacplus-dev/fleet-seatrials/-/jobs/18093140695, green): `test-idp`
   on main, with `tac-test-idp` on `dev`. It generated the two seeds and added them as the first version of
   `test-idp-seeds`, obtained the certificate, applied, and printed the NEG
   (`neg: {"network_endpoint_groups":{"8443":"seatrials-test-idp"},"zones":["us-central1-a"]}`). The job runs
   as `test-idp-deploy`: `GCP_DEPLOY_SA` is scoped `seatrials*`, so it does not override the environment's own.
3. Done (2026-11-17): the NEG is named on tacplus-dev/cloud#42, which sets the listener `test-idp` `ready`. Until
   it applies, port 8443 of `gateway` accepts a connection and closes it (the TLS handshake gets EOF), and no
   realm's discovery answers. cloud#42 waits on #27 for that signal, so #27 does not wait on cloud#42.
4. Start a fresh fleet pipeline after the test realms answer discovery.

**tacplus.dev's side:** oauth lists `Test Google`, `Test Microsoft` and `Test Apple`
(`deploy/bootstrap/services/oauth.yaml`), with the issuers `https://idp.test.tacplus.dev:8443/realms/<realm>`.
The pipeline requires discovery for every enabled test realm before diff and apply.
If discovery fails, deployment stops without changing the configured list. The post-deploy
sign-in check fails if an enabled provider is missing.

## The functional suite

The `test` job runs every platform capability SeaBeam relies on against the deployed fleet, after every deploy.
Before the suite, the job sets [each tenant's sign-in settings](#a-tenants-sign-in-settings-139).
SeaBeam starts once the suite is green on the cluster seatrials deploys to, now `dev` (Jody, 2026-10-31, of the
`tacplus` cluster it replaced: "I just mean everything
works"). Each item of [`deploy/e2e.yaml`](../deploy/e2e.yaml) is a named test (`capability/test`) that says
what it proves, and its `owner`, the component (`owner/repo`) whose behaviour it checks, on which
[the heads run](#the-heads-run) files its failure. It has either a `run` that passes or fails, or the open issues it `waits_on`. An item that
can't run yet is reported as **WAITING**, with those issues and why, and is never left out. In GitLab's test
report it shows as *skipped*. The suite fails if any item that ran failed. `deploy/e2e.sh --list` lists the
items, and `deploy/e2e_test.sh` tests the runner.

| Capability | Items | Today |
| --- | --- | --- |
| The fleet up | `platform/pods-ready`, `tenants/pods-ready`, `gateway-cert`, `kernel-jwks`, `routing-policy` | Run (`deploy/checks.sh`); `tenants/pods-ready` waits until the deploy account may list the tenant namespaces' pods (tacplus-dev/deploymentproxy#39, tacplus-dev/cluster#70) |
| Sign-in, session and token issuance | `signin/providers-listed`; `google-session`, `microsoft-session`, `oidc-session` through the test IdP | `providers-listed` runs. All three sign-in items wait on #27 for the test IdP's seeds. Google and Microsoft also wait until the settings step has run in this job. A refused write fails them |
| Tenants: creation, routing by route field, cross-tenant calls refused (users, services) | `tenants/*` | `create` runs: root makes a sub-tenant of the first tenant, lists it and deletes it. `routing-by-route-field` and `cross-tenant-user-refused` run as the suite's own pair in each tenant (`e2e-T`) once root can install it; until then they wait on #92. `cross-tenant-service-refused` runs as the same pairs: each tenant's tenantecho calls another tenant's over S2S (tenantecho's `PingPeer`, tacplus-dev/tenantecho#19), refused `PermissionDenied`, and its own tenant's, answered there |
| Each service's public RPCs, through the gateway and S2S | `rpcs/through-gateway`, `rpcs/s2s` | Run as the `e2e-T` pairs; until then they wait on #92 |
| Records: Get, InsertIfAbsent, ReplaceIfUnchanged, Apply across maps, Watch resume | `records/*` | Run as the `e2e-T` pairs through tenantecho's test surface (tacplus-dev/tenantecho#19: Stratum's record plane is S2S only), in each tenant, on keys new each run |
| Two tenants' members; streams ended at token expiry | `members/two-tenants`, `streams/end-at-token-expiry` | Run as the `e2e-T` pairs. `members` writes the same key in two tenants and reads each tenant's own back (the member port itself is no client's). `streams` opens a watch with a token kernel mints for 60 s, and the server must end it `Unauthenticated` at its expiry |
| Stratum durability levels; a kernel restart without losing data, and with a tenant's Stratum down | `stratum/durability-levels`, `kernel/restart-keeps-data`, `kernel/signin-without-stratum` | `kernel/signin-without-stratum` runs last (kernel#134): every Stratum pod of alpha held down (a `PodFault` `Failure` per pod, 5 minutes at most, deleted whatever happens), kernel's pods deleted, that tenant's test user signs in with the same Stratum pods still down, and the Stratum is back before the item ends. It needs the seeds, the settings step and `PodFault`. `kernel/restart-keeps-data` runs just before it: a sub-tenant made as root, kernel's pods deleted, the sub-tenant listed with its tid once kernel is back. `stratum` writes at each level, has deploymentproxy kill the first tenant's Stratum pods (a `PodFault` `Kill` per pod, made in `tac-seatrials` and deleted once applied: in a tenant namespace the deploy account only reads) and reads each back. Its `ready` check waits until the cluster serves `PodFault` (deploymentproxy 0.3, tacplus-dev/deploymentproxy#10) and the deploy account may create, read, list and delete them in `tac-seatrials` (cluster's `fleet-deploy`; PROPOSALS.md) |
| The event trace (tacplus-dev/tacplus#265, #132) | `trace/two-terminal`, `trace/nothing-retained` | Run as the `e2e-T` pairs of two tenants through `seatrials trace start`, `trace watch` and `--trace-token-file`, behind a `ready` check (`trace-ready`): the pairs, a trace token from kernel (`kernel.UserMint/MintTraceToken`, kernel#113), and the first tenant's pair allowed to watch it (eventbus#63; kernel's `trace_roles` must grant it a role, the requester's with `requester_may_watch` on, off by default), else they wait, saying which. `two-terminal`: a ping with the first tenant's trace attached shows on its watch as the gateway's, kernel's and tenantecho's events in that order, each with its tid; a test-IdP sign-in with `?trace_id=`, with the seeds, shows too; the same ping on the second tenant's trace shows there only as crossed-context markers, and the second's pair may not watch the first's trace; a malformed `?trace_id=`, and one naming another trace than the body, are refused 400; a body `traceId` of wrong length, invalid character or low entropy is refused 400 naming the field and the reason without repeating the value; the gateway's log holds no token or id. `nothing-retained`: a watch ends at its token's exp and one opened after it is refused; it waits while kernel's tokens live an hour (longer than an item may run) |

The sign-in items use the test IdP only: there is no Entra test tenant or Google Cloud Identity account (Jody,
2026-11-01). They need both of its seeds in the `test` job, which reads them from the secret `test-idp-seeds`
([the test IdP](#the-test-idp)). A test user's password is derived from it, and the job never prints one.

The RPC items call the fleet through its own client, [`deploy/e2e-rpc.sh`](../deploy/e2e-rpc.sh) (#88), as the
fleet's root credential, which the `test` job reads as `client-steps` does (`ci_crypto root`, as
`seatrials-deploy`). Root installs the suite's own pair in each tenant, `e2e-<tenant>`, in place of the suite's
earlier one, and `client-steps`' `ci-<tenant>` pairs are kept. The items that use those pairs wait on #92, with
the pairs' installation as their `ready` check, so they run as soon as kernel takes them, and the report says
why until then. The record, member, stream, Stratum restart and cross-tenant-service items call tenantecho's test surface
(tacplus-dev/tenantecho#19, on tenantecho main), so the fleet must run tenantecho main and the client be
generated from its contract: `seatrials record put|get|insert-if-absent|replace-if-unchanged|apply|watch` and
`seatrials pingpeer`. The event trace's items need the four halves of tacplus-dev/tacplus#265 (tacplus, kernel,
eventbus, gateway) in the fleet and the client generated from their contracts (`kernel.UserMint`,
`eventbus.TraceSession`). A trace token is a capability: the items keep tokens and trace ids in files of the
job's `SEATRIALS_HOME` (removed at the end), pass none as an argument, and name a trace in their output by
kernel's audit fingerprint of its id (the first 16 hex characters of its SHA-256). Their keys are `e2e-<E2E_ID>-<item>-...`, new each run, and stay in the tenant's store:
tenantecho has no delete. The job makes and deletes sub-tenants and deletes kernel's pods, so it runs one at a time with
`apply` (`resource_group: seatrials`). `kernel/restart-keeps-data` and `kernel/signin-without-stratum` run last: sign-in
is down on `dev` until kernel is Ready again, which each waits for. A failure names the call, what it expected, and what came back.
A call to a tenant's instance that the gateway answers `Unavailable` (`backend unavailable: transport error`,
#99) also shows, under the failure, the gateway's own lines on that route and the instance's last lines. The
gateway's health index files a tenant's instance under the route key `<svc>-<tid>`, from its SPIFFE id. A call
keyed otherwise finds nothing there and dials a placeholder: gateway 0.2 keys it by the caller's tenant name,
its token's namespace (#99). A failed connect gives the same text. So the evidence is:
- the gateway's last health update naming the key (or that none does, and the service's keys it has);
- its last lines on the key;
- its last `gRPC proxy error` for the service;
- its last placeholder dial under any other `<svc>-` key;
- what its dial lines say failed: no TCP connect (the name or the port), or the TLS or HTTP/2 connect after one.
  The gateway logs both only as `transport error`.

The instance's log is read by its pods' label, `app=<instance>`: the deploy account may read pods and `pods/log`
in a tenant's namespace (tacplus-dev/deploymentproxy#39, cluster#70), but not its Deployments
(tacplus-dev/deploymentproxy#65). A refused read is said, and the failure stands.

A `PingPigeon` (`rpcs/s2s`) that the gateway answers `Unavailable` also shows the hop behind the instance. The
gateway can reach tenantecho and still lose the call: tenantecho asks coop for a pigeon, which coop runs as a Job
in the tenant's namespace, and then waits on eventbus for the result, writing nothing to the gateway. Gateway
0.3.1 pings its backends every 10 s, and a Go server takes at most one ping in 30 s. So after about 30 s the
server sends GOAWAY `too_many_pings`, and the gateway logs that as `transport error` too (deploy AF, #99;
tacplus-dev/gateway#99). So the evidence also has:
- tenantecho's last lines that name coop, a pigeon or eventbus;
- coop0's last lines that name the tenant;
- the tenant's last three pigeon pods (label `coop.tacplus.dev/run`), each with its phase and the reason it
  waits or ended;
- the newest pigeon pod's last lines.

When an issue an item waits on closes, the item gets its `run`. The login-continuity check around every deploy
(Jody, 2026-11-01) comes later, and is not needed for the SeaBeam gate: it's in PROPOSALS.md.

### A tenant's sign-in settings (#139)

Kernel refuses a sign-in into a tenant for which it holds no settings (kernel#70). They are part of the tenant's
config, `TenantConfig.kernel.settings`, which kernel keeps on its own disk (kernel#134), so a restarted kernel
signs people in without the tenant's Stratum. `kernel.TenantAdmin.UpdateTenantConfig` alone writes them.
This replaces the tenant writing them into its own Stratum ([the earlier decision](https://github.com/tacplus-dev/roadmap/blob/main/decisions/tenant-settings-writer-2026-12-08.md)).

After a fresh install, in order:

1. `init-secrets` has made the root credential and each tenant's admin pair in Secret Manager, before the first
   `generate`. `apply` installs kernel, whose config lists the tenants. They exist, with no settings, and every
   sign-in into them is refused.
2. The `test` job, after `apply`, runs [`deploy/tenant-settings.sh`](../deploy/tenant-settings.sh) once before the
   suite. It signs in as root and checks that kernel lists each tenant of `operator.yaml` under its tid. Then for each:
   - `seatrials tenant admin /tenants/T admin-T` installs the tenant's admin pair (#142), because kernel takes no
     config without one. It holds `KERNEL_TENANT_ADMIN_GET_TENANT_CONFIG` and
     `KERNEL_TENANT_ADMIN_UPDATE_TENANT_GRANTS`; a pair stored earlier keeps what it has. Its key is the secret
     `fleet-admin-cred-T-seatrials`, and nothing in the pipeline signs in with it.
   - `seatrials tenant settings /tenants/T FILE` reads the tenant's config, sets `kernel.settings` and writes the
     whole config back, so everything else in it is kept.
3. Sign-in works, and the suite proves it.

Every later run finds both stored and writes nothing. The credential is the fleet's root pair,
`fleet-root-cred-seatrials`, which the `test` job already reads for the suite (`ci_crypto root`, as
`seatrials-deploy`, into the job's `SEATRIALS_HOME`, 0600). Setting the settings adds no secret and prints none.

A failed write leaves sign-in refused, so it fails the job. The suite still runs first, for what it shows, and
the sign-in items fail with the write's own reason. A write in an item's `ready` check would report WAITING
and leave the job green.

`UpdateTenantConfig` has no revision check. When two writers read the same config and both write it, the later
write wins and the earlier one's change is lost, whichever part of the config it was in. The pipeline's
writers (`test` and `client-steps`) share the resource group `seatrials`, so they never overlap. A
person changing a tenant's config by hand must not do so while one of them runs. The next run
sets the sign-in settings again if they were what was lost.

| Sign-in setting | Value | Why |
| --- | --- | --- |
| Providers | alpha uses `PROVIDER_GOOGLE`, beta uses `PROVIDER_MICROSOFT` | The step reads the issuer URLs from the claim matchers in each tenant's `oauth.yaml` ([alpha](../deploy/bootstrap/tenants/alpha/oauth.yaml), [beta](../deploy/bootstrap/tenants/beta/oauth.yaml)). |
| Join mode | `JOIN_MODE_AUTOMATIC` | The test realm matchers admit anyone with a verified email in the tenant's test domain. |
| Merge redirect, registration grace, maximum proof age, DNS lapse grace | 30 days, 30 days, 1 day, 7 days | Kernel's own test tenants use these durations. Kernel does not yet enforce them, though validation requires positive proof age and DNS grace. |

The client leaves domains unset. Once kernel enforces registration, registering Jody's `seabeam.net` for
alpha would suspend personal links from that domain, and nobody would verify the `.test` domains. It leaves
`idp` unset because the test realms stand in for public providers. Token lifetimes come from the deployment.

The step leaves `tenant-settings.ok` or `tenant-settings.failed` in the job's `SEATRIALS_HOME`. With both IdP
seeds, `signin/google-session`, `signin/microsoft-session` and `kernel/signin-without-stratum` check
`deploy/tenant-settings.sh ran` in `ready`. Either marker lets them run. With neither marker they report WAITING. Their `run` first checks `deploy/tenant-settings.sh written`, which
requires both writes to have succeeded. A failed write fails them with its recorded reason.

When a sign-in call answers an unexpected status, the item's failure names the gateway's refusal reason
after the status, for example `POST https://seatrials.tacplus.dev/oauth/Auth/MintCallbackTokens: HTTP 403
(grpc-status 7): tenant /tenants/alpha has no sign-in settings: set them with
kernel.TenantAdmin.UpdateTenantConfig`. `test-idp/testidp.py` reads only the JSON body's `error` or the percent-decoded `grpc-message`
header, flattened to one line and capped at 300 characters. It never prints the body. If the message looks
like it holds a credential (`eyJ`, `Bearer`, `code=`, a cookie, a token's name, or a run of 40 or more
token characters), it prints the status alone. When the test job fails, `deploy/diagnose.sh` shows the kernel
and oauth0 log lines behind such a refusal (its `sign-in` section, in the table above).

The separate `test-idp-signin` job runs [`test-idp/signin.sh`](../test-idp/signin.sh) without waiting for
`test`. It expects a kernel session for ada and for bo, so it can pass only once a `test` job has written
the settings into both tenants.

Changing the settings needs
`KERNEL_TENANT_ADMIN_UPDATE_TENANT_CONFIG` and grant management over the tenant, which root's `KERNEL_ANY` has.

## Running it

- **Deploy:** run the pipeline on `main` (web or API). It deploys main's head, or `FLEET_DEPLOY_COMMIT`.
  `diff` lists what changes, `apply` follows by itself, then `test`.
- **The certificate:** `cert`'s log says the version and its state, and whether lego renewed. To replace it
  now (a key compromise, a hostname change), disable the secret's enabled versions in Secret Manager and run
  the pipeline: `cert` finds none and obtains a new one.
- **A kernel image that cannot start:** [the repair](#repairing-a-failed-kernel-image).
- **A failed test:** the job's report names the failing item and its output. `deploy/checks.sh <check>` runs one check alone,
  in a job with the same setup.

## 3.0 release acceptance

The test job runs the full suite and checks its JSON report with
`deploy/release.sh`. Every test must pass, except that the two 3.1 trace
scenarios may wait. Any failure still fails the job. The previous two-terminal
failure remains open in #132. The explicit empty `trace_roles` policy disables
issuance and watch access. Omitting the policy restores the default roles.
`release/trace-disabled` requires the fleet's disabled response to `trace start`.
That probe alone cannot distinguish a gateway refusal from a kernel refusal.
A transport failure, an unrelated denial or a watch-only report fails.

Watch denial requires a token issued before the policy was disabled. Kernel's
`TraceTokenTest` checks that the same token works before the change and fails
after it. The policy does not revoke signed tokens. The 3.0 fleet also sets
`disable_trace_propagation: true` in the gateway configuration. The release
probe requires an untraced `ListProviders` call to succeed and the same call
with a valid synthetic trace ID to receive the gateway's specific disabled
response. Gateway tests cover unexpired query tokens, streaming and publication.
Regenerate both the operator and gateway from the updated gateway contract
before deploying this setting.

Google and Microsoft test-provider sign-ins run separately. For the personal
context test, two synthetic principals sign in to one tenant without admin
grants. Each uploads a different random registration code. Their answers must
match, a foreign session must return NotFound, and fresh sessions must recall
the codes after deploymentproxy replaces the service pod. Missing PodFault
support blocks acceptance for this test and for Stratum restart recovery.
