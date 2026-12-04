# Roadmap: fleet-seatrials

Owned by Jody; changed only by an agent at Jody's request. Loopers propose in PROPOSALS.md.

## Now
The deployment of the `seatrials` GKE cluster, live at https://seatrials.tacplus.dev: the proof fleet for tacplus-dev (tacplus-dev/roadmap:decisions/tacplus-dev-stable-gate-2026-10-25.md).
tacplus floor 2.2, services pinned by commit in `fleet.lock`, images built per fleet on Cloud Build; no releases or tags.
Google, Microsoft and Apple sign-in; Google (seabeam.net) routes to alpha, Microsoft (jodyseabeam) to beta (#2).

## Next
- Remove the tenant files from the deployment config once the kernel's tenant registry and per-tenant config exist (#58). Hub, at Jody's request (Skipper/Admiral huddles), 2026-11-19.
- Assemble and apply the uni-config in memory; validate it in diff; checks.sh fails on confi (#28) (Jody, 2026-11-01)
- Test IdP: a tiny Keycloak, a pod in its own namespace on cluster `dev` (never a VM; Jody, 2026-11-06), at idp.test.tacplus.dev emulating Google, Microsoft and Apple claim shapes, with test users and domains, managed from GitLab (#27) (Jody, 2026-11-01)
- Chaos monkey: scheduled failure injection against the live fleet from GitLab, self-checking, letsencrypt excluded (#26, after #4) (Jody, 2026-10-31)
- Move tacplus.dev onto the single arm64 cluster `tacplus` (seatrials and cavalier deleted 2026-10-29): arm64 service images (#23), the Let's Encrypt state seeded from the snapshots with no new order (#24), then the move (#4)
- Deploy and test from GitLab: the pipeline in gitlab.com/tacplus-dev/fleet-seatrials, secrets in GitLab, nothing on a laptop (#17)
- Nothing unblocked: every approved issue is blocked (see Later).
- Apply automatically on main after a successful diff; outside production nothing waits for a person (#34). Agent, at Jody's request, 2026-11-02 (`tacplus-dev/roadmap:decisions/deterministic-deployments-2026-11-02.md`).
- The pipeline owns the certificate: check, obtain once by DNS-01 when due, reference the secret version in the uni-config; retire the in-cluster letsencrypt (#35). Agent, at Jody's request, 2026-11-03 (`tacplus-dev/roadmap:decisions/certificates-by-pipeline-2026-11-03.md`).
- Security job in the pipeline: OSV-Scanner, govulncheck on pinned binaries, gitleaks, Trivy on the CI image, an enforced security-exceptions.yaml (#36). Agent, at Jody's request, 2026-11-04 (`tacplus-dev/roadmap:suggestions/2026-11-04-the-deterministic-security-checks-in-the-pipelines-that-apply-infrastructure.md`).
- Retarget to the new cluster in seabeam.net: project tacplus-dev, cluster dev, deploy accounts, WIF provider, image registry, the gateway's reserved address (#39). Agent, at Jody's request, 2026-11-05 (`tacplus-dev/roadmap:decisions/only-vms-are-k8s-nodes-2026-11-04.md`).
- init-secrets writes the fleet CA and crypto file to Secret Manager through WIF; deploy reads them there (#44). Agent, at Jody's request, 2026-11-08 (tacplus-dev/cloud#28, option D).
- Google sign-in client out of jody1 into seabeam.net, created and maintained by the pipeline, its secret in Secret Manager; design first (#46). Agent, at Jody's request, 2026-11-09.
- Drop kmaker from the fleet: retired, the operator no longer renders it (#47). Agent, at Jody's request, 2026-11-10.
- The tacplus-reader key and account move to tacplus-ci: TACPLUS_READER_KMS_KEY and TACPLUS_READER_SA (#48). Agent, at Jody's request, 2026-11-11 (tacplus-dev/cloud#30).
- Dev rolls to each green main release by digest, never back to an older one; tacplus's consumers checked against the release before deploy (#82; tacplus-dev/looper#252). Hub, at Jody's request, 2026-11-26 (`tacplus-dev/roadmap:decisions/agentic-dev-flow-2026-11-25.md`; "dont wait on me unless you absolutely have to").
- Build the fleet's gateway with `tacplus fleet gateway` (gateway 0.3, tacplus 2.7) (#73). Hub, on its recommendation with Jody's standing agreement (tp-act-on-recommendations), 2026-11-26.
- services/coop.yaml drops pigeons_namespace when the fleet moves to the operator release with per-tenant pigeons namespaces (#83; tacplus-dev/operator#47). Hub, on its recommendation with Jody's standing agreement (tp-act-on-recommendations), 2026-11-26.
- Inherited (looper#264): Microsoft sign-in with no client secret: oauth's federated client assertion, the delegate's audience and the Entra federated credential (oauth#41) (#86), the other half of tacplus-dev/oauth#41, which a ROADMAP.md links and Jody approved; its approval came with it. The looper, 2026-11-28.
- The functional suite's RPC items get their runs: tenants, rpcs, records, members, streams, redo, kernel restart, trace (#88). Hub, on its recommendation with Jody's standing agreement (tp-act-on-recommendations), 2026-11-29.
- The functional suite's RPC items get their runs: the 15 items that waited on #14 (closed) with no `run`, through `client/` or gateway JSON calls; each `waits_on` names only what is still open (#88; hub, 2026-11-29).
- Kernel's GCE identity allow-list rendered from cloud's looper VM service accounts, its audience, kernel's egress to Google's certs, and the VMs' route to MintServiceToken through the gateway's existing public entry (#89; kernel#80; roadmap decisions/offcluster-tokens-2026-11-28.md).
- Release cycle: the components' heads built together on a schedule, failures filed on their owner ([#112](https://github.com/tacplus-dev/fleet-seatrials/issues/112)). Jody, 2026-12-01 (roadmap decisions/release-cycle-2026-12-01.md).

## Later
- Move the fleet to tacplus 2.6 and relock; eventbus, stratum, oauth and redo built by the fleet from their release tags for the first deploy (#1). Jody, 2026-11-22 (tacplus-dev/roadmap `decisions/ci-on-gitlab-2026-10-27.md`, 2026-11-22 addendum).
- Adopt per-tenant Stratum, redo and people (#3): blocked on #1, operator#2, people#1, redo#1, kernel#2, letsencrypt#2.
- Move to `tac-seatrials` namespaces, config and migration runbook (#4): blocked on operator#3.
- Pin services by release line, deploy release images (#8): blocked on tacplus#180.
- Operator pin carries 31 reachable vulnerabilities (#11): blocked on #1 and operator#1.
- `dependencies.yaml`: 13 vulnerable exact pins (#13): blocked on #1.
- Microsoft client secret expires ~2027-04-27; the pipeline must rotate it (#6): not approved, belongs to the deployment pipeline; until then rotate by hand before 2027-04-27.
- Deployment moves to a per-deployment pipeline, with Jody's sign-off; the top pipeline is still open (tacplus-dev/roadmap:decisions/deployments-per-cluster-2026-10-26.md).
- Prove the open items of the stable gate on this fleet (tacplus-dev/roadmap:decisions/tacplus-dev-stable-gate-2026-10-25.md).

## Not doing
- Nothing recorded yet.
